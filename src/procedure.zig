//! Procedures and the builder that defines them.
//!
//!     const t = zrpc.init(State, zrpc.adapters.http.Context);
//!     const SignedIn = zrpc.Mount(zrpc.adapters.http.Context, "user", User);
//!     const signed_in = t.procedure.use(SignedIn, requireUser);
//!     const getUser = signed_in.input(z.object(.{ .id = z.int(u32, .{}) })).query(resolveGetUser);
//!
//! `State` is shared by every call, like a connection pool. Each call's context
//! starts as the base context the adapter builds from the request, and each
//! middleware turns it into the next context type.
//!
//! Resolvers take `(state: State, context: C, input: I)`, omitting `input` when
//! the procedure has no input schema, and return the result to send. `C` is the
//! context type left by the middleware chain. Subscription resolvers take a
//! final `emitter: *zrpc.Emitter(T)`, return void, and run until the
//! subscription ends.
//!
//! Middleware is added with `use(Out, middleware)` and has the shape
//!
//!     fn (state: State, context: In, next: anytype) !@TypeOf(next).Output
//!
//! It continues with `return next.run(state, out_context)`, and sees the
//! result or error of the rest of the chain as `next.run`'s return value.
//! `defer` releases what the middleware acquired once the rest of the chain
//! has finished, which for a subscription is when its stream ends.

const std = @import("std");
const Allocator = std.mem.Allocator;

const schema = @import("schema.zig");
const json = @import("json.zig");
const subscription = @import("subscription.zig");

pub const Kind = enum { query, mutation, subscription };

/// `Base` with one more field, `field_name: FieldType`. Middleware uses it to
/// name the context it passes on:
///
///     const SignedIn = zrpc.Mount(zrpc.adapters.http.Context, "user", User);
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

pub fn Builder(
    comptime State: type,
    comptime BaseContext: type,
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
            const info = switch (@typeInfo(@TypeOf(middleware))) {
                .@"fn" => |info| info,
                else => @compileError("middleware must be a function"),
            };
            if (info.param_types.len != 3) @compileError("middleware must take (state, context, next)");
            const Middleware = struct {
                pub const Output = NextContext;
                pub const run = middleware;
            };
            return Builder(State, BaseContext, NextContext, middlewares ++ &[_]type{Middleware}, InputSchema, OutputSchema);
        }

        pub fn input(comptime Schema: type) type {
            assertSchema(Schema);
            if (InputSchema != null) @compileError("procedure already has an input schema");
            return Builder(State, BaseContext, Context, middlewares, Schema, OutputSchema);
        }

        /// Validates what the resolver returns (or each value a subscription
        /// yields) before it is sent.
        pub fn output(comptime Schema: type) type {
            assertSchema(Schema);
            return Builder(State, BaseContext, Context, middlewares, InputSchema, Schema);
        }

        pub fn query(comptime resolver: anytype) type {
            return Procedure(State, BaseContext, Context, .query, middlewares, InputSchema, OutputSchema, resolver);
        }

        pub fn mutation(comptime resolver: anytype) type {
            return Procedure(State, BaseContext, Context, .mutation, middlewares, InputSchema, OutputSchema, resolver);
        }

        pub fn subscription(comptime resolver: anytype) type {
            return Procedure(State, BaseContext, Context, .subscription, middlewares, InputSchema, OutputSchema, resolver);
        }
    };
}

pub fn isProcedure(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "zrpc_procedure");
}

