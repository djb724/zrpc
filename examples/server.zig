//! An example zrpc server on http://127.0.0.1:3000/trpc.
//!
//!     zig run --dep zrpc -Mroot=examples/server.zig -Mzrpc=src/root.zig

const std = @import("std");
const zrpc = @import("zrpc");
const z = zrpc.z;
const Call = zrpc.Call;

const Context = struct { user: ?[]const u8 };
const SignedInContext = struct { user: []const u8 };

const t = zrpc.init(Context);

fn requireUser(call: *Call, context: Context, next: anytype) anyerror!void {
    const user = context.user orelse return call.fail(.UNAUTHORIZED, "sign in first", .{});
    return next.run(SignedInContext{ .user = user });
}

const Shape = z.discriminatedUnion("kind", .{
    .circle = z.object(.{ .kind = z.literal("circle"), .radius = z.float(f64, .{ .min = 0 }) }),
    .square = z.object(.{ .kind = z.literal("square"), .side = z.float(f64, .{ .min = 0 }) }),
});
const GreetInput = z.object(.{ .name = z.string(.{ .min_length = 1 }) });
const TickInput = z.object(.{
    .count = z.int(u32, .{ .max = 100 }),
    .lastEventId = z.optional(z.string(.{})),
});

fn greet(call: *Call, context: Context, input: GreetInput.Output) ![]const u8 {
    _ = context;
    return std.fmt.allocPrint(call.allocator, "hello {s}", .{input.name});
}

fn area(call: *Call, context: Context, shape: Shape.Output) !f64 {
    _ = call;
    _ = context;
    return switch (shape) {
        .circle => |circle| std.math.pi * circle.radius * circle.radius,
        .square => |square| square.side * square.side,
    };
}

fn whoAmI(call: *Call, context: SignedInContext) ![]const u8 {
    _ = call;
    return context.user;
}

fn ticks(call: *Call, context: Context, input: TickInput.Output, emitter: *zrpc.Emitter(u32)) !void {
    _ = context;
    const start = if (input.lastEventId) |id| (std.fmt.parseInt(u32, id, 10) catch 0) + 1 else 1;
    for (start..input.count + 1) |tick| {
        try std.Io.sleep(call.io, .fromMilliseconds(100), .awake);
        const id = try std.fmt.allocPrint(call.allocator, "{d}", .{tick});
        try emitter.emitTracked(id, @intCast(tick));
    }
}

const AppRouter = t.router(.{
    .greet = t.procedure.input(GreetInput).query(greet),
    .geometry = t.router(.{
        .area = t.procedure.input(Shape).mutation(area),
    }),
    .whoAmI = t.procedure.use(requireUser).query(whoAmI),
    .ticks = t.procedure.input(TickInput).subscription(ticks),
});

fn createContext(request: *const zrpc.Request) anyerror!Context {
    return .{ .user = request.header("authorization") };
}

fn logError(request: *const zrpc.Request, path: ?[]const u8, failure: zrpc.Failure) void {
    _ = request;
    std.log.warn("{s}: {s} {s}", .{ path orelse "-", @tagName(failure.code), failure.message });
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 3000);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    std.log.info("listening on http://127.0.0.1:3000/trpc", .{});
    try zrpc.adapters.http.Server(AppRouter).serve(init.gpa, io, &listener, .{
        .resolve = .{ .createContext = createContext, .onError = logError },
        .cors_origin = "*",
    });
}
