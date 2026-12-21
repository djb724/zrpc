//! A typed HTTP client whose calls are checked against the server's router
//! at compile time:
//!
//!     var client: zrpc.Client(AppRouter) = .{ .http_client = &http_client, .base_url = "http://localhost:3000/trpc" };
//!     const user = try client.query(arena, .@"users.byId", .{ .id = 1 });

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const errors = @import("errors.zig");
const json = @import("json.zig");
const procedure = @import("procedure.zig");
const url_encoding = @import("url.zig");
const EventReader = @import("subscription.zig").EventReader;

/// An error the server sent back.
pub const RemoteFailure = struct {
    code: errors.Code,
    message: []const u8,
};

pub fn Client(comptime AppRouter: type) type {
    return struct {
        http_client: *std.http.Client,
        /// The server's base URL, without a trailing slash, e.g. "http://localhost:3000/trpc".
        base_url: []const u8,
        extra_headers: []const std.http.Header = &.{},
        /// Why the last call failed, when the server said so.
        failure: ?RemoteFailure = null,

        const Self = @This();

        /// Everything returned is allocated with `arena`.
        pub fn query(
            self: *Self,
            arena: Allocator,
            comptime path: AppRouter.Path,
            input: AppRouter.ProcedureAt(path).Input,
        ) !AppRouter.ProcedureAt(path).Output {
            if (AppRouter.ProcedureAt(path).kind != .query) @compileError(@tagName(path) ++ " is not a query");
            return self.send(arena, path, input);
        }

        pub fn mutation(
            self: *Self,
            arena: Allocator,
            comptime path: AppRouter.Path,
            input: AppRouter.ProcedureAt(path).Input,
        ) !AppRouter.ProcedureAt(path).Output {
            if (AppRouter.ProcedureAt(path).kind != .mutation) @compileError(@tagName(path) ++ " is not a mutation");
            return self.send(arena, path, input);
        }

        /// Opens a subscription. Call `next` for each value and `deinit` when done.
        pub fn subscribe(
            self: *Self,
            arena: Allocator,
            comptime path: AppRouter.Path,
            input: AppRouter.ProcedureAt(path).Input,
        ) !*Subscription(AppRouter.ProcedureAt(path)) {
            const P = AppRouter.ProcedureAt(path);
            if (P.kind != .subscription) @compileError(@tagName(path) ++ " is not a subscription");
            self.failure = null;
            const url = try self.urlFor(arena, path, input, true);
            const accept: []const std.http.Header = &.{.{ .name = "accept", .value = "text/event-stream" }};
            const subscription = try arena.create(Subscription(P));
            subscription.* = .{ .client = self, .arena = arena, .request = undefined, .response = undefined, .events = undefined };
            subscription.request = try self.http_client.request(.GET, try std.Uri.parse(url), .{
                .keep_alive = false,
                .extra_headers = try std.mem.concat(arena, std.http.Header, &.{ accept, self.extra_headers }),
            });
            errdefer subscription.request.deinit();
            try subscription.request.sendBodiless();
            subscription.response = try subscription.request.receiveHead(&.{});
            const body = subscription.response.reader(&subscription.transfer_buffer);
            if (subscription.response.head.status != .ok) {
                const text = try body.allocRemaining(arena, .unlimited);
                _ = try self.decodeEnvelope(P, arena, text);
                return error.InvalidResponse;
            }
            subscription.events = .{ .reader = body };
            return subscription;
        }

        fn send(self: *Self, arena: Allocator, comptime path: AppRouter.Path, input: anytype) !AppRouter.ProcedureAt(path).Output {
            const P = AppRouter.ProcedureAt(path);
            self.failure = null;
            const is_mutation = P.kind == .mutation;
            const url = try self.urlFor(arena, path, input, !is_mutation);
            var body: Writer.Allocating = .init(arena);
            _ = try self.http_client.fetch(.{
                .location = .{ .url = url },
                .method = if (is_mutation) .POST else .GET,
                .payload = if (is_mutation and P.Input != void) try json.encodeAlloc(arena, input) else null,
                .response_writer = &body.writer,
                .headers = .{ .content_type = if (is_mutation) .{ .override = "application/json" } else .default },
                .extra_headers = self.extra_headers,
            });
            return self.decodeEnvelope(P, arena, body.written());
        }

        fn urlFor(self: *Self, arena: Allocator, comptime path: AppRouter.Path, input: anytype, comptime input_in_query: bool) ![]const u8 {
            var url: Writer.Allocating = .init(arena);
            url.writer.print("{s}/{s}", .{ self.base_url, @tagName(path) }) catch return error.OutOfMemory;
            if (input_in_query and @TypeOf(input) != void) {
                url.writer.writeAll("?input=") catch return error.OutOfMemory;
                url_encoding.percentEncode(&url.writer, try json.encodeAlloc(arena, input)) catch return error.OutOfMemory;
            }
            return url.written();
        }

        fn decodeEnvelope(self: *Self, comptime P: type, arena: Allocator, text: []const u8) !P.Output {
            const envelope = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.InvalidResponse;
            if (envelope != .object) return error.InvalidResponse;
            if (envelope.object.get("error")) |shape| return self.failWith(shape);
            const result = envelope.object.get("result") orelse return error.InvalidResponse;
            if (result != .object) return error.InvalidResponse;
            return procedure.decodeOutput(P, arena, result.object.get("data"));
        }

        /// Records the server's error shape and returns the matching Zig error.
        fn failWith(self: *Self, shape: std.json.Value) errors.Error {
            const failure = parseFailure(shape);
            self.failure = failure;
            return failure.code.toError();
        }

        pub fn Subscription(comptime P: type) type {
            return struct {
                client: *Self,
                arena: Allocator,
                request: std.http.Client.Request,
                response: std.http.Client.Response,
                transfer_buffer: [4096]u8 = undefined,
                events: EventReader,
                /// The id of the last tracked value received.
                last_event_id: ?[]const u8 = null,

                /// The next value, or `null` once the server ends the subscription.
                pub fn next(subscription: *@This()) !?P.Output {
                    while (try subscription.events.next(subscription.arena)) |event| {
                        if (std.mem.eql(u8, event.name, "message")) {
                            if (event.id) |id| if (id.len > 0) {
                                subscription.last_event_id = id;
                            };
                            const data = if (event.data.len == 0)
                                null
                            else
                                std.json.parseFromSliceLeaky(std.json.Value, subscription.arena, event.data, .{}) catch return error.InvalidResponse;
                            return try procedure.decodeOutput(P, subscription.arena, data);
                        }
                        if (std.mem.eql(u8, event.name, "return")) return null;
                        if (std.mem.eql(u8, event.name, "serialized-error")) {
                            const shape = std.json.parseFromSliceLeaky(std.json.Value, subscription.arena, event.data, .{}) catch return error.InvalidResponse;
                            return subscription.client.failWith(shape);
                        }
                    }
                    return null;
                }

                pub fn deinit(subscription: *@This()) void {
                    subscription.request.deinit();
                }
            };
        }
    };
}

fn parseFailure(shape: std.json.Value) RemoteFailure {
    var failure: RemoteFailure = .{ .code = .INTERNAL_SERVER_ERROR, .message = "" };
    if (shape != .object) return failure;
    if (shape.object.get("message")) |message| if (message == .string) {
        failure.message = message.string;
    };
    const data = shape.object.get("data") orelse return failure;
    if (data != .object) return failure;
    const code = data.object.get("code") orelse return failure;
    if (code == .string) failure.code = std.meta.stringToEnum(errors.Code, code.string) orelse .INTERNAL_SERVER_ERROR;
    return failure;
}