fn Procedure(
    comptime ProcedureState: type,
    comptime ProcedureContext: type,
    comptime ResolverContext: type,
    comptime procedure_kind: Kind,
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
    const is_subscription = procedure_kind == .subscription;
    const expected_parameters: usize = 2 + @as(usize, @intFromBool(has_input)) + @intFromBool(is_subscription);
    if (resolver_info.param_types.len != expected_parameters) @compileError(std.fmt.comptimePrint(
        "{s} resolver must take {d} parameters: (state, context{s}{s})",
        .{
            @tagName(procedure_kind),
            expected_parameters,
            if (has_input) ", input" else "",
            if (is_subscription) ", emitter" else "",
        },
    ));
    if (resolver_info.param_types[1].? != ResolverContext) @compileError(
        "the resolver takes context " ++ @typeName(resolver_info.param_types[1].?) ++
            " but the middleware chain produces " ++ @typeName(ResolverContext),
    );
    const ResolverOutput = Payload(resolver_info.return_type.?);
    const EmitterType = if (is_subscription)
        @typeInfo(resolver_info.param_types[expected_parameters - 1].?).pointer.child
    else
        void;

    return struct {
        pub const zrpc_procedure = {};
        pub const State = ProcedureState;
        /// The base context the adapter passes in.
        pub const Context = ProcedureContext;
        pub const kind = procedure_kind;
        pub const Input = if (InputSchema) |Schema| Schema.Output else void;
        /// What the client receives: the resolver's result, or each emitted value of a subscription.
        pub const Output = if (is_subscription) EmitterType.Value else ResolverOutput;
        pub const output_schema = OutputSchema;

        /// Every error `handle` can return: input parsing, the middleware
        /// chain's, the resolver's and output encoding's.
        pub const Error = error{ OutOfMemory, BadRequest, InternalServerError, MethodNotSupported } ||
            ErrorOf(@TypeOf(Next(0).run(undefined, undefined, undefined)));

        comptime {
            if (has_input and resolver_info.param_types[2].? != Input) @compileError(
                "resolver input must be " ++ @typeName(Input) ++ ", found " ++ @typeName(resolver_info.param_types[2].?),
            );
            if (OutputSchema) |Schema| if (Schema.Output != Output) @compileError(
                "resolver output must be " ++ @typeName(Schema.Output) ++ " to match the output schema, found " ++ @typeName(Output),
            );
            if (is_subscription and ResolverOutput != void) @compileError("a subscription resolver returns void");
        }

        /// Parses the input, then runs the middleware chain and the resolver.
        /// Returns the encoded output of a query or mutation, `null` for void.
        /// A subscription writes its events to `events` and returns `null`
        /// once its resolver does. Everything allocated lives in `allocator`.
        pub fn handle(
            allocator: Allocator,
            state: State,
            context: Context,
            raw_input: ?std.json.Value,
            events: ?*subscription.EventSink,
        ) Error!?[]const u8 {
            const input: Input = if (InputSchema) |Schema|
                Schema.parse(allocator, raw_input) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.BadRequest,
                }
            else {};
            if (is_subscription) {
                var emitter: EmitterType = .{
                    .allocator = allocator,
                    .sink = events orelse return error.MethodNotSupported,
                    .check = checkEmitted,
                };
                try (Next(0){ .input = input, .emitter = &emitter }).run(state, context);
                return null;
            }
            const result = try (Next(0){ .input = input, .emitter = {} }).run(state, context);
            try checkOutput(allocator, result);
            return if (Output == void) null else try json.encodeAlloc(allocator, result);
        }

        fn ContextAt(comptime index: usize) type {
            return if (index == 0) Context else middlewares[index - 1].Output;
        }

        /// What middleware `index - 1` receives as `next`: running it runs
        /// middleware `index`, or the resolver after the last middleware.
        fn Next(comptime index: usize) type {
            return struct {
                input: Input,
                emitter: if (is_subscription) *EmitterType else void,

                /// What the rest of the chain returns.
                pub const Output = ResolverOutput;

                pub fn run(next: @This(), state: State, context: ContextAt(index)) !ResolverOutput {
                    return if (index == middlewares.len)
                        callResolver(state, context, next)
                    else
                        middlewares[index].run(state, context, Next(index + 1){ .input = next.input, .emitter = next.emitter });
                }
            };
        }

        fn callResolver(state: State, context: ResolverContext, next: Next(middlewares.len)) !ResolverOutput {
            if (is_subscription) {
                return if (has_input) resolver(state, context, next.input, next.emitter) else resolver(state, context, next.emitter);
            }
            return if (has_input) resolver(state, context, next.input) else resolver(state, context);
        }

        fn checkOutput(allocator: Allocator, value: Output) error{ OutOfMemory, InternalServerError }!void {
            const Schema = OutputSchema orelse return;
            const encoded = try json.toValue(allocator, value);
            _ = Schema.parse(allocator, encoded) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InternalServerError,
            };
        }

        /// `checkOutput` with the signature `Emitter` stores.
        fn checkEmitted(allocator: Allocator, value: Output) anyerror!void {
            return checkOutput(allocator, value);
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
