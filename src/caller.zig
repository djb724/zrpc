//! Calls procedures in-process, skipping HTTP: tRPC's `createCaller`.
//! Inputs and outputs still pass through validation and JSON.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Call = @import("Call.zig");
const Request = @import("Request.zig");
const errors = @import("errors.zig");
const json = @import("json.zig");
const procedure = @import("procedure.zig");

pub fn Caller(comptime AppRouter: type) type {
    return struct {
        /// Holds everything calls allocate; an arena is the natural fit.
        allocator: Allocator,
        io: std.Io,
        context: AppRouter.Context,
        /// Why the last call failed.
        failure: ?errors.Failure = null,

        const Self = @This();

        pub fn call(
            self: *Self,
            comptime path: AppRouter.Path,
            input: AppRouter.ProcedureAt(path).Input,
        ) !AppRouter.ProcedureAt(path).Output {
            const P = AppRouter.ProcedureAt(path);
            if (P.kind == .subscription) @compileError("subscriptions cannot be called in-process");
            self.failure = null;
            const request: Request = .{
                .allocator = self.allocator,
                .io = self.io,
                .method = if (P.kind == .mutation) .POST else .GET,
                .path = @tagName(path),
            };
            var invocation: Call = .{
                .allocator = self.allocator,
                .io = self.io,
                .request = &request,
                .path = @tagName(path),
                .kind = P.kind,
                .raw_input = if (P.Input == void) null else try json.toValue(self.allocator, input),
            };
            P.handle(&invocation, self.context) catch |err| {
                const failure = invocation.failureFor(err);
                self.failure = failure;
                return failure.code.toError();
            };
            const data = if (invocation.output) |output|
                try std.json.parseFromSliceLeaky(std.json.Value, self.allocator, output, .{})
            else
                null;
            return procedure.decodeOutput(P, self.allocator, data);
        }
    };
}
