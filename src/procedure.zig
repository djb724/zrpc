//! Procedures and the builder that defines them.
//!
//!     const t = zrpc.init(State);
//!     const SignedIn = zrpc.Mount(zrpc.BaseContext, "user", User);
//!     const signed_in = t.procedure.use(SignedIn, requireUser);
//!     const getUser = signed_in.input(z.object(.{ .id = z.int(u32, .{}) })).query(resolveGetUser);
//!
//! `State` is shared by every call, like a connection pool. Each call's context
//! starts as `BaseContext`, which holds the `*Call`, and each middleware turns
//! it into the next context type.
//!
//! Resolvers take `(state: State, context: C, input: I)`, omitting `input` when
//! the procedure has no input schema. Subscription resolvers take a final
//! `emitter: *Emitter(T)`. `C` is the context type left by the middleware chain.
//!
//! Middleware is added with `use(Out, middleware)` and has the shape
//!
//!     fn (state: State, context: In, comptime next: t.Next(Out)) SomeError!void
//!
//! It continues by calling `next(state, out_context)`. Code after `next` runs
//! once the rest of the chain has finished, so `defer` releases what the
//! middleware acquired. Errors from later in the chain do not come back
//! through `next`: they are recorded on the call, and `context.call.failed()`
//! reports them. That keeps each middleware's error set to the errors it
//! raises itself, so each procedure's `Error` is known at compile time.

const std = @import("std");

const Call = @import("Call.zig");
const schema = @import("schema.zig");
const json = @import("json.zig");

/// The context every middleware chain starts from.
pub const BaseContext = struct {
    call: *Call,
};

/// `Base` with one more field, `field_name: FieldType`. Middleware uses it to
/// name the context it passes on:
///
///     const SignedIn = zrpc.Mount(zrpc.BaseContext, "user", User);
pub fn Mount(comptime Base: type, comptime field_name: [:0]const u8, comptime FieldType: type) type {
    const info = switch (@typeInfo(Base)) {
        .@"struct" => |info| info,
        else => @compileError("can only mount onto a struct, found " ++ @typeName(Base)),
    };
    if (@hasField(Base, field_name)) @compileError(@typeName(Base) ++ " already has a field named \"" ++ field_name ++ "\"");
    return @Struct(
        .auto,
        null,
        info.field_names ++ &[_][:0]const u8{field_name},
        info.field_types ++ &[_]type{FieldType},
        info.field_attrs ++ &[_]std.lang.Type.Struct.FieldAttributes{.{}},
    );
}

/// The value of `Mount(Base, field_name, @TypeOf(value))`: `context` with `value` added.
pub fn extend(
    comptime Base: type,
    context: Base,
    comptime field_name: [:0]const u8,
    value: anytype,
) Mount(Base, field_name, @TypeOf(value)) {
    var extended: Mount(Base, field_name, @TypeOf(value)) = undefined;
    inline for (@typeInfo(Base).@"struct".field_names) |name| {
        @field(extended, name) = @field(context, name);
    }
    @field(extended, field_name) = value;
    return extended;
}

/// The rest of the chain after a middleware. Middleware takes it as a
/// `comptime` parameter, so the whole chain is fixed at compile time and
/// every step is a direct call.
pub fn NextFn(comptime State: type, comptime Context: type) type {
    return fn (State, Context) void;
}

pub fn Builder(
    comptime State: type,
    comptime Context: type,
    comptime middlewares: []const type,
    comptime InputSchema: ?type,
    comptime OutputSchema: ?type,
) type {
    return struct {
        /// The context resolvers of this builder receive.
        pub const ContextType = Context;

        /// Adds middleware that runs after the middleware already added and
        /// passes on a `NextContext`. Middleware has no nameable type: it is
        /// generic over `next` and each has its own error set, so its shape is
        /// checked where the chain calls it.
        pub fn use(comptime NextContext: type, comptime middleware: anytype) type {
            if (@typeInfo(@TypeOf(middleware)) != .@"fn") @compileError("middleware must be a function");
            if (@typeInfo(NextContext) != .@"struct" or !@hasField(NextContext, "call") or @FieldType(NextContext, "call") != *Call) {
                @compileError(@typeName(NextContext) ++ " must keep the `call` field of BaseContext; build it with zrpc.Mount");
            }
            const Middleware = struct {
                pub const Output = NextContext;
                pub const run = middleware;
            };
            return Builder(State, NextContext, middlewares ++ &[_]type{Middleware}, InputSchema, OutputSchema);
        }

        pub fn input(comptime Schema: type) type {
            assertSchema(Schema);
            if (InputSchema != null) @compileError("procedure already has an input schema");
            return Builder(State, Context, middlewares, Schema, OutputSchema);
        }

        /// Validates what the resolver returns (or emits) before it is sent.
        pub fn output(comptime Schema: type) type {
            assertSchema(Schema);
            return Builder(State, Context, middlewares, InputSchema, Schema);
        }

        pub fn query(comptime resolver: anytype) type {
            return Procedure(State, Context, .query, middlewares, InputSchema, OutputSchema, resolver);
        }

        pub fn mutation(comptime resolver: anytype) type {
            return Procedure(State, Context, .mutation, middlewares, InputSchema, OutputSchema, resolver);
        }

        pub fn subscription(comptime resolver: anytype) type {
            return Procedure(State, Context, .subscription, middlewares, InputSchema, OutputSchema, resolver);
        }
    };
}

