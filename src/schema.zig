//! Validation schemas, in the spirit of zod.
//!
//! A schema is a type built at compile time. Each one exposes:
//!   - `Output`: the Zig type a successful parse produces
//!   - `parse(allocator, value)`: checks a `std.json.Value` (`null` meaning the
//!     value is absent) and returns an `Output`, or the first validation error
//!
//! Parsed strings alias the memory of the parsed JSON value; use an arena for both.
//!
//!     const User = z.object(.{
//!         .name = z.string(.{ .min_length = 1 }),
//!         .email = z.email,
//!         .age = z.optional(z.int(u8, .{})),
//!     });
//!     // User.Output == struct { name: []const u8, email: []const u8, age: ?u8 }

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const encoding = @import("json.zig");

pub const formats = @import("schema/formats.zig");
pub const Format = formats.Format;

/// Why a value was rejected, named after zod v4's issue codes.
pub const ValidationError = error{
    /// The value is absent or of the wrong JSON type.
    InvalidType,
    /// A number, length or item count is below its bound.
    TooSmall,
    /// A number, length or item count is above its bound.
    TooBig,
    /// A string fails its pattern, format or content check.
    InvalidFormat,
    NotMultipleOf,
    /// A strict object has a key it does not declare.
    UnrecognizedKeys,
    /// No option of a union matched.
    InvalidUnion,
    /// A record key was rejected by its key schema.
    InvalidKey,
    /// A literal or enumeration got a value it does not list.
    InvalidValue,
    /// A `refine` check returned false.
    Custom,
};

pub const Error = ValidationError || Allocator.Error;

/// Whether `T` is a schema built by this module.
pub fn isSchema(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "zrpc_schema");
}

pub const StringOptions = struct {
    /// Minimum length in code points.
    min_length: ?usize = null,
    /// Maximum length in code points.
    max_length: ?usize = null,
    /// Exact length in code points.
    length: ?usize = null,
    /// A regex (mvzr syntax) that must match somewhere in the string; anchor
    /// it with `^...$` to match the whole string.
    pattern: ?[]const u8 = null,
    format: ?Format = null,
    starts_with: ?[]const u8 = null,
    ends_with: ?[]const u8 = null,
    includes: ?[]const u8 = null,
    /// Rejects ASCII uppercase letters.
    lowercase: bool = false,
    /// Rejects ASCII lowercase letters.
    uppercase: bool = false,
    /// Removes leading and trailing ASCII whitespace before the checks.
    trim: bool = false,
    /// Lowercases ASCII letters before the checks.
    to_lowercase: bool = false,
    /// Uppercases ASCII letters before the checks.
    to_uppercase: bool = false,
};

pub fn string(comptime options: StringOptions) type {
    const pattern_regex = if (options.pattern) |pattern| formats.compile(pattern) else {};
    return struct {
        pub const zrpc_schema = {};
        pub const Output = []const u8;

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            const present = value orelse return error.InvalidType;
            if (present != .string) return error.InvalidType;
            var text = present.string;
            if (options.trim) text = std.mem.trim(u8, text, &std.ascii.whitespace);
            if (options.to_lowercase) text = try std.ascii.allocLowerString(allocator, text);
            if (options.to_uppercase) text = try std.ascii.allocUpperString(allocator, text);

            const length = std.unicode.utf8CountCodepoints(text) catch text.len;
            try checkSize(length, options.min_length, options.max_length, options.length);
            if (options.pattern != null and !pattern_regex.isMatch(text)) return error.InvalidFormat;
            if (options.format) |format| if (!try formats.check(format, allocator, text)) return error.InvalidFormat;
            if (options.starts_with) |prefix| if (!std.mem.startsWith(u8, text, prefix)) return error.InvalidFormat;
            if (options.ends_with) |suffix| if (!std.mem.endsWith(u8, text, suffix)) return error.InvalidFormat;
            if (options.includes) |needle| if (std.mem.indexOf(u8, text, needle) == null) return error.InvalidFormat;
            if (options.lowercase and containsAny(text, std.ascii.isUpper)) return error.InvalidFormat;
            if (options.uppercase and containsAny(text, std.ascii.isLower)) return error.InvalidFormat;
            return text;
        }
    };
}

