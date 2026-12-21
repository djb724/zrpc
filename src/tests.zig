//! Tests that drive whole requests through the router, middleware and wire format.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Header = std.http.Header;

const zrpc = @import("root.zig");
const z = zrpc.z;

const State = struct {};
const Context = zrpc.adapters.http.Context;
const SignedInContext = zrpc.Mount(Context, "user", []const u8);

const t = zrpc.init(State, Context);

fn requireUser(state: State, context: Context, next: anytype) !@TypeOf(next).Output {
    const user = context.header("authorization") orelse return error.Unauthorized;
    return next.run(state, zrpc.extend(Context, context, "user", user));
}

const signed_in = t.procedure.use(SignedInContext, requireUser);

const GreetInput = z.object(.{ .name = z.string(.{ .min_length = 1 }) });
const AddInput = z.object(.{ .a = z.int(i64, .{}), .b = z.int(i64, .{}) });
const CountInput = z.object(.{ .to = z.int(u32, .{ .max = 10 }) });

/// Resolvers that work with any adapter's context.
fn Resolvers(comptime ResolverContext: type) type {
    return struct {
        fn greet(state: State, context: ResolverContext, input: GreetInput.Output) ![]const u8 {
            _ = state;
            return std.fmt.allocPrint(context.allocator, "hello {s}", .{input.name});
        }

        fn add(state: State, context: ResolverContext, input: AddInput.Output) i64 {
            _ = state;
            _ = context;
            return input.a + input.b;
        }
    };
}

fn whoAmI(state: State, context: SignedInContext) []const u8 {
    _ = state;
    return context.user;
}

fn count(state: State, context: Context, input: CountInput.Output, emitter: *zrpc.Emitter(u32)) !void {
    _ = state;
    _ = context;
    for (1..input.to + 1) |number| try emitter.emit(@intCast(number));
}

const AppRouter = t.router(.{
    .greet = t.procedure.input(GreetInput).query(Resolvers(Context).greet),
    .math = t.router(.{
        .add = t.procedure.input(AddInput).mutation(Resolvers(Context).add),
    }),
    .whoAmI = signed_in.query(whoAmI),
    .count = t.procedure.input(CountInput).subscription(count),
});

/// Captures what `resolve.handle` sends.
const MemoryResponder = struct {
    status: u16 = 0,
    body: std.Io.Writer.Allocating,

    fn interface(responder: *MemoryResponder) zrpc.adapters.http.resolve.Responder {
        return .{ .context = responder, .vtable = &.{
            .respond = respond,
            .startStream = startStream,
            .flush = flush,
            .endStream = flush,
        } };
    }

    fn respond(context: *anyopaque, status: u16, headers: []const Header, body: []const u8) anyerror!void {
        _ = headers;
        const responder: *MemoryResponder = @ptrCast(@alignCast(context));
        responder.status = status;
        try responder.body.writer.writeAll(body);
    }

    fn startStream(context: *anyopaque, headers: []const Header) anyerror!*std.Io.Writer {
        _ = headers;
        const responder: *MemoryResponder = @ptrCast(@alignCast(context));
        responder.status = 200;
        return &responder.body.writer;
    }

    fn flush(context: *anyopaque) std.Io.Writer.Error!void {
        _ = context;
    }
};

const Sent = struct { status: u16, body: []const u8 };

fn send(arena: Allocator, method: std.http.Method, path: []const u8, query: []const u8, body: []const u8, headers: []const Header) !Sent {
    const context: Context = .{
        .allocator = arena,
        .io = testing.io,
        .method = method,
        .path = path,
        .query = query,
        .headers = headers,
    };
    var responder: MemoryResponder = .{ .body = .init(arena) };
    try zrpc.adapters.http.resolve.handle(AppRouter, .{ .state = .{} }, context, body, responder.interface());
    return .{ .status = responder.status, .body = responder.body.written() };
}

test "a query returns its result in the envelope" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sent = try send(arena.allocator(), .GET, "greet", "input=%7B%22name%22%3A%22Ada%22%7D", "", &.{});
    try testing.expectEqual(200, sent.status);
    try testing.expectEqualStrings("{\"result\":{\"data\":\"hello Ada\"}}", sent.body);
}

