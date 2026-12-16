//! Serves a router over JSON-RPC 2.0, one message per line, on any byte
//! stream: a TCP socket, stdin/stdout, a pipe.
//!
//!     --> {"jsonrpc":"2.0","id":1,"method":"math.add","params":{"a":2,"b":3}}
//!     <-- {"jsonrpc":"2.0","id":1,"result":5}
//!
//! `method` is the procedure path and `params` its input. Errors carry tRPC's
//! shape: `{"message","code":<json-rpc code>,"data":{"code","httpStatus","path"}}`.
//! Arrays are batches; requests without an `id` are notifications and get no
//! response. Subscriptions are not served.
//!
//!     var listener = try address.listen(io, .{ .reuse_address = true });
//!     try zrpc.adapters.rpc.Server(AppRouter).serve(gpa, io, &listener, .{ .createContext = createContext });

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;
const Stringify = std.json.Stringify;

const Call = @import("../Call.zig");
const Request = @import("../Request.zig");
const errors = @import("../errors.zig");
const resolve = @import("../resolve.zig");
const Failure = errors.Failure;

pub fn Options(comptime AppRouter: type) type {
    return struct {
        /// Builds the context shared by every call of one message. The request's
        /// path holds the message's methods, comma-separated, and its body the message.
        createContext: *const fn (request: *const Request) anyerror!AppRouter.Context,
        max_batch_size: ?usize = null,
        /// Longer lines are answered with `PAYLOAD_TOO_LARGE` by `Server.serveConnection`.
        max_message_size: usize = 1 << 20,
        /// Observes every failure, for logging.
        onError: ?*const fn (request: *const Request, path: ?[]const u8, failure: Failure) void = null,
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

        /// Serves messages on one connection until it closes.
        pub fn serveConnection(self: *const Self, stream: Io.net.Stream) Io.Cancelable!void {
            defer stream.close(self.io);
            const receive_buffer = self.gpa.alloc(u8, self.options.max_message_size) catch return;
            defer self.gpa.free(receive_buffer);
            var send_buffer: [16 * 1024]u8 = undefined;
            var stream_reader = stream.reader(self.io, receive_buffer);
            var stream_writer = stream.writer(self.io, &send_buffer);
            self.serveStream(&stream_reader.interface, &stream_writer.interface) catch {
                if (stream_reader.err) |err| if (err == error.Canceled) return error.Canceled;
                if (stream_writer.err) |err| if (err == error.Canceled) return error.Canceled;
            };
        }

        /// Answers each line of `reader` on `writer` until the stream ends.
        /// A message must fit in `reader`'s buffer.
        pub fn serveStream(self: *const Self, reader: *Io.Reader, writer: *Writer) !void {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            while (true) : (_ = arena.reset(.retain_capacity)) {
                const line = reader.takeDelimiter('\n') catch |err| switch (err) {
                    error.ReadFailed => return error.ReadFailed,
                    error.StreamTooLong => {
                        _ = reader.discardDelimiterInclusive('\n') catch |discard_err| switch (discard_err) {
                            error.EndOfStream => {},
                            else => |other| return other,
                        };
                        try writeLone(writer, .{ .code = .PAYLOAD_TOO_LARGE, .message = "Message exceeds maximum size" });
                        try writer.writeByte('\n');
                        try writer.flush();
                        continue;
                    },
                } orelse return;
                const message = std.mem.trim(u8, line, " \t\r");
                if (message.len == 0) continue;
                if (try handleMessage(AppRouter, self.options, arena.allocator(), self.io, message, writer)) {
                    try writer.writeByte('\n');
                    try writer.flush();
                }
            }
        }
    };
}

const Planned = struct {
    /// `null` for a notification.
    id: ?std.json.Value,
    path: ?[]const u8 = null,
    kind: Call.Kind = .query,
    params: ?std.json.Value = null,
    failure: ?Failure = null,
    output: ?[]const u8 = null,
};

