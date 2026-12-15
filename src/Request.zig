//! A transport-independent view of an incoming HTTP request.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Request = @This();

/// Freed when the request finishes.
allocator: Allocator,
io: std.Io,
method: std.http.Method,
/// The procedure path, or comma-separated paths for a batch, without the base path.
path: []const u8,
/// The raw query string, without `?`.
query: []const u8 = "",
headers: []const std.http.Header = &.{},
body: []const u8 = "",

/// The first header named `name`, compared case-insensitively.
pub fn header(request: *const Request, name: []const u8) ?[]const u8 {
    for (request.headers) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.value;
    }
    return null;
}

/// The percent-decoded value of query parameter `name`.
pub fn queryParam(request: *const Request, name: []const u8) Allocator.Error!?[]const u8 {
    var pairs = std.mem.splitScalar(u8, request.query, '&');
    while (pairs.next()) |pair| {
        const separator = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        const key = try percentDecode(request.allocator, pair[0..separator]);
        if (!std.mem.eql(u8, key, name)) continue;
        if (separator == pair.len) return "";
        return try percentDecode(request.allocator, pair[separator + 1 ..]);
    }
    return null;
}

/// Decodes `%XX` escapes and `+` as a space.
pub fn percentDecode(allocator: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfAny(u8, text, "%+") == null) return text;
    var decoded: std.ArrayList(u8) = try .initCapacity(allocator, text.len);
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        const character = text[index];
        if (character == '+') {
            decoded.appendAssumeCapacity(' ');
        } else if (character == '%' and index + 2 < text.len) {
            const byte = std.fmt.parseInt(u8, text[index + 1 .. index + 3], 16) catch {
                decoded.appendAssumeCapacity(character);
                continue;
            };
            decoded.appendAssumeCapacity(byte);
            index += 2;
        } else {
            decoded.appendAssumeCapacity(character);
        }
    }
    return decoded.items;
}

/// Encodes everything except unreserved characters as `%XX`.
pub fn percentEncode(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |character| {
        if (std.ascii.isAlphanumeric(character) or std.mem.indexOfScalar(u8, "-._~", character) != null) {
            try writer.writeByte(character);
        } else {
            try writer.print("%{X:0>2}", .{character});
        }
    }
}

test "query parameters are percent-decoded" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const request: Request = .{
        .allocator = arena.allocator(),
        .io = undefined,
        .method = .GET,
        .path = "greet",
        .query = "batch=1&input=%7B%220%22%3A%22a+b%22%7D",
    };
    try std.testing.expectEqualStrings("{\"0\":\"a b\"}", (try request.queryParam("input")).?);
    try std.testing.expectEqual(null, try request.queryParam("missing"));
}
