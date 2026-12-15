//! Validation schemas, in the spirit of zod.
//!
//! A schema is a type built at compile time. Each one exposes:
//!   - `Output`: the Zig type a successful parse produces
//!   - `parse(parser, value)`: checks a `std.json.Value` (`null` meaning the
//!     value is absent) and returns an `Output`, or records issues on the parser
//!
//! Parsed strings alias the memory of the parsed JSON value; use an arena for both.
//!
//!     const User = z.object(.{
//!         .name = z.string(.{ .min_length = 1 }),
//!         .age = z.optional(z.int(u8, .{})),
//!     });
//!     // User.Output == struct { name: []const u8, age: ?u8 }

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;

pub const Parser = @import("schema/Parser.zig");
pub const Issue = Parser.Issue;
pub const IssueCode = Parser.IssueCode;
pub const PathSegment = Parser.PathSegment;

const Error = Parser.Error;
const typeName = Parser.typeName;

/// Whether `T` is a schema built by this module.
pub fn isSchema(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "zrpc_schema");
}

pub fn Result(comptime T: type) type {
    return union(enum) {
        ok: T,
        invalid: []const Issue,
    };
}

/// Parses `value` with `Schema`, collecting every issue rather than stopping at the first.
pub fn parse(comptime Schema: type, allocator: Allocator, value: ?json.Value) Allocator.Error!Result(Schema.Output) {
    var parser: Parser = .init(allocator);
    const output = Schema.parse(&parser, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return .{ .invalid = parser.issues.items },
    };
    return .{ .ok = output };
}

pub const StringOptions = struct {
    /// Minimum length in code points.
    min_length: ?usize = null,
    /// Maximum length in code points.
    max_length: ?usize = null,
};

pub fn string(comptime options: StringOptions) type {
    return struct {
        pub const zrpc_schema = {};
        pub const Output = []const u8;

        pub fn parse(parser: *Parser, value: ?json.Value) Error!Output {
            const present = value orelse return expected(parser, "string", value);
            if (present != .string) return expected(parser, "string", value);
            const text = present.string;
            const length = std.unicode.utf8CountCodepoints(text) catch text.len;
            if (options.min_length) |minimum| if (length < minimum) {
                return parser.fail(.too_small, "string must contain at least {d} character(s)", .{minimum});
            };
            if (options.max_length) |maximum| if (length > maximum) {
                return parser.fail(.too_big, "string must contain at most {d} character(s)", .{maximum});
            };
            return text;
        }
    };
}

pub fn IntOptions(comptime T: type) type {
    return struct {
        min: ?T = null,
        max: ?T = null,
    };
}

pub fn int(comptime T: type, comptime options: IntOptions(T)) type {
    return struct {
        pub const zrpc_schema = {};
        pub const Output = T;

        pub fn parse(parser: *Parser, value: ?json.Value) Error!Output {
            const present = value orelse return expected(parser, "integer", value);
            const number: T = switch (present) {
                .integer => |integer| std.math.cast(T, integer) orelse return outOfRange(parser),
                .float => |fractional| number: {
                    if (@trunc(fractional) != fractional) return expected(parser, "integer", value);
                    const lower: f64 = @floatFromInt(std.math.minInt(T));
                    const upper_exclusive = @as(f64, @floatFromInt(std.math.maxInt(T))) + 1;
                    if (fractional < lower or fractional >= upper_exclusive) return outOfRange(parser);
                    break :number @intFromFloat(fractional);
                },
                .number_string => |text| std.fmt.parseInt(T, text, 10) catch return outOfRange(parser),
                else => return expected(parser, "integer", value),
            };
            if (options.min) |minimum| if (number < minimum) {
                return parser.fail(.too_small, "number must be greater than or equal to {d}", .{minimum});
            };
            if (options.max) |maximum| if (number > maximum) {
                return parser.fail(.too_big, "number must be less than or equal to {d}", .{maximum});
            };
            return number;
        }

        fn outOfRange(parser: *Parser) Error {
            return parser.fail(.too_big, "number does not fit in {s}", .{@typeName(T)});
        }
    };
}

pub fn FloatOptions(comptime T: type) type {
    return struct {
        min: ?T = null,
        max: ?T = null,
    };
}