/// Shorthands for `string(.{ .format = ... })`, usable directly as field
/// schemas: `object(.{ .contact = email })`.
pub const email = string(.{ .format = .email });
pub const url = string(.{ .format = .url });
pub const uuid = string(.{ .format = .uuid });
pub const guid = string(.{ .format = .guid });
pub const cuid = string(.{ .format = .cuid });
pub const cuid2 = string(.{ .format = .cuid2 });
pub const ulid = string(.{ .format = .ulid });
pub const nanoid = string(.{ .format = .nanoid });
pub const ipv4 = string(.{ .format = .ipv4 });
pub const ipv6 = string(.{ .format = .ipv6 });
pub const cidrv4 = string(.{ .format = .cidrv4 });
pub const cidrv6 = string(.{ .format = .cidrv6 });
pub const base64 = string(.{ .format = .base64 });
pub const base64url = string(.{ .format = .base64url });
pub const hex = string(.{ .format = .hex });
pub const jwt = string(.{ .format = .jwt });
pub const md5 = string(.{ .format = .md5 });
pub const sha1 = string(.{ .format = .sha1 });
pub const sha256 = string(.{ .format = .sha256 });
pub const sha384 = string(.{ .format = .sha384 });
pub const sha512 = string(.{ .format = .sha512 });
pub const datetime = string(.{ .format = .datetime });
pub const date = string(.{ .format = .date });
pub const time = string(.{ .format = .time });
pub const duration = string(.{ .format = .duration });

fn containsAny(text: []const u8, predicate: fn (u8) bool) bool {
    for (text) |character| if (predicate(character)) return true;
    return false;
}

/// Bounds shared by `int` and `float`. `min`/`max` are inclusive, `gt`/`lt`
/// exclusive: zod's `positive()` is `.gt = 0`, `nonnegative()` is `.min = 0`.
pub fn NumberOptions(comptime T: type) type {
    return struct {
        min: ?T = null,
        max: ?T = null,
        gt: ?T = null,
        lt: ?T = null,
        multiple_of: ?T = null,
    };
}

pub const IntOptions = NumberOptions;
pub const FloatOptions = NumberOptions;

/// Values outside `T`'s range are `TooSmall` or `TooBig`; non-integral
/// numbers are `InvalidType`.
pub fn int(comptime T: type, comptime options: NumberOptions(T)) type {
    return struct {
        pub const zrpc_schema = {};
        pub const Output = T;

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            _ = allocator;
            const present = value orelse return error.InvalidType;
            const number: T = switch (present) {
                .integer => |integer| std.math.cast(T, integer) orelse return outOfRange(integer < 0),
                .float => |fractional| number: {
                    if (!std.math.isFinite(fractional) or @trunc(fractional) != fractional) return error.InvalidType;
                    const lower: f64 = @floatFromInt(std.math.minInt(T));
                    const upper_exclusive = @as(f64, @floatFromInt(std.math.maxInt(T))) + 1;
                    if (fractional < lower or fractional >= upper_exclusive) return outOfRange(fractional < 0);
                    break :number @intFromFloat(fractional);
                },
                .number_string => |text| std.fmt.parseInt(T, text, 10) catch |err| switch (err) {
                    error.Overflow => return outOfRange(text[0] == '-'),
                    error.InvalidCharacter => return error.InvalidType,
                },
                else => return error.InvalidType,
            };
            return checkNumber(T, options, number);
        }

        fn outOfRange(below: bool) Error {
            return if (below) error.TooSmall else error.TooBig;
        }
    };
}

