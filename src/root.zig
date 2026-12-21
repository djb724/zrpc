//! zrpc: end-to-end typed RPC for Zig, wire-compatible with tRPC v11.
//!
//!     const t = zrpc.init(State, zrpc.adapters.http.Context);
//!     const AppRouter = t.router(.{
//!         .greet = t.procedure.input(z.object(.{ .name = z.string(.{}) })).query(greet),
//!     });

const procedure_module = @import("procedure.zig");
const router_module = @import("router.zig");

pub const z = @import("schema.zig");
pub const errors = @import("errors.zig");
pub const Code = errors.Code;
pub const Error = errors.Error;
pub const Failure = errors.Failure;
pub const Emitter = @import("subscription.zig").Emitter;
pub const adapters = @import("adapters.zig");
pub const Client = @import("client.zig").Client;
pub const Caller = @import("caller.zig").Caller;
pub const Mount = procedure_module.Mount;
pub const extend = procedure_module.extend;

/// The entry point for defining procedures and routers that share `State`,
/// like tRPC's `initTRPC.create()`. Each call's context starts as `Context`,
/// the base context of the adapter that serves the router, such as
/// `zrpc.adapters.http.Context`.
pub fn init(comptime State: type, comptime Context: type) type {
    return struct {
        /// The base procedure builder, with no middleware.
        pub const procedure = procedure_module.Builder(State, Context, Context, &.{}, null, null);

        pub fn router(comptime routes: anytype) type {
            return router_module.Router(State, Context, routes);
        }

        /// Combines routers into one with every procedure at its original path.
        pub fn mergeRouters(comptime routers: anytype) type {
            return router_module.merge(routers);
        }
    };
}

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("adapters/http/Context.zig");
    _ = @import("json.zig");
    _ = @import("subscription.zig");
    _ = @import("tests.zig");
}
