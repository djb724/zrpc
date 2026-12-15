//! The transport-independent server: turns a `Request` into a tRPC v11
//! response written through a `Responder`.
//!
//!   - queries are GET, mutations POST, subscriptions GET answered with SSE
//!   - `?batch=1` runs comma-separated paths with inputs keyed "0", "1", ...
//!   - success is `{"result":{"data":...}}`, failure `{"error":{"message","code","data"}}`

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Stringify = std.json.Stringify;
const Header = std.http.Header;

const Call = @import("Call.zig");
const Request = @import("Request.zig");
const errors = @import("errors.zig");
const json = @import("json.zig");
const subscription = @import("subscription.zig");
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
        /// Builds the context shared by every call of one request.
        createContext: *const fn (request: *const Request) anyerror!AppRouter.Context,
        allow_batching: bool = true,
        max_batch_size: ?usize = null,
        /// Observes every failure, for logging.
        onError: ?*const fn (request: *const Request, path: ?[]const u8, failure: Failure) void = null,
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
    kind: ?Call.Kind = null,
    raw_input: ?std.json.Value = null,
    failure: ?Failure = null,
    output: ?[]const u8 = null,
};

pub fn handle(comptime AppRouter: type, options: Options(AppRouter), request: *const Request, responder: Responder) !void {
    const allocator = request.allocator;
    if (request.method == .HEAD) return responder.vtable.respond(responder.context, 204, json_headers[1..], "");

    const is_batch = std.mem.eql(u8, (try request.queryParam("batch")) orelse "", "1");
    var calls: std.ArrayList(Planned) = .empty;
    if (is_batch) {
        var paths = std.mem.splitScalar(u8, request.path, ',');
        while (paths.next()) |path| try calls.append(allocator, .{ .path = path });
    } else {
        try calls.append(allocator, .{ .path = request.path });
    }

    if (requestFailure(options, request, is_batch, calls.items.len)) |failure| {
        for (calls.items) |*call| call.failure = failure;
    } else {
        try planCalls(AppRouter, request, is_batch, calls.items);
    }

    var context: AppRouter.Context = undefined;
    if (anyRunnable(calls.items)) {
        if (options.createContext(request)) |created| {
            context = created;
        } else |err| {
            const failure = Failure.fromError(err);
            for (calls.items) |*call| {
                if (call.failure == null) call.failure = failure;
            }
        }
    }

    if (!is_batch and calls.items[0].failure == null and calls.items[0].kind == .subscription) {
        return streamSubscription(AppRouter, options, request, responder, &calls.items[0], context);
    }

    for (calls.items) |*planned| {
        if (planned.failure != null) continue;
        var call = newCall(request, planned);
        AppRouter.lookup(planned.path).?.handle(&call, context) catch |err| {
            planned.failure = call.failureFor(err);
            continue;
        };
        planned.output = call.output;
    }

    for (calls.items) |planned| {
        if (planned.failure) |failure| if (options.onError) |onError| onError(request, planned.path, failure);
    }

    var body: Writer.Allocating = .init(allocator);
    var stringify: Stringify = .{ .writer = &body.writer };
    if (is_batch) {
        try stringify.beginArray();
        for (calls.items) |planned| try writeEnvelope(&stringify, planned);
        try stringify.endArray();
    } else {
        try writeEnvelope(&stringify, calls.items[0]);
    }
    try responder.vtable.respond(responder.context, batchStatus(calls.items), &json_headers, body.written());
}

fn requestFailure(options: anytype, request: *const Request, is_batch: bool, call_count: usize) ?Failure {
    if (is_batch and !options.allow_batching) return .{ .code = .BAD_REQUEST, .message = "Batching is not enabled on the server" };
    if (options.max_batch_size) |maximum| if (call_count > maximum) {
        return .{ .code = .BAD_REQUEST, .message = "Batch call exceeds maximum size" };
    };
    switch (request.method) {
        .GET, .POST => {},
        else => return .{ .code = .METHOD_NOT_SUPPORTED, .message = "Unsupported request method" },
    }
    return null;
}