/// Rejects non-finite numbers, as zod v4's `z.number()` does.
pub fn float(comptime T: type, comptime options: NumberOptions(T)) type {
    return struct {
        pub const zrpc_schema = {};
        pub const Output = T;

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            _ = allocator;
            const present = value orelse return error.InvalidType;
            const number: T = switch (present) {
                .integer => |integer| @floatFromInt(integer),
                .float => |number| @floatCast(number),
                .number_string => |text| std.fmt.parseFloat(T, text) catch return error.InvalidType,
                else => return error.InvalidType,
            };
            if (!std.math.isFinite(number)) return error.InvalidType;
            return checkNumber(T, options, number);
        }
    };
}

fn checkNumber(comptime T: type, comptime options: NumberOptions(T), number: T) Error!T {
    if (options.min) |minimum| if (number < minimum) return error.TooSmall;
    if (options.gt) |minimum| if (number <= minimum) return error.TooSmall;
    if (options.max) |maximum| if (number > maximum) return error.TooBig;
    if (options.lt) |maximum| if (number >= maximum) return error.TooBig;
    if (options.multiple_of) |divisor| if (!isMultiple(T, number, divisor)) return error.NotMultipleOf;
    return number;
}

fn isMultiple(comptime T: type, number: T, divisor: T) bool {
    if (@typeInfo(T) == .int) return @rem(number, divisor) == 0;
    // Tolerates float error, so 0.3 counts as a multiple of 0.1.
    const quotient = number / divisor;
    return @abs(quotient - @round(quotient)) <= 1e-9 * @max(1, @abs(quotient));
}

pub fn boolean() type {
    return struct {
        pub const zrpc_schema = {};
        pub const Output = bool;

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            _ = allocator;
            const present = value orelse return error.InvalidType;
            if (present != .bool) return error.InvalidType;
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

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            _ = allocator;
            const present = value orelse return error.InvalidValue;
            if (is_string) {
                if (present != .string or !std.mem.eql(u8, present.string, expected_value)) return error.InvalidValue;
                return @enumFromInt(0);
            }
            if (Output == bool) {
                if (present != .bool or present.bool != expected_value) return error.InvalidValue;
                return expected_value;
            }
            const matches = switch (present) {
                .integer => |integer| integer == expected_value,
                .float => |number| number == @as(f64, @floatFromInt(expected_value)),
                else => false,
            };
            if (!matches) return error.InvalidValue;
            return expected_value;
        }
    };
}

/// Accepts the name of one of `Enum`'s tags.
pub fn enumeration(comptime Enum: type) type {
    return struct {
        pub const zrpc_schema = {};
        pub const Output = Enum;

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            _ = allocator;
            if (value) |present| if (present == .string) {
                if (std.meta.stringToEnum(Enum, present.string)) |tag| return tag;
            };
            return error.InvalidValue;
        }
    };
}

const Optionality = enum { optional, nullable, nullish };

/// Accepts an absent value as well as anything `Schema` accepts.
pub fn optional(comptime Schema: type) type {
    return Optional(Schema, .optional);
}

/// Accepts `null` as well as anything `Schema` accepts.
pub fn nullable(comptime Schema: type) type {
    return Optional(Schema, .nullable);
}

/// Accepts an absent value or `null` as well as anything `Schema` accepts.
pub fn nullish(comptime Schema: type) type {
    return Optional(Schema, .nullish);
}

fn Optional(comptime Schema: type, comptime kind: Optionality) type {
    assertSchema(Schema);
    return struct {
        pub const zrpc_schema = {};
        pub const Output = ?Schema.Output;
        pub const Inner = Schema;
        pub const optionality = kind;

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            if (value == null and kind != .nullable) return null;
            if (value != null and value.? == .null and kind != .optional) return null;
            return try Schema.parse(allocator, value);
        }
    };
}