/// Runs every call in `message` and writes the response to `writer`, without
/// a trailing newline. Returns whether anything was written: notifications get no response.
pub fn handleMessage(
    comptime AppRouter: type,
    options: Options(AppRouter),
    allocator: Allocator,
    io: Io,
    message: []const u8,
    writer: *Writer,
) !bool {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, message, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try writeLone(writer, .{ .code = .PARSE_ERROR, .message = "Unable to parse message as JSON" });
            return true;
        },
    };

    const is_batch = parsed == .array;
    const values: []const std.json.Value = if (is_batch) parsed.array.items else &.{parsed};
    if (is_batch and values.len == 0) {
        try writeLone(writer, .{ .code = .BAD_REQUEST, .message = "Batch is empty" });
        return true;
    }
    if (options.max_batch_size) |maximum| if (values.len > maximum) {
        try writeLone(writer, .{ .code = .BAD_REQUEST, .message = "Batch call exceeds maximum size" });
        return true;
    };

    const calls = try allocator.alloc(Planned, values.len);
    var paths: std.ArrayList(u8) = .empty;
    for (values, calls) |value, *call| {
        call.* = try plan(AppRouter, allocator, value);
        if (call.path) |path| {
            if (paths.items.len > 0) try paths.append(allocator, ',');
            try paths.appendSlice(allocator, path);
        }
    }

    const request: Request = .{
        .allocator = allocator,
        .io = io,
        .method = .POST,
        .path = paths.items,
        .body = message,
    };
    try runCalls(AppRouter, options, &request, calls);

    var response_count: usize = 0;
    for (calls) |call| {
        if (call.id != null) response_count += 1;
    }
    if (response_count == 0) return false;

    var stringify: Stringify = .{ .writer = writer };
    if (is_batch) try stringify.beginArray();
    for (calls) |call| {
        if (call.id != null) try writeResponse(&stringify, call);
    }
    if (is_batch) try stringify.endArray();
    return true;
}

/// Validates one request and finds its procedure, recording any failure on the result.
fn plan(comptime AppRouter: type, allocator: Allocator, value: std.json.Value) !Planned {
    const invalid: Failure = .{ .code = .BAD_REQUEST, .message = "Invalid JSON-RPC 2.0 request" };
    if (value != .object) return .{ .id = .null, .failure = invalid };
    const object = value.object;
    const id = object.get("id");
    const version = object.get("jsonrpc");
    const method = object.get("method");
    if (version == null or version.? != .string or !std.mem.eql(u8, version.?.string, "2.0") or
        method == null or method.? != .string)
    {
        return .{ .id = id orelse .null, .failure = invalid };
    }

    var planned: Planned = .{ .id = id, .path = method.?.string, .params = object.get("params") };
    const handler = AppRouter.lookup(method.?.string) orelse {
        planned.failure = .{ .code = .NOT_FOUND, .message = try std.fmt.allocPrint(allocator, "No procedure found on path \"{s}\"", .{method.?.string}) };
        return planned;
    };
    planned.kind = handler.kind;
    if (handler.kind == .subscription) {
        planned.failure = .{ .code = .METHOD_NOT_SUPPORTED, .message = "Subscriptions are not served over JSON-RPC" };
    }
    return planned;
}

fn runCalls(comptime AppRouter: type, options: Options(AppRouter), request: *const Request, calls: []Planned) !void {
    var context: ?AppRouter.Context = null;
    for (calls) |*planned| {
        if (planned.failure != null) continue;
        if (context == null) {
            context = options.createContext(request) catch |err| {
                const failure = Failure.fromError(err);
                for (calls) |*call| {
                    if (call.failure == null) call.failure = failure;
                }
                break;
            };
        }
        var call: Call = .{
            .allocator = request.allocator,
            .io = request.io,
            .request = request,
            .path = planned.path.?,
            .kind = planned.kind,
            .raw_input = planned.params,
        };
        AppRouter.lookup(planned.path.?).?.handle(&call, context.?) catch |err| {
            planned.failure = call.failureFor(err);
            continue;
        };
        planned.output = call.output;
    }

    if (options.onError) |onError| for (calls) |planned| {
        if (planned.failure) |failure| onError(request, planned.path, failure);
    };
}

fn writeResponse(stringify: *Stringify, planned: Planned) Writer.Error!void {
    try stringify.beginObject();
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("id");
    try stringify.write(planned.id.?);
    if (planned.failure) |failure| {
        try stringify.objectField("error");
        try resolve.writeErrorShape(stringify, failure, planned.path);
    } else {
        try stringify.objectField("result");
        if (planned.output) |output| {
            try stringify.beginWriteRaw();
            try stringify.writer.writeAll(output);
            stringify.endWriteRaw();
        } else {
            try stringify.write(null);
        }
    }
    try stringify.endObject();
}

/// A response to a message that could not be read as requests.
fn writeLone(writer: *Writer, failure: Failure) Writer.Error!void {
    var stringify: Stringify = .{ .writer = writer };
    try writeResponse(&stringify, .{ .id = .null, .failure = failure });
}
