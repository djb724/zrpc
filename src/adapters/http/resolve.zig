//! tRPC v11 over HTTP: turns a request into a response written through a
//! `Responder`, independent of the HTTP server that received it.
//!
//!   - queries are GET, mutations POST, subscriptions GET answered with SSE
//!   - `?batch=1` runs comma-separated paths with inputs keyed "0", "1", ...
//!   - success is `{"result":{"data":...}}`, failure `{"error":{"message","code","data"}}`

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Stringify = std.json.Stringify;
const Header = std.http.Header;

const Context = @import("Context.zig");
const errors = @import("../../errors.zig");
const procedure = @import("../../procedure.zig");
const subscription = @import("../../subscription.zig");
const Failure = errors.Failure;

/// How a transport sends what `handle` produces.
pub const Responder = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Sends a complete response.
        respond: *const fn (context: *anyopaque, status: u16, headers: []const Header, body: []const u8) anyerror!void,
        /// Starts a `200` response whose body is written as it is produced.
        startStream: *const fn (context: *anyopaque, headers: []const Header) anyerror!*Writer,
        /// Pushes bytes written so far to the client.
        flush: *const fn (context: *anyopaque) Writer.Error!void,
        /// Ends a streamed response.
        endStream: *const fn (context: *anyopaque) Writer.Error!void,
    };
};

pub fn Options(comptime AppRouter: type) type {
    return struct {
        /// Passed to every procedure.
        state: AppRouter.State,
        allow_batching: bool = true,
        max_batch_size: ?usize = null,
        /// Observes every failure, for logging.
        onError: ?*const fn (context: *const Context, path: []const u8, failure: Failure) void = null,
    };
}

const json_headers = [_]Header{
    .{ .name = "content-type", .value = "application/json" },
    .{ .name = "vary", .value = "trpc-accept, accept" },
};

const event_stream_headers = [_]Header{
    .{ .name = "content-type", .value = "text/event-stream" },
    .{ .name = "cache-control", .value = "no-cache, no-transform" },
    .{ .name = "x-accel-buffering", .value = "no" },
    .{ .name = "vary", .value = "trpc-accept, accept" },
};

const Planned = struct {
    path: []const u8,
    kind: ?procedure.Kind = null,
    raw_input: ?std.json.Value = null,
    failure: ?Failure = null,
    output: ?[]const u8 = null,
};

/// Answers one request. `body` is the request's body, empty when it has none.
pub fn handle(comptime AppRouter: type, options: Options(AppRouter), context: Context, body: []const u8, responder: Responder) !void {
    if (AppRouter.Context != Context) @compileError("the HTTP adapter serves routers made with zrpc.init(State, zrpc.adapters.http.Context)");
    const allocator = context.allocator;
    if (context.method == .HEAD) return responder.vtable.respond(responder.context, 204, json_headers[1..], "");

    const is_batch = std.mem.eql(u8, (try context.queryParam("batch")) orelse "", "1");
    var calls: std.ArrayList(Planned) = .empty;
    if (is_batch) {
        var paths = std.mem.splitScalar(u8, context.path, ',');
        while (paths.next()) |path| try calls.append(allocator, .{ .path = path });
    } else {
        try calls.append(allocator, .{ .path = context.path });
    }

    if (requestFailure(options, context, is_batch, calls.items.len)) |failure| {
        for (calls.items) |*call| call.failure = failure;
    } else {
        try planCalls(AppRouter, context, body, is_batch, calls.items);
    }

    if (!is_batch and calls.items[0].failure == null and calls.items[0].kind == .subscription) {
        return streamSubscription(AppRouter, options, context, responder, calls.items[0]);
    }

    for (calls.items) |*planned| {
        if (planned.failure != null) continue;
        planned.output = AppRouter.lookup(planned.path).?.handle(allocator, options.state, context, planned.raw_input, null) catch |err| {
            planned.failure = Failure.fromError(err);
            continue;
        };
    }

    for (calls.items) |planned| {
        if (planned.failure) |failure| if (options.onError) |onError| onError(&context, planned.path, failure);
    }

    var response_body: Writer.Allocating = .init(allocator);
    var stringify: Stringify = .{ .writer = &response_body.writer };
    if (is_batch) {
        try stringify.beginArray();
        for (calls.items) |planned| try writeEnvelope(&stringify, planned);
        try stringify.endArray();
    } else {
        try writeEnvelope(&stringify, calls.items[0]);
    }
    try responder.vtable.respond(responder.context, batchStatus(calls.items), &json_headers, response_body.written());
}

fn requestFailure(options: anytype, context: Context, is_batch: bool, call_count: usize) ?Failure {
    if (is_batch and !options.allow_batching) return .{ .code = .BAD_REQUEST, .message = "Batching is not enabled on the server" };
    if (options.max_batch_size) |maximum| if (call_count > maximum) {
        return .{ .code = .BAD_REQUEST, .message = "Batch call exceeds maximum size" };
    };
    switch (context.method) {
        .GET, .POST => {},
        else => return .{ .code = .METHOD_NOT_SUPPORTED, .message = "Unsupported request method" },
    }
    return null;
}