/// Uses `fallback` when the value is absent.
pub fn default(comptime Schema: type, comptime fallback: Schema.Output) type {
    assertSchema(Schema);
    return struct {
        pub const zrpc_schema = {};
        pub const Output = Schema.Output;

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            const present = value orelse return fallback;
            return Schema.parse(allocator, present);
        }
    };
}

pub const ArrayOptions = struct {
    min_length: ?usize = null,
    max_length: ?usize = null,
    /// Exact number of items.
    length: ?usize = null,
};

pub fn array(comptime Item: type, comptime options: ArrayOptions) type {
    assertSchema(Item);
    return struct {
        pub const zrpc_schema = {};
        pub const Output = []const Item.Output;
        pub const Element = Item;

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            const present = value orelse return error.InvalidType;
            if (present != .array) return error.InvalidType;
            const items = present.array.items;
            try checkSize(items.len, options.min_length, options.max_length, options.length);
            const output = try allocator.alloc(Item.Output, items.len);
            for (items, output) |item, *slot| slot.* = try Item.parse(allocator, item);
            return output;
        }
    };
}

/// A fixed-length array whose items are `items`, in order: `tuple(.{ string(.{}), int(u8, .{}) })`.
/// The output is a Zig tuple.
pub fn tuple(comptime items: anytype) type {
    const item_fields = @typeInfo(@TypeOf(items)).@"struct".fields;
    var outputs: [item_fields.len]type = undefined;
    for (item_fields, &outputs) |field, *output| {
        const Schema = @field(items, field.name);
        assertSchema(Schema);
        output.* = Schema.Output;
    }
    const TupleOutput = @Tuple(&outputs);

    return struct {
        pub const zrpc_schema = {};
        pub const Output = TupleOutput;

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            const present = value orelse return error.InvalidType;
            if (present != .array) return error.InvalidType;
            const elements = present.array.items;
            try checkSize(elements.len, null, null, item_fields.len);
            var output: Output = undefined;
            inline for (item_fields, 0..) |field, index| {
                output[index] = try @field(items, field.name).parse(allocator, elements[index]);
            }
            return output;
        }
    };
}

/// An object with string keys accepted by `Key` and values accepted by
/// `Value`. The output serializes back to a JSON object.
pub fn record(comptime Key: type, comptime Value: type) type {
    assertSchema(Key);
    assertSchema(Value);
    if (Key.Output != []const u8) @compileError("record keys must be a string schema");
    return struct {
        pub const zrpc_schema = {};
        pub const Output = Record(Value.Output);

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            const present = value orelse return error.InvalidType;
            if (present != .object) return error.InvalidType;
            var output: Output = .{};
            try output.map.ensureTotalCapacity(allocator, present.object.count());
            var entries = present.object.iterator();
            while (entries.next()) |entry| {
                const key = Key.parse(allocator, .{ .string = entry.key_ptr.* }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidKey,
                };
                output.map.putAssumeCapacity(key, try Value.parse(allocator, entry.value_ptr.*));
            }
            return output;
        }
    };
}

/// The output of `record`: string keys in input order.
pub fn Record(comptime Value: type) type {
    return struct {
        map: std.StringArrayHashMapUnmanaged(Value) = .empty,

        pub fn jsonStringify(output: @This(), stringify: *json.Stringify) json.Stringify.Error!void {
            try stringify.beginObject();
            for (output.map.keys(), output.map.values()) |key, item| {
                try stringify.objectField(key);
                try encoding.write(stringify, item);
            }
            try stringify.endObject();
        }
    };
}

/// An object whose fields are schemas: `object(.{ .name = string(.{}) })`.
/// Unknown keys are dropped.
pub fn object(comptime shape: anytype) type {
    return Object(shapeNames(shape), shapeSchemas(shape), false);
}

/// Like `object`, but unknown keys are `error.UnrecognizedKeys`.
pub fn strictObject(comptime shape: anytype) type {
    return Object(shapeNames(shape), shapeSchemas(shape), true);
}

