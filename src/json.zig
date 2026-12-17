//! JSON encoding of procedure inputs and outputs.
//!
//! Matches `std.json.Stringify` except that a tagged union is written as its
//! active payload alone, which is how discriminated unions look on the wire.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;

pub fn write(stringify: *Stringify, value: anytype) Stringify.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            if (@hasDecl(T, "jsonStringify")) return stringify.write(value);
            if (info.is_tuple) {
                try stringify.beginArray();
                inline for (info.field_names) |name| try write(stringify, @field(value, name));
                return stringify.endArray();
            }
            try stringify.beginObject();
            inline for (info.field_names, info.field_types) |name, FieldType| {
                if (FieldType == void) continue;
                try stringify.objectField(name);
                try write(stringify, @field(value, name));
            }
            try stringify.endObject();
        },
        .@"union" => |info| {
            if (@hasDecl(T, "jsonStringify")) return stringify.write(value);
            if (info.tag_type == null) @compileError("cannot encode untagged union " ++ @typeName(T));
            switch (value) {
                inline else => |payload| try write(stringify, payload),
            }
        },
        .optional => if (value) |payload| try write(stringify, payload) else try stringify.write(null),
        .pointer => |info| switch (info.size) {
            .one => try write(stringify, value.*),
            .slice => if (info.child == u8) try stringify.write(value) else {
                try stringify.beginArray();
                for (value) |item| try write(stringify, item);
                try stringify.endArray();
            },
            else => @compileError("cannot encode " ++ @typeName(T)),
        },
        .array => try write(stringify, @as([]const @typeInfo(T).array.child, &value)),
        .void => try stringify.write(null),
        else => try stringify.write(value),
    }
}

pub fn encodeAlloc(allocator: Allocator, value: anytype) Allocator.Error![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var stringify: Stringify = .{ .writer = &output.writer };
    write(&stringify, value) catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

/// Converts a Zig value into a `std.json.Value` by encoding and reparsing it.
pub fn toValue(allocator: Allocator, value: anytype) Allocator.Error!std.json.Value {
    const text = try encodeAlloc(allocator, value);
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => unreachable, // the encoder only produces valid JSON
    };
}

test "tagged unions encode as their payload" {
    const Shape = union(enum) {
        circle: struct { kind: enum { circle }, radius: f64 },
        square: struct { kind: enum { square }, side: f64 },
    };
    const text = try encodeAlloc(std.testing.allocator, [_]Shape{.{ .square = .{ .kind = .square, .side = 2 } }});
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("[{\"kind\":\"square\",\"side\":2}]", text);
}
