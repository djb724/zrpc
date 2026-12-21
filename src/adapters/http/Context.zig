//! The base context of procedures served over HTTP: what the request says
//! besides its body, which becomes the input.

const std = @import("std");
const Allocator = std.mem.Allocator;

const url = @import("../../url.zig");

const Context = @This();

/// Freed when the request finishes.
allocator: Allocator,
io: std.Io,
method: std.http.Method,
version: std.http.Version = .@"HTTP/1.1",
/// The procedure path, or comma-separated paths for a batch, without the base path.
path: []const u8,
/// The raw query string, without `?`.
query: []const u8 = "",
headers: []const std.http.Header = &.{},
/// The client's address; `null` when the request did not come from a socket.
peer: ?std.Io.net.IpAddress = null,

/// The first header named `name`, compared case-insensitively.
pub fn header(context: Context, name: []const u8) ?[]const u8 {
    for (context.headers) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.value;
    }
    return null;
}

/// The percent-decoded value of query parameter `name`.
pub fn queryParam(context: Context, name: []const u8) Allocator.Error!?[]const u8 {
    var pairs = std.mem.splitScalar(u8, context.query, '&');
    while (pairs.next()) |pair| {
        const separator = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        const key = try url.percentDecode(context.allocator, pair[0..separator]);
        if (!std.mem.eql(u8, key, name)) continue;
        if (separator == pair.len) return "";
        return try url.percentDecode(context.allocator, pair[separator + 1 ..]);
    }
    return null;
}

test "query parameters are percent-decoded" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const context: Context = .{
        .allocator = arena.allocator(),
        .io = undefined,
        .method = .GET,
        .path = "greet",
        .query = "batch=1&input=%7B%220%22%3A%22a+b%22%7D",
    };
    try std.testing.expectEqualStrings("{\"0\":\"a b\"}", (try context.queryParam("input")).?);
    try std.testing.expectEqual(null, try context.queryParam("missing"));
}