fn shapeNames(comptime shape: anytype) []const []const u8 {
    return std.meta.fieldNames(@TypeOf(shape));
}

fn shapeSchemas(comptime shape: anytype) []const type {
    const fields = @typeInfo(@TypeOf(shape)).@"struct".fields;
    var schemas: [fields.len]type = undefined;
    for (fields, &schemas) |field, *schema| schema.* = @field(shape, field.name);
    const final = schemas;
    return &final;
}

fn Object(comptime names: []const []const u8, comptime schemas: []const type, comptime strict: bool) type {
    var outputs: [schemas.len]type = undefined;
    for (schemas, &outputs) |Schema, *output| {
        assertSchema(Schema);
        output.* = Schema.Output;
    }
    const ObjectOutput = @Struct(.auto, null, names, &outputs, &@splat(.{}));

    return struct {
        pub const zrpc_schema = {};
        pub const Output = ObjectOutput;
        pub const field_names = names;
        pub const field_schemas = schemas;
        pub const is_strict = strict;

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            const present = value orelse return error.InvalidType;
            if (present != .object) return error.InvalidType;
            var output: Output = undefined;
            inline for (names, schemas) |name, Schema| {
                @field(output, name) = try Schema.parse(allocator, present.object.get(name));
            }
            if (strict) for (present.object.keys()) |key| {
                const known = inline for (names) |name| {
                    if (std.mem.eql(u8, key, name)) break true;
                } else false;
                if (!known) return error.UnrecognizedKeys;
            };
            return output;
        }
    };
}

fn assertObject(comptime T: type) void {
    if (!isSchema(T) or !@hasDecl(T, "field_names")) @compileError(@typeName(T) ++ " is not an object schema");
}

fn fieldIndex(comptime Schema: type, comptime name: []const u8) usize {
    for (Schema.field_names, 0..) |field_name, index| {
        if (std.mem.eql(u8, field_name, name)) return index;
    }
    @compileError(@typeName(Schema) ++ " has no field \"" ++ name ++ "\"");
}

/// Every field of `Schema` made `optional`.
pub fn partial(comptime Schema: type) type {
    assertObject(Schema);
    var schemas: [Schema.field_schemas.len]type = undefined;
    for (Schema.field_schemas, &schemas) |Field, *schema| {
        const already_optional = @hasDecl(Field, "optionality") and Field.optionality != .nullable;
        schema.* = if (already_optional) Field else optional(Field);
    }
    const final = schemas;
    return Object(Schema.field_names, &final, Schema.is_strict);
}

/// Every field of `Schema` with `optional` removed (`nullish` becomes `nullable`).
pub fn required(comptime Schema: type) type {
    assertObject(Schema);
    var schemas: [Schema.field_schemas.len]type = undefined;
    for (Schema.field_schemas, &schemas) |Field, *schema| {
        schema.* = if (!@hasDecl(Field, "optionality")) Field else switch (Field.optionality) {
            .optional => Field.Inner,
            .nullish => nullable(Field.Inner),
            .nullable => Field,
        };
    }
    const final = schemas;
    return Object(Schema.field_names, &final, Schema.is_strict);
}

/// Only the fields of `Schema` named in `keys`.
pub fn pick(comptime Schema: type, comptime keys: []const []const u8) type {
    assertObject(Schema);
    for (keys) |key| _ = fieldIndex(Schema, key);
    return filterFields(Schema, keys, true);
}

/// The fields of `Schema` not named in `keys`.
pub fn omit(comptime Schema: type, comptime keys: []const []const u8) type {
    assertObject(Schema);
    for (keys) |key| _ = fieldIndex(Schema, key);
    return filterFields(Schema, keys, false);
}