test "a batch with mixed outcomes answers 207 with per-call envelopes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sent = try send(arena.allocator(), .POST, "math.add,math.add", "batch=1", "{\"0\":{\"a\":2,\"b\":3},\"1\":{\"a\":\"x\"}}", &.{});
    try testing.expectEqual(207, sent.status);
    try testing.expectEqualStrings(
        "[{\"result\":{\"data\":5}}," ++
            "{\"error\":{\"message\":\"BadRequest\",\"code\":-32600,\"data\":{\"code\":\"BAD_REQUEST\",\"httpStatus\":400,\"path\":\"math.add\"}}}]",
        sent.body,
    );
}

test "middleware can stop a call or narrow the context" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const refused = try send(arena.allocator(), .GET, "whoAmI", "", "", &.{});
    try testing.expectEqual(401, refused.status);

    const allowed = try send(arena.allocator(), .GET, "whoAmI", "", "", &.{.{ .name = "Authorization", .value = "ada" }});
    try testing.expectEqualStrings("{\"result\":{\"data\":\"ada\"}}", allowed.body);
}

test "a request with the wrong method or path fails without running" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(405, (try send(arena.allocator(), .POST, "greet", "", "{\"name\":\"Ada\"}", &.{})).status);
    try testing.expectEqual(404, (try send(arena.allocator(), .GET, "missing", "", "", &.{})).status);
}

test "a subscription streams server-sent events" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sent = try send(arena.allocator(), .GET, "count", "input=%7B%22to%22%3A2%7D", "", &.{});
    try testing.expectEqualStrings(
        "event: connected\ndata: {}\n\n" ++
            "data: 1\n\n" ++
            "data: 2\n\n" ++
            "event: return\ndata: \n\n",
        sent.body,
    );
}

test "a caller runs procedures in-process" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var caller: zrpc.Caller(AppRouter) = .{ .allocator = arena.allocator(), .state = .{}, .context = callerContext(arena.allocator()) };
    try testing.expectEqual(5, try caller.call(.@"math.add", .{ .a = 2, .b = 3 }));
    try testing.expectError(error.Unauthorized, caller.call(.whoAmI, {}));
}

const Trace = struct {
    steps: [4][]const u8 = undefined,
    len: usize = 0,

    fn add(trace: *Trace, step: []const u8) void {
        trace.steps[trace.len] = step;
        trace.len += 1;
    }
};

fn callerContext(allocator: Allocator) Context {
    return .{ .allocator = allocator, .io = testing.io, .method = .GET, .path = "" };
}

const TracedState = struct { trace: *Trace };
const traced = zrpc.init(TracedState, Context);

fn traceAround(state: TracedState, context: Context, next: anytype) !@TypeOf(next).Output {
    state.trace.add("before");
    const result = next.run(state, context) catch |err| {
        state.trace.add("after failure");
        return err;
    };
    state.trace.add("after success");
    return result;
}

fn conflict(state: TracedState, context: Context) error{Conflict}!void {
    _ = context;
    state.trace.add("resolver");
    return error.Conflict;
}

const TracedRouter = traced.router(.{
    .traced = traced.procedure.use(Context, traceAround).mutation(conflict),
});

test "middleware resumes after the rest of the chain and sees its failure" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var trace: Trace = .{};
    var caller: zrpc.Caller(TracedRouter) = .{ .allocator = arena.allocator(), .state = .{ .trace = &trace }, .context = callerContext(arena.allocator()) };

    try testing.expectError(error.Conflict, caller.call(.traced, {}));
    try testing.expectEqualDeep(&[_][]const u8{ "before", "resolver", "after failure" }, trace.steps[0..trace.len]);
}