pub fn float(comptime T: type, comptime options: FloatOptions(T)) type {
    return struct {
        pub const zrpc_schema = {};
        pub const Output = T;

        pub fn parse(parser: *Parser, value: ?json.Value) Error!Output {
            const present = value orelse return expected(parser, "number", value);
            const number: T = switch (present) {
                .integer => |integer| @floatFromInt(integer),
                .float => |number| @floatCast(number),
                .number_string => |text| std.fmt.parseFloat(T, text) catch return expected(parser, "number", value),
                else => return expected(parser, "number", value),
            };
            if (options.min) |minimum| if (number < minimum) {
                return parser.fail(.too_small, "number must be greater than or equal to {d}", .{minimum});
            };
            if (options.max) |maximum| if (number > maximum) {
                return parser.fail(.too_big, "number must be less than or equal to {d}", .{maximum});
            };
            return number;
        }
    };
}

pub fn boolean() type {
    return struct {
        pub const zrpc_schema = {};
        pub const Output = bool;

        pub fn parse(parser: *Parser, value: ?json.Value) Error!Output {
            const present = value orelse return expected(parser, "boolean", value);
            if (present != .bool) return expected(parser, "boolean", value);
            return present.bool;
        }
    };
}

/// Accepts exactly one value. A string literal's output is a one-field enum,
/// so it serializes back to the same string.
pub fn literal(comptime expected_value: anytype) type {
    const is_string = switch (@typeInfo(@TypeOf(expected_value))) {
        .pointer => true,
        .int, .comptime_int, .bool => false,
        else => @compileError("literal supports strings, integers and booleans"),
    };
    return struct {
        pub const zrpc_schema = {};
        pub const Output = if (is_string)
            @Enum(u0, .exhaustive, &.{expected_value}, &.{0})
        else if (@TypeOf(expected_value) == comptime_int)
            i64
        else
            @TypeOf(expected_value);

        pub fn parse(parser: *Parser, value: ?json.Value) Error!Output {
            const present = value orelse return invalid(parser);
            if (is_string) {
                if (present != .string or !std.mem.eql(u8, present.string, expected_value)) return invalid(parser);
                return @enumFromInt(0);
            }
            if (Output == bool) {
                if (present != .bool or present.bool != expected_value) return invalid(parser);
                return expected_value;
            }
            if (present != .integer or present.integer != expected_value) return invalid(parser);
            return expected_value;
        }

        fn invalid(parser: *Parser) Error {
            if (is_string) return parser.fail(.invalid_value, "expected \"{s}\"", .{expected_value});
            return parser.fail(.invalid_value, "expected {any}", .{expected_value});
        }
    };
}

/// Accepts the name of one of `Enum`'s tags.
pub fn enumeration(comptime Enum: type) type {
    return struct {
        pub const zrpc_schema = {};
        pub const Output = Enum;

        pub fn parse(parser: *Parser, value: ?json.Value) Error!Output {
            const present = value orelse return expected(parser, "string", value);
            if (present != .string) return expected(parser, "string", value);
            return std.meta.stringToEnum(Enum, present.string) orelse
                parser.fail(.invalid_value, "invalid enum value \"{s}\"", .{present.string});
        }
    };
}

/// Accepts an absent value or `null` as well as anything `Schema` accepts.
pub fn optional(comptime Schema: type) type {
    assertSchema(Schema);
    return struct {
        pub const zrpc_schema = {};
        pub const Output = ?Schema.Output;

        pub fn parse(parser: *Parser, value: ?json.Value) Error!Output {
            const present = value orelse return null;
            if (present == .null) return null;
            return try Schema.parse(parser, present);
        }
    };
}

/// Uses `fallback` when the value is absent or `null`.
pub fn default(comptime Schema: type, comptime fallback: Schema.Output) type {
    assertSchema(Schema);
    return struct {
        pub const zrpc_schema = {};
        pub const Output = Schema.Output;

        pub fn parse(parser: *Parser, value: ?json.Value) Error!Output {
            const present = value orelse return fallback;
            if (present == .null) return fallback;
            return Schema.parse(parser, present);
        }
    };
}

pub const ArrayOptions = struct {
    min_length: ?usize = null,
    max_length: ?usize = null,
};