fn filterFields(comptime Schema: type, comptime keys: []const []const u8, comptime keep_listed: bool) type {
    var names: []const []const u8 = &.{};
    var schemas: []const type = &.{};
    for (Schema.field_names, Schema.field_schemas) |name, Field| {
        const listed = for (keys) |key| {
            if (std.mem.eql(u8, key, name)) break true;
        } else false;
        if (listed == keep_listed) {
            names = names ++ .{name};
            schemas = schemas ++ .{Field};
        }
    }
    return Object(names, schemas, Schema.is_strict);
}

/// `Schema` with the fields of `shape` added, replacing any with the same name.
pub fn extend(comptime Schema: type, comptime shape: anytype) type {
    assertObject(Schema);
    return extendFields(Schema, shapeNames(shape), shapeSchemas(shape), Schema.is_strict);
}

/// `First` with the fields of `Second` added, replacing any with the same
/// name. Unknown keys are handled as `Second` handles them.
pub fn merge(comptime First: type, comptime Second: type) type {
    assertObject(First);
    assertObject(Second);
    return extendFields(First, Second.field_names, Second.field_schemas, Second.is_strict);
}

fn extendFields(comptime Schema: type, comptime added_names: []const []const u8, comptime added_schemas: []const type, comptime strict: bool) type {
    var names: []const []const u8 = &.{};
    var schemas: []const type = &.{};
    for (Schema.field_names, Schema.field_schemas) |name, Field| {
        const replaced = for (added_names, added_schemas) |added_name, Added| {
            if (std.mem.eql(u8, added_name, name)) break Added;
        } else null;
        names = names ++ .{name};
        schemas = schemas ++ .{replaced orelse Field};
    }
    for (added_names, added_schemas) |added_name, Added| {
        const existing = for (Schema.field_names) |name| {
            if (std.mem.eql(u8, name, added_name)) break true;
        } else false;
        if (!existing) {
            names = names ++ .{added_name};
            schemas = schemas ++ .{Added};
        }
    }
    return Object(names, schemas, strict);
}

/// An `enumeration` of the field names of `Schema`.
pub fn keyof(comptime Schema: type) type {
    assertObject(Schema);
    return enumeration(std.meta.FieldEnum(Schema.Output));
}

/// zod's `union`: the first of `options` that parses wins.
///
///     anyOf(.{ .text = string(.{}), .count = int(u32, .{}) })
///
/// The output is a tagged union named after the options.
pub fn anyOf(comptime options: anytype) type {
    const Options = @TypeOf(options);
    const option_fields = @typeInfo(Options).@"struct".fields;
    var outputs: [option_fields.len]type = undefined;
    for (option_fields, &outputs) |field, *output| {
        const Schema = @field(options, field.name);
        assertSchema(Schema);
        output.* = Schema.Output;
    }
    const UnionOutput = @Union(.auto, std.meta.FieldEnum(Options), std.meta.fieldNames(Options), &outputs, &@splat(.{}));

    return struct {
        pub const zrpc_schema = {};
        pub const Output = UnionOutput;

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            inline for (option_fields) |field| {
                if (@field(options, field.name).parse(allocator, value)) |output| {
                    return @unionInit(Output, field.name, output);
                } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
            }
            return error.InvalidUnion;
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
    var types: [variant_fields.len]type = undefined;
    for (variant_fields, &types) |field, *variant_type| {
        const Schema = @field(variants, field.name);
        assertSchema(Schema);
        variant_type.* = Schema.Output;
    }
    const UnionOutput = @Union(.auto, Tag, std.meta.fieldNames(Variants), &types, &@splat(.{}));

    return struct {
        pub const zrpc_schema = {};
        pub const Output = UnionOutput;

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            const present = value orelse return error.InvalidType;
            if (present != .object) return error.InvalidType;
            const discriminator = present.object.get(key) orelse .null;
            const tag = if (discriminator == .string) std.meta.stringToEnum(Tag, discriminator.string) else null;
            switch (tag orelse return error.InvalidUnion) {
                inline else => |variant| {
                    const Schema = @field(variants, @tagName(variant));
                    return @unionInit(Output, @tagName(variant), try Schema.parse(allocator, present));
                },
            }
        }
    };
}

