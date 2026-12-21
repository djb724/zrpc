//! Calls procedures in-process, skipping the transport: tRPC's `createCaller`.
//! Inputs and outputs still pass through validation and JSON.

const std = @import("std");
const Allocator = std.mem.Allocator;

const errors = @import("errors.zig");
const json = @import("json.zig");
const procedure = @import("procedure.zig");

pub fn Caller(comptime AppRouter: type) type {
    return struct {
        /// Holds everything calls allocate; an arena is the natural fit.
        allocator: Allocator,
        state: AppRouter.State,
        /// The base context every call receives, as an adapter would build it.
        context: AppRouter.Context,

        const Self = @This();

        /// Errors not named like a `zrpc.Code` come back as `error.InternalServerError`,
        /// as a client would see them.
        pub fn call(
            self: *Self,
            comptime path: AppRouter.Path,
            input: AppRouter.ProcedureAt(path).Input,
        ) !AppRouter.ProcedureAt(path).Output {
            const P = AppRouter.ProcedureAt(path);
            if (P.kind == .subscription) @compileError("subscriptions cannot be called in-process");
            const raw_input = if (P.Input == void) null else try json.toValue(self.allocator, input);
            const output = P.handle(self.allocator, self.state, self.context, raw_input, null) catch |err| {
                return errors.Failure.fromError(err).code.toError();
            };
            const data = if (output) |text|
                try std.json.parseFromSliceLeaky(std.json.Value, self.allocator, text, .{})
            else
                null;
            return procedure.decodeOutput(P, self.allocator, data);
        }
    };
}