pub fn isProcedure(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "zrpc_procedure");
}

fn Procedure(
    comptime ProcedureState: type,
    comptime ResolverContext: type,
    comptime procedure_kind: Call.Kind,
    comptime middlewares: []const type,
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
        "{s} resolver must take {d} parameters: (state, context{s}{s})",
        .{
            @tagName(procedure_kind),
            expected_parameters,
            if (has_input) ", input" else "",
            if (procedure_kind == .subscription) ", emitter" else "",
        },
    ));
    if (resolver_info.param_types[1].? != ResolverContext) @compileError(
        "the resolver takes context " ++ @typeName(resolver_info.param_types[1].?) ++
            " but the middleware chain produces " ++ @typeName(ResolverContext),
    );
    const ReturnType = resolver_info.return_type.?;
    const ResolverOutput = switch (@typeInfo(ReturnType)) {
        .error_union => |info| info.payload,
        else => ReturnType,
    };

    return struct {
        pub const zrpc_procedure = {};
        pub const State = ProcedureState;
        pub const kind = procedure_kind;
        pub const Input = if (InputSchema) |Schema| Schema.Output else void;
        /// What the client receives: the resolver's result, or each emitted value of a subscription.
        pub const Output = if (procedure_kind == .subscription) EmitterType.Value else ResolverOutput;
        pub const output_schema = OutputSchema;

        /// Every error `handle` can return: input parsing, each middleware's
        /// own errors, the resolver's and output encoding's.
        pub const Error = Error: {
            var Union: type = error{InternalServerError} ||
                ErrorOf(@TypeOf(storeInput(undefined))) ||
                ErrorOf(@TypeOf(resolve(undefined, undefined)));
            for (middlewares, 0..) |Middleware, index| {
                Union = Union || ErrorOf(@TypeOf(Middleware.run(undefined, undefined, Link(index + 1).run)));
            }
            break :Error Union;
        };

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

        /// Parses the input, then runs the middleware chain and the resolver,
        /// leaving the result on `call`.
        pub fn handle(call: *Call, state: State) Error!void {
            try storeInput(call);
            Link(0).run(state, .{ .call = call });
            // Only links record errors, and each comes from a set in `Error`.
            if (call.raised) |err| return @errorCast(err);
            if (!call.resolved) {
                call.failure = .{ .code = .INTERNAL_SERVER_ERROR, .message = "middleware returned without calling next" };
                return error.InternalServerError;
            }
        }

        /// Parses the input onto the arena, where the resolver's link reads it back.
        fn storeInput(call: *Call) !void {
            if (has_input) {
                const input = try call.allocator.create(Input);
                input.* = try parseInput(call);
                call.input = input;
            }
        }

        fn ContextAt(comptime index: usize) type {
            return if (index == 0) BaseContext else middlewares[index - 1].Output;
        }

        /// Link `index` runs middleware `index` with `Link(index + 1).run` as its
        /// `next`; the last link runs the resolver.
        fn Link(comptime index: usize) type {
            return struct {
                fn run(state: State, context: ContextAt(index)) void {
                    if (index == middlewares.len) {
                        resolve(state, context) catch |err| context.call.raise(err);
                    } else {
                        middlewares[index].run(state, context, Link(index + 1).run) catch |err| context.call.raise(err);
                    }
                }
            };
        }

        fn resolve(state: State, context: ResolverContext) !void {
            const call = context.call;
            var arguments: std.meta.ArgsTuple(@TypeOf(resolver)) = undefined;
            arguments[0] = state;
            arguments[1] = context;
            if (has_input) arguments[2] = @as(*const Input, @ptrCast(@alignCast(call.input.?))).*;

            if (procedure_kind == .subscription) {
                const sink = call.events orelse return error.MethodNotSupported;
                var emitter: EmitterType = .{ .call = call, .sink = sink, .check = checkEmitted };
                arguments[expected_parameters - 1] = &emitter;
                try unwrap(@call(.auto, resolver, arguments));
            } else {
                const result = try unwrap(@call(.auto, resolver, arguments));
                try checkOutput(call, result);
                call.output = if (Output == void) null else try json.encodeAlloc(call.allocator, result);
            }
            call.resolved = true;
        }

        fn parseInput(call: *Call) error{ OutOfMemory, BadRequest }!Input {
            return InputSchema.?.parse(call.allocator, call.raw_input) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    call.failure = .{ .code = .BAD_REQUEST, .message = @errorName(err) };
                    return error.BadRequest;
                },
            };
        }

        fn checkOutput(call: *Call, value: Output) error{ OutOfMemory, InternalServerError }!void {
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

        /// `checkOutput` with the signature `Emitter` stores.
        fn checkEmitted(call: *Call, value: Output) anyerror!void {
            return checkOutput(call, value);
        }
    };
}

/// The error set of `T`, or the empty set when `T` is not an error union.
fn ErrorOf(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .error_union => |info| info.error_set,
        else => error{},
    };
}

/// `result` as an error union, so callers can `try` resolvers that cannot fail.
fn unwrap(result: anytype) ErrorOf(@TypeOf(result))!Payload(@TypeOf(result)) {
    return result;
}

fn Payload(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .error_union => |info| info.payload,
        else => T,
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