pub fn array(comptime Item: type, comptime options: ArrayOptions) type {
    assertSchema(Item);
    return struct {
        pub const zrpc_schema = {};
        pub const Output = []const Item.Output;

        pub fn parse(parser: *Parser, value: ?json.Value) Error!Output {
            const present = value orelse return expected(parser, "array", value);
            if (present != .array) return expected(parser, "array", value);
            const items = present.array.items;
            if (options.min_length) |minimum| if (items.len < minimum) {
                return parser.fail(.too_small, "array must contain at least {d} element(s)", .{minimum});
            };
            if (options.max_length) |maximum| if (items.len > maximum) {
                return parser.fail(.too_big, "array must contain at most {d} element(s)", .{maximum});
            };
            const output = try parser.allocator.alloc(Item.Output, items.len);
            var valid = true;
            for (items, output, 0..) |item, *slot, index| {
                try parser.pushIndex(index);
                defer parser.pop();
                slot.* = Item.parse(parser, item) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Invalid => blk: {
                        valid = false;
                        break :blk undefined;
                    },
                };
            }
            if (!valid) return error.Invalid;
            return output;
        }
    };
}

/// An object whose fields are schemas: `object(.{ .name = string(.{}) })`.
/// Unknown keys are ignored.
pub fn object(comptime shape: anytype) type {
    const shape_fields = @typeInfo(@TypeOf(shape)).@"struct".fields;
    var names: [shape_fields.len][]const u8 = undefined;
    var types: [shape_fields.len]type = undefined;
    for (shape_fields, &names, &types) |field, *name, *field_type| {
        const Schema = @field(shape, field.name);
        assertSchema(Schema);
        name.* = field.name;
        field_type.* = Schema.Output;
    }
    const ObjectOutput = @Struct(.auto, null, &names, &types, &@splat(.{}));

    return struct {
        pub const zrpc_schema = {};
        pub const Output = ObjectOutput;

        pub fn parse(parser: *Parser, value: ?json.Value) Error!Output {
            const present = value orelse return expected(parser, "object", value);
            if (present != .object) return expected(parser, "object", value);
            var output: Output = undefined;
            var valid = true;
            inline for (shape_fields) |field| {
                try parser.pushKey(field.name);
                defer parser.pop();
                const Schema = @field(shape, field.name);
                @field(output, field.name) = Schema.parse(parser, present.object.get(field.name)) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Invalid => blk: {
                        valid = false;
                        break :blk undefined;
                    },
                };
            }
            if (!valid) return error.Invalid;
            return output;
        }
    };
}

/// Objects told apart by the string field `key`:
///
///     discriminatedUnion("kind", .{
///         .circle = object(.{ .kind = literal("circle"), .radius = float(f64, .{}) }),
///         .square = object(.{ .kind = literal("square"), .side = float(f64, .{}) }),
///     })
///
/// The output is a tagged union named after the variants. Include the `key`
/// literal in each variant so the value serializes back with its discriminator.
pub fn discriminatedUnion(comptime key: []const u8, comptime variants: anytype) type {
    const Variants = @TypeOf(variants);
    const variant_fields = @typeInfo(Variants).@"struct".fields;
    const Tag = std.meta.FieldEnum(Variants);
    var names: [variant_fields.len][]const u8 = undefined;
    var types: [variant_fields.len]type = undefined;
    for (variant_fields, &names, &types) |field, *name, *variant_type| {
        const Schema = @field(variants, field.name);
        assertSchema(Schema);
        name.* = field.name;
        variant_type.* = Schema.Output;
    }
    const UnionOutput = @Union(.auto, Tag, &names, &types, &@splat(.{}));

    return struct {
        pub const zrpc_schema = {};
        pub const Output = UnionOutput;

        pub fn parse(parser: *Parser, value: ?json.Value) Error!Output {
            const present = value orelse return expected(parser, "object", value);
            if (present != .object) return expected(parser, "object", value);
            const discriminator = present.object.get(key) orelse .null;
            const tag = if (discriminator == .string) std.meta.stringToEnum(Tag, discriminator.string) else null;
            switch (tag orelse {
                try parser.pushKey(key);
                defer parser.pop();
                return parser.fail(.invalid_union_discriminator, "invalid discriminator value, expected one of {s}", .{tag_list});
            }) {
                inline else => |variant| {
                    const Schema = @field(variants, @tagName(variant));
                    return @unionInit(Output, @tagName(variant), try Schema.parse(parser, present));
                },
            }
        }

        const tag_list = list: {
            var text: []const u8 = "";
            for (variant_fields, 0..) |field, index| {
                text = text ++ (if (index == 0) "" else ", ") ++ "\"" ++ field.name ++ "\"";
            }
            break :list text;
        };
    };
}

