//! Procedures and the builder that defines them.
//!
//!     const t = zrpc.init(Context);
//!     const protected = t.procedure.use(requireUser);
//!     const getUser = protected.input(z.object(.{ .id = z.int(u32, .{}) })).query(resolveGetUser);
//!
//! Resolvers take `(call: *Call, context: C, input: I)`, omitting `input` when
//! the procedure has no input schema. Subscription resolvers take a final
//! `emitter: *Emitter(T)`. `C` is the context type left by the middleware chain.
//!
//! Middleware has the shape `fn (call: *Call, context: In, next: anytype) !void`
//! and continues with `next.run(new_context)`. The context it passes on may be
//! of any type; later middleware and the resolver receive that type.

const std = @import("std");

const Call = @import("Call.zig");
const schema = @import("schema.zig");
const json = @import("json.zig");
const errors = @import("errors.zig");
const subscription = @import("subscription.zig");

pub fn Builder(
    comptime Context: type,
    comptime middleware: anytype,
    comptime InputSchema: ?type,
    comptime OutputSchema: ?type,
) type {
    return struct {
        /// Adds middleware that runs after the middleware already added.
        pub fn use(comptime function: anytype) type {
            return Builder(Context, middleware ++ .{function}, InputSchema, OutputSchema);
        }

        pub fn input(comptime Schema: type) type {
            assertSchema(Schema);
            if (InputSchema != null) @compileError("procedure already has an input schema");
            return Builder(Context, middleware, Schema, OutputSchema);
        }

        /// Validates what the resolver returns (or emits) before it is sent.
        pub fn output(comptime Schema: type) type {
            assertSchema(Schema);
            return Builder(Context, middleware, InputSchema, Schema);
        }

        pub fn query(comptime resolver: anytype) type {
            return Procedure(Context, .query, middleware, InputSchema, OutputSchema, resolver);
        }

        pub fn mutation(comptime resolver: anytype) type {
            return Procedure(Context, .mutation, middleware, InputSchema, OutputSchema, resolver);
        }

        pub fn subscription(comptime resolver: anytype) type {
            return Procedure(Context, .subscription, middleware, InputSchema, OutputSchema, resolver);
        }
    };
}

pub fn isProcedure(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "zrpc_procedure");
}

fn Procedure(
    comptime RootContext: type,
    comptime procedure_kind: Call.Kind,
    comptime middleware: anytype,
    comptime InputSchema: ?type,
    comptime OutputSchema: ?type,
    comptime resolver: anytype,
) type {
    const resolver_info = switch (@typeInfo(@TypeOf(resolver))) {
        .@"fn" => |info| info,
        else => @compileError("a resolver must be a function"),
    };
    const has_input = InputSchema != null;
    const expected_parameters: usize = 2 + @as(usize, @intFromBool(has_input)) + @intFromBool(procedure_kind == .subscription);
    if (resolver_info.param_types.len != expected_parameters) @compileError(std.fmt.comptimePrint(
        "{s} resolver must take {d} parameters: (call: *Call, context{s}{s})",
        .{
            @tagName(procedure_kind),
            expected_parameters,
            if (has_input) ", input" else "",
            if (procedure_kind == .subscription) ", emitter" else "",
        },
    ));
    const ResolverContext = resolver_info.param_types[1].?;
    const ReturnType = resolver_info.return_type.?;
    const ResolverOutput = switch (@typeInfo(ReturnType)) {
        .error_union => |info| info.payload,
        else => ReturnType,
    };

    return struct {
        pub const zrpc_procedure = {};
        pub const Context = RootContext;
        pub const kind = procedure_kind;
        pub const Input = if (InputSchema) |Schema| Schema.Output else void;
        /// What the client receives: the resolver's result, or each emitted value of a subscription.
        pub const Output = if (procedure_kind == .subscription) EmitterType.Value else ResolverOutput;
        pub const output_schema = OutputSchema;

        const EmitterType = if (procedure_kind == .subscription)
            @typeInfo(resolver_info.param_types[expected_parameters - 1].?).pointer.child
        else
            void;

        comptime {
            if (has_input and resolver_info.param_types[2].? != Input) @compileError(
                "resolver input must be " ++ @typeName(Input) ++ ", found " ++ @typeName(resolver_info.param_types[2].?),
            );
            if (OutputSchema) |Schema| if (Schema.Output != Output) @compileError(
                "resolver output must be " ++ @typeName(Schema.Output) ++ " to match the output schema, found " ++ @typeName(Output),
            );
            if (procedure_kind == .subscription and ResolverOutput != void) @compileError("a subscription resolver returns void");
        }

        /// Runs the middleware chain and the resolver, leaving the result on `call`.
        pub fn handle(call: *Call, context: RootContext) anyerror!void {
            return Next(0).run(.{ .call = call }, context);
        }

        fn Next(comptime index: usize) type {
            return struct {
                call: *Call,

                pub fn run(self: @This(), context: anytype) anyerror!void {
                    if (index == middleware.len) return finish(self.call, context);
                    return middleware[index](self.call, context, Next(index + 1){ .call = self.call });
                }
            };
        }

        fn finish(call: *Call, context: anytype) anyerror!void {
            if (@TypeOf(context) != ResolverContext) @compileError(
                "the resolver takes context " ++ @typeName(ResolverContext) ++ " but the middleware chain produces " ++ @typeName(@TypeOf(context)),
            );
            var arguments: std.meta.ArgsTuple(@TypeOf(resolver)) = undefined;
            arguments[0] = call;
            arguments[1] = context;
            if (has_input) arguments[2] = try parseInput(call);

            if (procedure_kind == .subscription) {
                const sink = call.events orelse return error.MethodNotSupported;
                var emitter: EmitterType = .{ .call = call, .sink = sink, .check = checkOutput };
                arguments[expected_parameters - 1] = &emitter;
                return @call(.auto, resolver, arguments);
            }

            const result = try @call(.auto, resolver, arguments);
            try checkOutput(call, result);
            call.output = if (Output == void) null else try json.encodeAlloc(call.allocator, result);
        }

        fn parseInput(call: *Call) !Input {
            return InputSchema.?.parse(call.allocator, call.raw_input) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    call.failure = .{ .code = .BAD_REQUEST, .message = @errorName(err) };
                    return error.BadRequest;
                },
            };
        }

        fn checkOutput(call: *Call, value: Output) anyerror!void {
            const Schema = OutputSchema orelse return;
            const encoded = try json.toValue(call.allocator, value);
            _ = Schema.parse(call.allocator, encoded) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    call.failure = .{ .code = .INTERNAL_SERVER_ERROR, .message = @errorName(err) };
                    return error.InternalServerError;
                },
            };
        }
    };
}

/// Turns the JSON `data` of a response back into `Procedure.Output`, using the
/// output schema when there is one.
pub fn decodeOutput(comptime P: type, allocator: std.mem.Allocator, data: ?std.json.Value) !P.Output {
    if (P.Output == void) return;
    if (P.output_schema) |Schema| return Schema.parse(allocator, data) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidResponse,
    };
    return std.json.parseFromValueLeaky(P.Output, allocator, data orelse .null, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidResponse,
    };
}

fn assertSchema(comptime T: type) void {
    if (!schema.isSchema(T)) @compileError(@typeName(T) ++ " is not a schema");
}