/// Finds each call's procedure and input, recording any failure on the call.
fn planCalls(comptime AppRouter: type, request: *const Request, is_batch: bool, calls: []Planned) !void {
    const allocator = request.allocator;
    const input_text: ?[]const u8 = if (request.method == .GET)
        try request.queryParam("input")
    else if (request.body.len > 0) request.body else null;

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

    var batch_kind: ?Call.Kind = null;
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
        if (request.method != accepted_method) {
            call.failure = .{ .code = .METHOD_NOT_SUPPORTED, .message = try std.fmt.allocPrint(
                allocator,
                "Unsupported {s}-request to {s} procedure at path \"{s}\"",
                .{ @tagName(request.method), @tagName(handler.kind), call.path },
            ) };
        } else if (is_batch and handler.kind == .subscription) {
            call.failure = .{ .code = .BAD_REQUEST, .message = "Cannot batch subscription calls" };
        } else if (batch_kind != null and batch_kind.? != handler.kind) {
            call.failure = .{ .code = .BAD_REQUEST, .message = "Cannot mix procedure types in call" };
        }
        batch_kind = batch_kind orelse handler.kind;

        if (handler.kind == .subscription) call.raw_input = try withLastEventId(request, call.raw_input);
    }
}

/// Passes a reconnecting client's last event id to the subscription as `input.lastEventId`.
fn withLastEventId(request: *const Request, raw_input: ?std.json.Value) !?std.json.Value {
    const last_event_id = request.header("last-event-id") orelse
        (try request.queryParam("lastEventId")) orelse
        (try request.queryParam("Last-Event-Id")) orelse
        return raw_input;
    var object: std.json.ObjectMap = .empty;
    if (raw_input) |input| switch (input) {
        .object => |existing| object = try existing.clone(request.allocator),
        else => return raw_input,
    };
    try object.put(request.allocator, "lastEventId", .{ .string = last_event_id });
    return .{ .object = object };
}

fn anyRunnable(calls: []const Planned) bool {
    for (calls) |call| if (call.failure == null) return true;
    return false;
}

fn newCall(request: *const Request, planned: *const Planned) Call {
    return .{
        .allocator = request.allocator,
        .io = request.io,
        .request = request,
        .path = planned.path,
        .kind = planned.kind.?,
        .raw_input = planned.raw_input,
    };
}

fn streamSubscription(
    comptime AppRouter: type,
    options: Options(AppRouter),
    request: *const Request,
    responder: Responder,
    planned: *Planned,
    context: AppRouter.Context,
) !void {
    const writer = try responder.vtable.startStream(responder.context, &event_stream_headers);
    defer responder.vtable.endStream(responder.context) catch {};
    var sink: subscription.EventSink = .{ .writer = writer, .context = responder.context, .flushFn = responder.vtable.flush };
    sink.send(.{ .name = subscription.connected_event, .data = "{}" }) catch return;

    var call = newCall(request, planned);
    call.events = &sink;
    AppRouter.lookup(planned.path).?.handle(&call, context) catch |err| {
        if (err == error.Canceled) return;
        const failure = call.failureFor(err);
        if (options.onError) |onError| onError(request, planned.path, failure);
        var shape: Writer.Allocating = .init(request.allocator);
        var stringify: Stringify = .{ .writer = &shape.writer };
        try writeErrorShape(&stringify, failure, planned.path);
        sink.send(.{ .name = subscription.serialized_error_event, .data = shape.written() }) catch {};
        return;
    };
    sink.send(.{ .name = subscription.return_event }) catch {};
}

fn writeEnvelope(stringify: *Stringify, planned: Planned) Writer.Error!void {
    try stringify.beginObject();
    if (planned.failure) |failure| {
        try stringify.objectField("error");
        try writeErrorShape(stringify, failure, planned.path);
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

/// `{"message", "code", "data": {"code", "httpStatus", "path", "issues"?}}`
pub fn writeErrorShape(stringify: *Stringify, failure: Failure, path: ?[]const u8) Writer.Error!void {
    try stringify.beginObject();
    try stringify.objectField("message");
    try stringify.write(failure.message);
    try stringify.objectField("code");
    try stringify.write(failure.code.jsonRpcCode());
    try stringify.objectField("data");
    try stringify.beginObject();
    try stringify.objectField("code");
    try stringify.write(@tagName(failure.code));
    try stringify.objectField("httpStatus");
    try stringify.write(failure.code.httpStatus());
    if (path) |known| {
        try stringify.objectField("path");
        try stringify.write(known);
    }
    if (failure.issues) |issues| {
        try stringify.objectField("issues");
        try json.write(stringify, issues);
    }
    try stringify.endObject();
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