/// Adds a custom check to `Schema`.
pub fn refine(comptime Schema: type, comptime check: fn (Schema.Output) bool, comptime message: []const u8) type {
    assertSchema(Schema);
    return struct {
        pub const zrpc_schema = {};
        pub const Output = Schema.Output;

        pub fn parse(parser: *Parser, value: ?json.Value) Error!Output {
            const output = try Schema.parse(parser, value);
            if (!check(output)) return parser.fail(.custom, message, .{});
            return output;
        }
    };
}

/// Accepts any JSON value unchanged; an absent value becomes `null`.
pub fn any() type {
    return struct {
        pub const zrpc_schema = {};
        pub const Output = json.Value;

        pub fn parse(parser: *Parser, value: ?json.Value) Error!Output {
            _ = parser;
            return value orelse .null;
        }
    };
}

fn expected(parser: *Parser, comptime type_name: []const u8, value: ?json.Value) Error {
    return parser.fail(.invalid_type, "expected " ++ type_name ++ ", received {s}", .{typeName(value)});
}

fn assertSchema(comptime T: type) void {
    if (!isSchema(T)) @compileError(@typeName(T) ++ " is not a schema");
}

const testing = std.testing;

fn parseText(comptime Schema: type, allocator: Allocator, text: []const u8) !Result(Schema.Output) {
    const value = try json.parseFromSliceLeaky(json.Value, allocator, text, .{});
    return parse(Schema, allocator, value);
}

test "object collects every issue with its path" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const User = object(.{
        .name = string(.{ .min_length = 1 }),
        .age = int(u8, .{}),
        .tags = array(string(.{}), .{}),
        .nickname = optional(string(.{})),
    });

    const result = try parseText(User, arena.allocator(), "{\"name\":\"\",\"age\":300,\"tags\":[\"a\",1]}");
    const issues = result.invalid;
    try testing.expectEqual(3, issues.len);
    try testing.expectEqualStrings("name", issues[0].path[0].key);
    try testing.expectEqual(IssueCode.too_small, issues[0].code);
    try testing.expectEqualStrings("age", issues[1].path[0].key);
    try testing.expectEqual(1, issues[2].path[1].index);
}

test "object parses into the inferred output type" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Point = object(.{
        .x = int(i32, .{ .min = 0 }),
        .label = default(string(.{}), "origin"),
    });

    const point = (try parseText(Point, arena.allocator(), "{\"x\":4,\"extra\":true}")).ok;
    try testing.expectEqual(4, point.x);
    try testing.expectEqualStrings("origin", point.label);
}

test "discriminated union picks the variant by key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Shape = discriminatedUnion("kind", .{
        .circle = object(.{ .kind = literal("circle"), .radius = float(f64, .{}) }),
        .square = object(.{ .kind = literal("square"), .side = float(f64, .{}) }),
    });

    const shape = (try parseText(Shape, arena.allocator(), "{\"kind\":\"square\",\"side\":2}")).ok;
    try testing.expectEqual(2, shape.square.side);

    const unknown = try parseText(Shape, arena.allocator(), "{\"kind\":\"hexagon\"}");
    try testing.expectEqual(IssueCode.invalid_union_discriminator, unknown.invalid[0].code);
}

test "refine runs after the inner schema" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Even = refine(int(i64, .{}), struct {
        fn isEven(number: i64) bool {
            return @mod(number, 2) == 0;
        }
    }.isEven, "must be even");

    try testing.expectEqual(4, (try parseText(Even, arena.allocator(), "4")).ok);
    try testing.expectEqualStrings("must be even", (try parseText(Even, arena.allocator(), "3")).invalid[0].message);
}
