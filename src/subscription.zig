//! Subscriptions over server-sent events, in the format of tRPC v11's
//! `httpSubscriptionLink`.
//!
//! The stream opens with `event: connected`, carries one `data:` line of JSON
//! per emitted value (with `id:` for tracked values), and closes with
//! `event: return` or `event: serialized-error`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const json = @import("json.zig");

pub const connected_event = "connected";
pub const ping_event = "ping";
pub const return_event = "return";
pub const serialized_error_event = "serialized-error";

/// Where SSE frames are written. `flush` must push buffered bytes to the client.
pub const EventSink = struct {
    writer: *Writer,
    context: *anyopaque,
    flushFn: *const fn (context: *anyopaque) Writer.Error!void,

    pub const Event = struct {
        name: ?[]const u8 = null,
        data: []const u8 = "",
        id: ?[]const u8 = null,
    };

    /// Writes one frame and flushes it. A failed write means the client went away.
    pub fn send(sink: *EventSink, event: Event) error{Canceled}!void {
        sink.writeFrame(event) catch return error.Canceled;
        sink.flushFn(sink.context) catch return error.Canceled;
    }

    fn writeFrame(sink: *EventSink, event: Event) Writer.Error!void {
        if (event.name) |name| try sink.writer.print("event: {s}\n", .{name});
        try sink.writer.print("data: {s}\n", .{event.data});
        if (event.id) |id| try sink.writer.print("id: {s}\n", .{id});
        try sink.writer.writeAll("\n");
    }
};

/// Handed to a subscription resolver to send values to the client.
pub fn Emitter(comptime T: type) type {
    return struct {
        /// The request's allocator.
        allocator: Allocator,
        sink: *EventSink,
        /// Validates each value against the procedure's output schema, if any.
        check: *const fn (allocator: Allocator, value: T) anyerror!void,

        const Self = @This();
        pub const Value = T;

        /// Sends `value`. Returns `error.Canceled` once the client has disconnected;
        /// resolvers should stop then.
        pub fn emit(self: *Self, value: T) anyerror!void {
            return self.send(value, null);
        }

        /// Sends `value` with an id. A reconnecting client passes the last id it
        /// saw back as `lastEventId` in the input.
        pub fn emitTracked(self: *Self, id: []const u8, value: T) anyerror!void {
            return self.send(value, id);
        }

        fn send(self: *Self, value: T, id: ?[]const u8) anyerror!void {
            try self.check(self.allocator, value);
            const data = try json.encodeAlloc(self.allocator, value);
            defer self.allocator.free(data);
            try self.sink.send(.{ .data = data, .id = id });
        }
    };
}

/// Reads SSE frames from a stream, for clients.
pub const EventReader = struct {
    reader: *std.Io.Reader,
    data: std.ArrayList(u8) = .empty,

    pub const Event = struct {
        name: []const u8,
        data: []const u8,
        id: ?[]const u8,
    };

    /// The next complete event, or `null` at the end of the stream. The event
    /// is valid until the next call.
    pub fn next(self: *EventReader, allocator: std.mem.Allocator) !?Event {
        var name: []const u8 = "message";
        var id: ?[]const u8 = null;
        var seen_field = false;
        self.data.clearRetainingCapacity();
        while (true) {
            const line = self.reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
                error.EndOfStream => return null,
                else => |other| return other,
            };
            const trimmed = std.mem.trimEnd(u8, line, "\r\n");
            if (trimmed.len == 0) {
                if (seen_field) return .{ .name = name, .data = self.data.items, .id = id };
                continue;
            }
            if (trimmed[0] == ':') continue;
            seen_field = true;
            const separator = std.mem.indexOfScalar(u8, trimmed, ':') orelse trimmed.len;
            const field = trimmed[0..separator];
            var value = if (separator < trimmed.len) trimmed[separator + 1 ..] else "";
            if (value.len > 0 and value[0] == ' ') value = value[1..];
            if (std.mem.eql(u8, field, "event")) {
                name = try allocator.dupe(u8, value);
            } else if (std.mem.eql(u8, field, "data")) {
                if (self.data.items.len > 0) try self.data.append(allocator, '\n');
                try self.data.appendSlice(allocator, value);
            } else if (std.mem.eql(u8, field, "id")) {
                id = try allocator.dupe(u8, value);
            }
        }
    }
};

test "frames written by the sink read back as events" {
    const allocator = std.testing.allocator;
    var output: Writer.Allocating = .init(allocator);
    defer output.deinit();
    var sink: EventSink = .{ .writer = &output.writer, .context = undefined, .flushFn = noFlush };
    try sink.send(.{ .name = connected_event, .data = "{}" });
    try sink.send(.{ .data = "{\"n\":1}", .id = "7" });

    var input: std.Io.Reader = .fixed(output.written());
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var reader: EventReader = .{ .reader = &input };
    const first = (try reader.next(arena.allocator())).?;
    try std.testing.expectEqualStrings(connected_event, first.name);
    const second = (try reader.next(arena.allocator())).?;
    try std.testing.expectEqualStrings("{\"n\":1}", second.data);
    try std.testing.expectEqualStrings("7", second.id.?);
    try std.testing.expectEqual(null, try reader.next(arena.allocator()));
}

fn noFlush(context: *anyopaque) Writer.Error!void {
    _ = context;
}