/// Adds a custom check to `Schema`, run once `Schema` itself has parsed;
/// `error.Custom` when it returns false.
pub fn refine(comptime Schema: type, comptime check: fn (Schema.Output) bool) type {
    assertSchema(Schema);
    return struct {
        pub const zrpc_schema = {};
        pub const Output = Schema.Output;

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            const output = try Schema.parse(allocator, value);
            if (!check(output)) return error.Custom;
            return output;
        }
    };
}

/// Accepts any JSON value unchanged; an absent value becomes `null`.
pub fn any() type {
    return struct {
        pub const zrpc_schema = {};
        pub const Output = json.Value;

        pub fn parse(allocator: Allocator, value: ?json.Value) Error!Output {
            _ = allocator;
            return value orelse .null;
        }
    };
}

fn checkSize(size: usize, minimum: ?usize, maximum: ?usize, exact: ?usize) Error!void {
    if (minimum) |bound| if (size < bound) return error.TooSmall;
    if (maximum) |bound| if (size > bound) return error.TooBig;
    if (exact) |bound| {
        if (size < bound) return error.TooSmall;
        if (size > bound) return error.TooBig;
    }
}

fn assertSchema(comptime T: type) void {
    if (!isSchema(T)) @compileError(@typeName(T) ++ " is not a schema");
}

const testing = std.testing;

fn parseText(comptime Schema: type, allocator: Allocator, text: []const u8) Error!Schema.Output {
    const value = json.parseFromSliceLeaky(json.Value, allocator, text, .{}) catch unreachable;
    return Schema.parse(allocator, value);
}

test "object returns the first field's error" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const User = object(.{
        .name = string(.{ .min_length = 1 }),
        .age = int(u8, .{}),
        .tags = array(string(.{}), .{}),
        .nickname = optional(string(.{})),
    });

    try testing.expectError(error.TooSmall, parseText(User, arena.allocator(), "{\"name\":\"\",\"age\":300}"));
    try testing.expectError(error.TooBig, parseText(User, arena.allocator(), "{\"name\":\"a\",\"age\":300}"));
    try testing.expectError(error.InvalidType, parseText(User, arena.allocator(), "{\"name\":\"a\",\"age\":3,\"tags\":[\"a\",1]}"));
}

test "object parses into the inferred output type" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Point = object(.{
        .x = int(i32, .{ .min = 0 }),
        .label = default(string(.{}), "origin"),
    });

    const point = try parseText(Point, arena.allocator(), "{\"x\":4,\"extra\":true}");
    try testing.expectEqual(4, point.x);
    try testing.expectEqualStrings("origin", point.label);
}

test "optional, nullable and nullish differ on absent and null" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Fields = object(.{
        .a = optional(int(u8, .{})),
        .b = nullable(int(u8, .{})),
        .c = nullish(int(u8, .{})),
    });

    const absent = try parseText(Fields, arena.allocator(), "{\"b\":null}");
    try testing.expectEqual(null, absent.a);
    try testing.expectEqual(null, absent.c);
    try testing.expectError(error.InvalidType, parseText(Fields, arena.allocator(), "{\"a\":null,\"b\":null}"));
    try testing.expectError(error.InvalidType, parseText(Fields, arena.allocator(), "{}"));
}

test "string transforms run before the checks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Code = string(.{ .trim = true, .to_uppercase = true, .pattern = "^[A-Z]{3}$" });
    try testing.expectEqualStrings("ABC", try parseText(Code, arena.allocator(), "\"  abc \""));
    try testing.expectError(error.InvalidFormat, parseText(Code, arena.allocator(), "\"ab1\""));
}