test "the client talks to the HTTP server" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var server = try io.concurrent(zrpc.adapters.http.Server(AppRouter).serve, .{
        testing.allocator, io, &listener, .{ .resolve = .{ .state = .{} } },
    });
    defer server.cancel(io) catch {};

    var http_client: std.http.Client = .{ .allocator = testing.allocator, .io = io };
    defer http_client.deinit();
    const base_url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/trpc", .{listener.socket.address.getPort()});
    var client: zrpc.Client(AppRouter) = .{ .http_client = &http_client, .base_url = base_url };

    try testing.expectEqualStrings("hello Ada", try client.query(arena.allocator(), .greet, .{ .name = "Ada" }));
    try testing.expectEqual(5, try client.mutation(arena.allocator(), .@"math.add", .{ .a = 2, .b = 3 }));
    try testing.expectError(error.BadRequest, client.query(arena.allocator(), .greet, .{ .name = "" }));
    try testing.expectEqual(zrpc.Code.BAD_REQUEST, client.failure.?.code);

    const subscription = try client.subscribe(arena.allocator(), .count, .{ .to = 3 });
    defer subscription.deinit();
    try testing.expectEqual(1, (try subscription.next()).?);
    try testing.expectEqual(2, (try subscription.next()).?);
    try testing.expectEqual(3, (try subscription.next()).?);
    try testing.expectEqual(null, try subscription.next());
}

const RpcContext = zrpc.adapters.rpc.Context;
const rpc = zrpc.init(State, RpcContext);

fn refuse(state: State, context: RpcContext) error{Unauthorized}!void {
    _ = state;
    _ = context;
    return error.Unauthorized;
}

const RpcRouter = rpc.router(.{
    .greet = rpc.procedure.input(GreetInput).query(Resolvers(RpcContext).greet),
    .math = rpc.router(.{
        .add = rpc.procedure.input(AddInput).mutation(Resolvers(RpcContext).add),
    }),
    .refuse = rpc.procedure.query(refuse),
});

/// Runs one JSON-RPC message and returns the response text.
fn sendRpc(arena: Allocator, message: []const u8) ![]const u8 {
    var response: std.Io.Writer.Allocating = .init(arena);
    _ = try zrpc.adapters.rpc.handleMessage(RpcRouter, .{ .state = .{} }, arena, testing.io, null, message, &response.writer);
    return response.written();
}

test "a JSON-RPC request returns its result" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"hello Ada\"}",
        try sendRpc(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"greet\",\"params\":{\"name\":\"Ada\"}}"),
    );
}

test "a JSON-RPC batch answers every call but notifications" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const response = try sendRpc(arena.allocator(),
        \\[{"jsonrpc":"2.0","id":"a","method":"math.add","params":{"a":2,"b":3}},
        \\ {"jsonrpc":"2.0","method":"math.add","params":{"a":1,"b":1}},
        \\ {"jsonrpc":"2.0","id":"b","method":"math.add","params":{"a":"x","b":1}}]
    );
    try testing.expectEqualStrings(
        "[{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"result\":5}," ++
            "{\"jsonrpc\":\"2.0\",\"id\":\"b\",\"error\":{\"message\":\"BadRequest\",\"code\":-32600,\"data\":{\"code\":\"BAD_REQUEST\",\"httpStatus\":400,\"path\":\"math.add\"}}}]",
        response,
    );
}

test "a JSON-RPC message that cannot run fails without running" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const unparsable = try sendRpc(arena.allocator(), "{\"jsonrpc\":");
    try testing.expect(std.mem.startsWith(u8, unparsable, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"message\":\"Unable to parse message as JSON\",\"code\":-32700"));
    const missing = try sendRpc(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"missing\"}");
    try testing.expect(std.mem.indexOf(u8, missing, "\"code\":-32004") != null);
}

test "the JSON-RPC server answers each line on one connection" {
    const io = testing.io;
    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var server = try io.concurrent(zrpc.adapters.rpc.Server(RpcRouter).serve, .{
        testing.allocator, io, &listener, .{ .state = .{} },
    });
    defer server.cancel(io) catch {};

    const server_address: std.Io.net.IpAddress = try .parse("127.0.0.1", listener.socket.address.getPort());
    const stream = try server_address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var send_buffer: [256]u8 = undefined;
    var receive_buffer: [256]u8 = undefined;
    var stream_writer = stream.writer(io, &send_buffer);
    var stream_reader = stream.reader(io, &receive_buffer);

    try stream_writer.interface.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"greet\",\"params\":{\"name\":\"Ada\"}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"refuse\"}\n",
    );
    try stream_writer.interface.flush();
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"hello Ada\"}",
        (try stream_reader.interface.takeDelimiter('\n')).?,
    );
    const refused = (try stream_reader.interface.takeDelimiter('\n')).?;
    try testing.expect(std.mem.indexOf(u8, refused, "\"code\":\"UNAUTHORIZED\"") != null);
}
