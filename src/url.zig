//! Percent-encoding for URL paths and query strings.

const std = @import("std");
const Allocator = std.mem.Allocator;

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