test "number bounds distinguish inclusive and exclusive" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Positive = float(f64, .{ .gt = 0, .multiple_of = 0.5 });
    try testing.expectEqual(1.5, try parseText(Positive, arena.allocator(), "1.5"));

    try testing.expectError(error.TooSmall, parseText(Positive, arena.allocator(), "0"));
    try testing.expectError(error.NotMultipleOf, parseText(Positive, arena.allocator(), "0.3"));
    try testing.expectError(error.TooSmall, parseText(int(u8, .{}), arena.allocator(), "-1"));
    try testing.expectError(error.InvalidType, parseText(Positive, arena.allocator(), "1e400"));
}

test "strict objects reject unknown keys, and shape helpers rebuild objects" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const User = strictObject(.{ .name = string(.{}), .age = int(u8, .{}), .email = string(.{}) });
    try testing.expectError(error.UnrecognizedKeys, parseText(User, arena.allocator(), "{\"name\":\"Ada\",\"age\":36,\"email\":\"a\",\"x\":1}"));

    const Patch = partial(omit(User, &.{"email"}));
    const patch = try parseText(Patch, arena.allocator(), "{\"age\":37}");
    try testing.expectEqual(null, patch.name);
    try testing.expectEqual(37, patch.age.?);

    const Named = required(extend(pick(Patch, &.{"name"}), .{ .admin = boolean() }));
    const named = try parseText(Named, arena.allocator(), "{\"name\":\"Ada\",\"admin\":true}");
    try testing.expectEqualStrings("Ada", named.name);
    try testing.expectEqual(.name, try parseText(keyof(Named), arena.allocator(), "\"name\""));
}

test "anyOf takes the first option that parses" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Id = anyOf(.{ .number = int(u32, .{}), .text = string(.{ .format = .uuid }) });

    try testing.expectEqual(7, (try parseText(Id, arena.allocator(), "7")).number);
    try testing.expectError(error.InvalidUnion, parseText(Id, arena.allocator(), "\"seven\""));
}

test "tuple and record" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Pair = tuple(.{ string(.{}), int(u8, .{}) });
    try testing.expectEqual(1, (try parseText(Pair, arena.allocator(), "[\"a\",1]"))[1]);
    try testing.expectError(error.TooSmall, parseText(Pair, arena.allocator(), "[\"a\"]"));

    const Scores = record(string(.{ .min_length = 2 }), int(u8, .{}));
    const scores = try parseText(Scores, arena.allocator(), "{\"ada\":3,\"bo\":4}");
    try testing.expectEqual(4, scores.map.get("bo").?);
    try testing.expectError(error.InvalidKey, parseText(Scores, arena.allocator(), "{\"a\":3}"));
    const encoded = try encoding.encodeAlloc(arena.allocator(), scores);
    try testing.expectEqualStrings("{\"ada\":3,\"bo\":4}", encoded);
}

test "discriminated union picks the variant by key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Shape = discriminatedUnion("kind", .{
        .circle = object(.{ .kind = literal("circle"), .radius = float(f64, .{}) }),
        .square = object(.{ .kind = literal("square"), .side = float(f64, .{}) }),
    });

    const shape = try parseText(Shape, arena.allocator(), "{\"kind\":\"square\",\"side\":2}");
    try testing.expectEqual(2, shape.square.side);
    try testing.expectError(error.InvalidUnion, parseText(Shape, arena.allocator(), "{\"kind\":\"hexagon\"}"));
}

test "refine runs after the schema parses" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Signup = object(.{ .password = string(.{}), .confirm = string(.{}) });
    const Matching = refine(Signup, struct {
        fn check(signup: Signup.Output) bool {
            return std.mem.eql(u8, signup.password, signup.confirm);
        }
    }.check);

    try testing.expectError(error.Custom, parseText(Matching, arena.allocator(), "{\"password\":\"a\",\"confirm\":\"b\"}"));
    try testing.expectError(error.InvalidType, parseText(Matching, arena.allocator(), "{\"password\":\"a\"}"));
}

test {
    _ = formats;
    testing.refAllDecls(@This());
}
