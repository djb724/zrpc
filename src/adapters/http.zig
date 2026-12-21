//! Serves a router over HTTP/1.1 with `std.http.Server`.
//!
//!     var listener = try address.listen(io, .{ .reuse_address = true });
//!     try zrpc.adapters.http.Server(AppRouter).serve(gpa, io, &listener, .{ .resolve = .{ .state = state } });

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;
const Header = std.http.Header;

const url = @import("../url.zig");

pub const Context = @import("http/Context.zig");
pub const resolve = @import("http/resolve.zig");

pub fn Options(comptime AppRouter: type) type {
    return struct {
        resolve: resolve.Options(AppRouter),
        /// Requests for `{base_path}/{procedure}` are handled; others get 404.
        base_path: []const u8 = "/trpc",
        /// When set, CORS headers allowing this origin are sent and preflights answered.
        cors_origin: ?[]const u8 = null,
        max_body_size: usize = 1 << 20,
    };
}

pub fn Server(comptime AppRouter: type) type {
    return struct {
        gpa: Allocator,
        io: Io,
        options: Options(AppRouter),

        const Self = @This();

        /// Accepts connections until canceled, serving each one concurrently.
        pub fn serve(gpa: Allocator, io: Io, listener: *Io.net.Server, options: Options(AppRouter)) !void {
            const self: Self = .{ .gpa = gpa, .io = io, .options = options };
            var group: Io.Group = .init;
            defer group.cancel(io);
            while (true) {
                const stream = try listener.accept(io);
                group.concurrent(io, serveConnection, .{ &self, stream }) catch {
                    serveConnection(&self, stream) catch {};
                };
            }
        }

        /// Serves requests on one connection until it closes.
        pub fn serveConnection(self: *const Self, stream: Io.net.Stream) Io.Cancelable!void {
            defer stream.close(self.io);
            var receive_buffer: [16 * 1024]u8 = undefined;
            var send_buffer: [16 * 1024]u8 = undefined;
            var stream_reader = stream.reader(self.io, &receive_buffer);
            var stream_writer = stream.writer(self.io, &send_buffer);
            var server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);
            while (true) {
                var request = server.receiveHead() catch return;
                const keep_alive = request.head.keep_alive;
                self.serveRequest(&request, stream.socket.address) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => return,
                };
                if (!keep_alive) return;
            }
        }

        fn serveRequest(self: *const Self, http_request: *std.http.Server.Request, peer: Io.net.IpAddress) !void {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const allocator = arena.allocator();

            // Reading the body invalidates the strings in the head, so copy them first.
            const method = http_request.head.method;
            const version = http_request.head.version;
            const target = try allocator.dupe(u8, http_request.head.target);
            var headers: std.ArrayList(Header) = .empty;
            var header_iterator = http_request.iterateHeaders();
            while (header_iterator.next()) |header| {
                try headers.append(allocator, .{
                    .name = try allocator.dupe(u8, header.name),
                    .value = try allocator.dupe(u8, header.value),
                });
            }

            var responder: Responder = .{ .http_request = http_request };
            if (self.options.cors_origin) |origin| responder.cors_headers = corsHeaders(origin);
            if (method == .OPTIONS) return responder.send(204, &.{}, "");

            const query_start = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
            const prefix = self.options.base_path;
            const target_path = target[0..query_start];
            if (!std.mem.startsWith(u8, target_path, prefix) or
                target_path.len <= prefix.len + 1 or target_path[prefix.len] != '/')
            {
                return responder.send(404, &.{}, "");
            }

            var body: []const u8 = "";
            if (method.requestHasBody()) {
                var body_buffer: [4096]u8 = undefined;
                const body_reader = try http_request.readerExpectContinue(&body_buffer);
                body = body_reader.allocRemaining(allocator, .limited(self.options.max_body_size)) catch |err| switch (err) {
                    error.StreamTooLong => return responder.send(413, &.{}, ""),
                    else => |other| return other,
                };
            }

            const context: Context = .{
                .allocator = allocator,
                .io = self.io,
                .method = method,
                .version = version,
                .path = try url.percentDecode(allocator, target_path[prefix.len + 1 ..]),
                .query = if (query_start < target.len) target[query_start + 1 ..] else "",
                .headers = headers.items,
                .peer = peer,
            };
            try resolve.handle(AppRouter, self.options.resolve, context, body, responder.interface());
        }
    };
}

fn corsHeaders(origin: []const u8) [3]Header {
    return .{
        .{ .name = "access-control-allow-origin", .value = origin },
        .{ .name = "access-control-allow-methods", .value = "GET, POST, OPTIONS" },
        .{ .name = "access-control-allow-headers", .value = "content-type, authorization, trpc-accept, last-event-id" },
    };
}

const Responder = struct {
    http_request: *std.http.Server.Request,
    /// Empty names mean CORS is off.
    cors_headers: [3]Header = @splat(.{ .name = "", .value = "" }),
    body_writer: std.http.BodyWriter = undefined,
    stream_buffer: [4096]u8 = undefined,
    /// Room for the response's headers plus CORS headers.
    header_buffer: [16]Header = undefined,

    fn interface(responder: *Responder) resolve.Responder {
        return .{ .context = responder, .vtable = &vtable };
    }

    const vtable: resolve.Responder.VTable = .{
        .respond = respond,
        .startStream = startStream,
        .flush = flush,
        .endStream = endStream,
    };

    fn send(responder: *Responder, status: u16, headers: []const Header, body: []const u8) !void {
        try responder.http_request.respond(body, .{
            .status = @fromBackingInt(@intCast(status)),
            .extra_headers = responder.withCors(headers),
        });
    }

    fn withCors(responder: *Responder, headers: []const Header) []const Header {
        const cors: []const Header = if (responder.cors_headers[0].name.len == 0) &.{} else &responder.cors_headers;
        const count = headers.len + cors.len;
        @memcpy(responder.header_buffer[0..headers.len], headers);
        @memcpy(responder.header_buffer[headers.len..count], cors);
        return responder.header_buffer[0..count];
    }

    fn respond(context: *anyopaque, status: u16, headers: []const Header, body: []const u8) anyerror!void {
        const responder: *Responder = @ptrCast(@alignCast(context));
        return responder.send(status, headers, body);
    }

    fn startStream(context: *anyopaque, headers: []const Header) anyerror!*Writer {
        const responder: *Responder = @ptrCast(@alignCast(context));
        responder.body_writer = try responder.http_request.respondStreaming(&responder.stream_buffer, .{
            .respond_options = .{ .extra_headers = responder.withCors(headers), .keep_alive = false },
        });
        return &responder.body_writer.writer;
    }

    fn flush(context: *anyopaque) Writer.Error!void {
        const responder: *Responder = @ptrCast(@alignCast(context));
        return responder.body_writer.flush();
    }

    fn endStream(context: *anyopaque) Writer.Error!void {
        const responder: *Responder = @ptrCast(@alignCast(context));
        return responder.body_writer.end();
    }
};
