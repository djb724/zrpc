//! zrpc: end-to-end typed RPC for Zig, wire-compatible with tRPC v11.
//!
//!     const t = zrpc.init(State);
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
pub const Call = @import("Call.zig");
pub const Request = @import("Request.zig");
pub const Emitter = @import("subscription.zig").Emitter;
pub const resolve = @import("resolve.zig");
pub const adapters = @import("adapters.zig");
pub const Client = @import("client.zig").Client;
pub const Caller = @import("caller.zig").Caller;
pub const BaseContext = procedure_module.BaseContext;
pub const Mount = procedure_module.Mount;
pub const extend = procedure_module.extend;

/// The entry point for defining procedures and routers that share `State`,
/// like tRPC's `initTRPC.create()`. Each call's context starts as `BaseContext`.
pub fn init(comptime State: type) type {
    return struct {
        /// The base procedure builder, with no middleware.
        pub const procedure = procedure_module.Builder(State, BaseContext, &.{}, null, null);

        /// The type of middleware's `comptime next` parameter, for a middleware
        /// that passes on `Context`.
        pub fn Next(comptime Context: type) type {
            return procedure_module.NextFn(State, Context);
        }

        pub fn router(comptime routes: anytype) type {
            return router_module.Router(State, routes);
        }

        /// Combines routers into one with every procedure at its original path.
        pub fn mergeRouters(comptime routers: anytype) type {
            return router_module.merge(routers);
        }
    };
}

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("json.zig");
    _ = @import("subscription.zig");
    _ = @import("tests.zig");
}
