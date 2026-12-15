//! State shared by every schema while parsing one value: the allocator, the
//! current path into the value and the issues found so far.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Parser = @This();

allocator: Allocator,
path: std.ArrayList(PathSegment) = .empty,
issues: std.ArrayList(Issue) = .empty,

pub const Error = error{ Invalid, OutOfMemory };

pub const PathSegment = union(enum) {
    key: []const u8,
    index: usize,
};

pub const IssueCode = enum {
    invalid_type,
    too_small,
    too_big,
    invalid_value,
    invalid_union_discriminator,
    custom,
};

pub const Issue = struct {
    code: IssueCode,
    path: []const PathSegment,
    message: []const u8,
};

pub fn init(allocator: Allocator) Parser {
    return .{ .allocator = allocator };
}

/// Records an issue at the current path and returns `error.Invalid`.
pub fn fail(parser: *Parser, code: IssueCode, comptime format: []const u8, arguments: anytype) Error {
    try parser.issues.append(parser.allocator, .{
        .code = code,
        .path = try parser.allocator.dupe(PathSegment, parser.path.items),
        .message = try std.fmt.allocPrint(parser.allocator, format, arguments),
    });
    return error.Invalid;
}

pub fn pushKey(parser: *Parser, key: []const u8) Allocator.Error!void {
    try parser.path.append(parser.allocator, .{ .key = key });
}

pub fn pushIndex(parser: *Parser, index: usize) Allocator.Error!void {
    try parser.path.append(parser.allocator, .{ .index = index });
}

pub fn pop(parser: *Parser) void {
    _ = parser.path.pop();
}

pub fn typeName(value: ?std.json.Value) []const u8 {
    const present = value orelse return "undefined";
    return switch (present) {
        .null => "null",
        .bool => "boolean",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}
