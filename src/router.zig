//! Routers: procedures and nested routers, flattened at compile time into
//! dotted paths (`users.list`) with a lookup table of handlers.

const std = @import("std");

const Allocator = std.mem.Allocator;

const procedure = @import("procedure.zig");
const EventSink = @import("subscription.zig").EventSink;

pub const Entry = struct {
    path: []const u8,
    Procedure: type,
};

pub fn isRouter(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "zrpc_router");
}

/// A router from `routes`, an anonymous struct whose fields are procedures or routers.
pub fn Router(comptime State: type, comptime Context: type, comptime routes: anytype) type {
    return FromEntries(State, Context, flatten(State, Context, routes, ""));
}

/// One router holding every procedure of `routers`, at the same paths.
pub fn merge(comptime routers: anytype) type {
    var entries: []const Entry = &.{};
    const State = routers[0].State;
    const Context = routers[0].Context;
    for (routers) |Child| {
        if (!isRouter(Child)) @compileError(@typeName(Child) ++ " is not a router");
        if (Child.State != State) @compileError("merged routers must share a state type");
        if (Child.Context != Context) @compileError("merged routers must share a context type");
        entries = entries ++ Child.entries;
    }
    return FromEntries(State, Context, entries);
}

fn flatten(comptime State: type, comptime Context: type, comptime routes: anytype, comptime prefix: []const u8) []const Entry {
    var entries: []const Entry = &.{};
    for (@typeInfo(@TypeOf(routes)).@"struct".field_names) |name| {
        const Child = @field(routes, name);
        const path = prefix ++ name;
        if (isRouter(Child)) {
            if (Child.State != State) @compileError("router at \"" ++ path ++ "\" has a different state type");
            if (Child.Context != Context) @compileError("router at \"" ++ path ++ "\" has a different context type");
            for (Child.entries) |entry| {
                entries = entries ++ [_]Entry{.{ .path = path ++ "." ++ entry.path, .Procedure = entry.Procedure }};
            }
        } else if (procedure.isProcedure(Child)) {
            if (Child.State != State) @compileError("procedure at \"" ++ path ++ "\" has a different state type");
            if (Child.Context != Context) @compileError("procedure at \"" ++ path ++ "\" has a different context type");
            entries = entries ++ [_]Entry{.{ .path = path, .Procedure = Child }};
        } else {
            @compileError("\"" ++ path ++ "\" is neither a procedure nor a router");
        }
    }
    return entries;
}

fn FromEntries(comptime RouterState: type, comptime RouterContext: type, comptime router_entries: []const Entry) type {
    @setEvalBranchQuota(10_000 + router_entries.len * 1_000);
    for (router_entries, 0..) |entry, index| {
        for (router_entries[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.path, entry.path)) @compileError("duplicate procedure path \"" ++ entry.path ++ "\"");
        }
    }

    return struct {
        pub const zrpc_router = {};
        pub const State = RouterState;
        /// The base context the adapter builds for each call.
        pub const Context = RouterContext;
        pub const entries = router_entries;

        /// Every procedure path, for typed clients: `.@"users.list"`.
        pub const Path = path: {
            var names: [router_entries.len][]const u8 = undefined;
            for (router_entries, &names) |entry, *name| name.* = entry.path;
            const Tag = std.math.IntFittingRange(0, @max(router_entries.len, 1) - 1);
            break :path @Enum(Tag, .exhaustive, &names, &std.simd.iota(Tag, router_entries.len));
        };

        pub fn ProcedureAt(comptime path: Path) type {
            return router_entries[@backingInt(path)].Procedure;
        }

        pub const Handler = struct {
            kind: procedure.Kind,
            handle: HandleFn(RouterState, RouterContext),
        };

        const handlers = handlers: {
            var pairs: [router_entries.len]struct { []const u8, Handler } = undefined;
            for (router_entries, &pairs) |entry, *pair| {
                pair.* = .{ entry.path, .{ .kind = entry.Procedure.kind, .handle = erased(RouterState, RouterContext, entry.Procedure) } };
            }
            break :handlers std.StaticStringMap(Handler).initComptime(pairs);
        };

        pub fn lookup(path: []const u8) ?Handler {
            return handlers.get(path);
        }
    };
}

/// `P.handle` with its exact error set widened, so every procedure fits one table.
fn erased(comptime State: type, comptime Context: type, comptime P: type) HandleFn(State, Context) {
    return struct {
        fn handle(allocator: Allocator, state: State, context: Context, raw_input: ?std.json.Value, events: ?*EventSink) anyerror!?[]const u8 {
            return P.handle(allocator, state, context, raw_input, events);
        }
    }.handle;
}

/// A procedure's `handle`, with its exact error set widened.
fn HandleFn(comptime State: type, comptime Context: type) type {
    return *const fn (allocator: Allocator, state: State, context: Context, raw_input: ?std.json.Value, events: ?*EventSink) anyerror!?[]const u8;
}
