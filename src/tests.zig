//! Tests that drive whole requests through the router, middleware and wire format.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Header = std.http.Header;

const zrpc = @import("root.zig");
const z = zrpc.z;
const Call = zrpc.Call;

const Context = struct { user: ?[]const u8 };
const SignedInContext = struct { user: []const u8 };

const t = zrpc.init(Context);

fn requireUser(call: *Call, context: Context, next: anytype) anyerror!void {
    const user = context.user orelse return call.fail(.UNAUTHORIZED, "sign in first", .{});
    return next.run(SignedInContext{ .user = user });
}

const signed_in = t.procedure.use(requireUser);

const GreetInput = z.object(.{ .name = z.string(.{ .min_length = 1 }) });
const AddInput = z.object(.{ .a = z.int(i64, .{}), .b = z.int(i64, .{}) });
const CountInput = z.object(.{ .to = z.int(u32, .{ .max = 10 }) });

fn greet(call: *Call, context: Context, input: GreetInput.Output) ![]const u8 {
    _ = context;
    return std.fmt.allocPrint(call.allocator, "hello {s}", .{input.name});
}

fn add(call: *Call, context: Context, input: AddInput.Output) !i64 {
    _ = call;
    _ = context;
    return input.a + input.b;
}

fn whoAmI(call: *Call, context: SignedInContext) ![]const u8 {
    _ = call;
    return context.user;
}

fn count(call: *Call, context: Context, input: CountInput.Output, emitter: *zrpc.Emitter(u32)) !void {
    _ = call;
    _ = context;
    for (1..input.to + 1) |number| try emitter.emit(@intCast(number));
}

const AppRouter = t.router(.{
    .greet = t.procedure.input(GreetInput).query(greet),
    .math = t.router(.{
        .add = t.procedure.input(AddInput).mutation(add),
    }),
    .whoAmI = signed_in.query(whoAmI),
    .count = t.procedure.input(CountInput).subscription(count),
});

fn createContext(request: *const zrpc.Request) anyerror!Context {
    return .{ .user = request.header("authorization") };
}

/// Captures what `resolve.handle` sends.
const MemoryResponder = struct {
    status: u16 = 0,
    body: std.Io.Writer.Allocating,

    fn interface(responder: *MemoryResponder) zrpc.resolve.Responder {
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
    const request: zrpc.Request = .{
        .allocator = arena,
        .io = testing.io,
        .method = method,
        .path = path,
        .query = query,
        .headers = headers,
        .body = body,
    };
    var responder: MemoryResponder = .{ .body = .init(arena) };
    try zrpc.resolve.handle(AppRouter, .{ .createContext = createContext }, &request, responder.interface());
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
            "{\"error\":{\"message\":\"Input validation failed\",\"code\":-32600,\"data\":{\"code\":\"BAD_REQUEST\",\"httpStatus\":400,\"path\":\"math.add\",\"issues\":[" ++
            "{\"code\":\"invalid_type\",\"path\":[\"a\"],\"message\":\"expected integer, received string\"}," ++
            "{\"code\":\"invalid_type\",\"path\":[\"b\"],\"message\":\"expected integer, received undefined\"}]}}}]",
        sent.body,
    );
}

test "middleware can stop a call or narrow the context" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const refused = try send(arena.allocator(), .GET, "whoAmI", "", "", &.{});
    try testing.expectEqual(401, refused.status);
    try testing.expect(std.mem.indexOf(u8, refused.body, "\"message\":\"sign in first\"") != null);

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
    var caller: zrpc.Caller(AppRouter) = .{ .allocator = arena.allocator(), .io = testing.io, .context = .{ .user = null } };
    try testing.expectEqual(5, try caller.call(.@"math.add", .{ .a = 2, .b = 3 }));
    try testing.expectError(error.Unauthorized, caller.call(.whoAmI, {}));
    try testing.expectEqualStrings("sign in first", caller.failure.?.message);
}

test "the client talks to the HTTP server" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var server = try io.concurrent(zrpc.adapters.http.Server(AppRouter).serve, .{
        testing.allocator, io, &listener, .{ .resolve = .{ .createContext = createContext } },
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

/// Runs one JSON-RPC message and returns the response text.
fn sendRpc(arena: Allocator, message: []const u8) ![]const u8 {
    var response: std.Io.Writer.Allocating = .init(arena);
    _ = try zrpc.adapters.rpc.handleMessage(AppRouter, .{ .createContext = createContext }, arena, testing.io, message, &response.writer);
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
            "{\"jsonrpc\":\"2.0\",\"id\":\"b\",\"error\":{\"message\":\"Input validation failed\",\"code\":-32600,\"data\":{\"code\":\"BAD_REQUEST\",\"httpStatus\":400,\"path\":\"math.add\",\"issues\":[" ++
            "{\"code\":\"invalid_type\",\"path\":[\"a\"],\"message\":\"expected integer, received string\"}]}}}]",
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
    var server = try io.concurrent(zrpc.adapters.rpc.Server(AppRouter).serve, .{
        testing.allocator, io, &listener, .{ .createContext = createContext },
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
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"whoAmI\"}\n",
    );
    try stream_writer.interface.flush();
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"hello Ada\"}",
        (try stream_reader.interface.takeDelimiter('\n')).?,
    );
    const refused = (try stream_reader.interface.takeDelimiter('\n')).?;
    try testing.expect(std.mem.indexOf(u8, refused, "\"message\":\"sign in first\"") != null);
}