/// Finds each call's procedure and input, recording any failure on the call.
fn planCalls(comptime AppRouter: type, context: Context, body: []const u8, is_batch: bool, calls: []Planned) !void {
    const allocator = context.allocator;
    const input_text: ?[]const u8 = if (context.method == .GET)
        try context.queryParam("input")
    else if (body.len > 0) body else null;

    var input: ?std.json.Value = null;
    if (input_text) |text| if (text.len > 0) {
        input = std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                for (calls) |*call| call.failure = .{ .code = .PARSE_ERROR, .message = "Unable to parse input as JSON" };
                return;
            },
        };
    };
    if (is_batch and input != null and input.? != .object) {
        for (calls) |*call| call.failure = .{ .code = .BAD_REQUEST, .message = "\"input\" needs to be an object when doing a batch call" };
        return;
    }

    var batch_kind: ?procedure.Kind = null;
    for (calls, 0..) |*call, index| {
        if (is_batch) {
            if (input) |inputs| call.raw_input = inputs.object.get(try std.fmt.allocPrint(allocator, "{d}", .{index}));
        } else {
            call.raw_input = input;
        }

        const handler = AppRouter.lookup(call.path) orelse {
            call.failure = .{ .code = .NOT_FOUND, .message = try std.fmt.allocPrint(allocator, "No procedure found on path \"{s}\"", .{call.path}) };
            continue;
        };
        call.kind = handler.kind;

        const accepted_method: std.http.Method = if (handler.kind == .mutation) .POST else .GET;
        if (context.method != accepted_method) {
            call.failure = .{ .code = .METHOD_NOT_SUPPORTED, .message = try std.fmt.allocPrint(
                allocator,
                "Unsupported {s}-request to {s} procedure at path \"{s}\"",
                .{ @tagName(context.method), @tagName(handler.kind), call.path },
            ) };
        } else if (is_batch and handler.kind == .subscription) {
            call.failure = .{ .code = .BAD_REQUEST, .message = "Cannot batch subscription calls" };
        } else if (batch_kind != null and batch_kind.? != handler.kind) {
            call.failure = .{ .code = .BAD_REQUEST, .message = "Cannot mix procedure types in call" };
        }
        batch_kind = batch_kind orelse handler.kind;

        if (handler.kind == .subscription) call.raw_input = try withLastEventId(context, call.raw_input);
    }
}

/// Passes a reconnecting client's last event id to the subscription as `input.lastEventId`.
fn withLastEventId(context: Context, raw_input: ?std.json.Value) !?std.json.Value {
    const last_event_id = context.header("last-event-id") orelse
        (try context.queryParam("lastEventId")) orelse
        (try context.queryParam("Last-Event-Id")) orelse
        return raw_input;
    var object: std.json.ObjectMap = .empty;
    if (raw_input) |input| switch (input) {
        .object => |existing| object = try existing.clone(context.allocator),
        else => return raw_input,
    };
    try object.put(context.allocator, "lastEventId", .{ .string = last_event_id });
    return .{ .object = object };
}

/// Runs a subscription, streaming what it emits as server-sent events.
fn streamSubscription(
    comptime AppRouter: type,
    options: Options(AppRouter),
    context: Context,
    responder: Responder,
    planned: Planned,
) !void {
    const writer = try responder.vtable.startStream(responder.context, &event_stream_headers);
    defer responder.vtable.endStream(responder.context) catch {};
    var sink: subscription.EventSink = .{ .writer = writer, .context = responder.context, .flushFn = responder.vtable.flush };
    sink.send(.{ .name = subscription.connected_event, .data = "{}" }) catch return;

    _ = AppRouter.lookup(planned.path).?.handle(context.allocator, options.state, context, planned.raw_input, &sink) catch |err| {
        if (err == error.Canceled) return;
        const failure = Failure.fromError(err);
        if (options.onError) |onError| onError(&context, planned.path, failure);
        var shape: Writer.Allocating = .init(context.allocator);
        var stringify: Stringify = .{ .writer = &shape.writer };
        try errors.writeShape(&stringify, failure, planned.path);
        sink.send(.{ .name = subscription.serialized_error_event, .data = shape.written() }) catch {};
        return;
    };
    sink.send(.{ .name = subscription.return_event }) catch {};
}

fn writeEnvelope(stringify: *Stringify, planned: Planned) Writer.Error!void {
    try stringify.beginObject();
    if (planned.failure) |failure| {
        try stringify.objectField("error");
        try errors.writeShape(stringify, failure, planned.path);
    } else {
        try stringify.objectField("result");
        try stringify.beginObject();
        if (planned.output) |output| {
            try stringify.objectField("data");
            try stringify.beginWriteRaw();
            try stringify.writer.writeAll(output);
            stringify.endWriteRaw();
        }
        try stringify.endObject();
    }
    try stringify.endObject();
}

/// The shared status of every call, or 207 when they differ.
fn batchStatus(calls: []const Planned) u16 {
    var status: ?u16 = null;
    for (calls) |call| {
        const call_status: u16 = if (call.failure) |failure| failure.code.httpStatus() else 200;
        if (status != null and status.? != call_status) return 207;
        status = call_status;
    }
    return status orelse 200;
}
