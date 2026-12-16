//! String formats checked by `string(.{ .format = ... })`, following zod v4's
//! definitions. Most are regexes run by the vendored mvzr; formats whose zod
//! regex relies on lookaround or calendar rules add a few lines of Zig.

const std = @import("std");
const mvzr = @import("mvzr");
const Allocator = std.mem.Allocator;

pub const Format = enum {
    email,
    url,
    uuid,
    guid,
    cuid,
    cuid2,
    ulid,
    nanoid,
    ipv4,
    ipv6,
    cidrv4,
    cidrv6,
    base64,
    base64url,
    hex,
    jwt,
    md5,
    sha1,
    sha256,
    sha384,
    sha512,
    datetime,
    date,
    time,
    duration,
};

/// Compiles `pattern` at comptime into a regex sized to fit it.
pub fn compile(comptime pattern: []const u8) Regex(pattern) {
    comptime {
        @setEvalBranchQuota(1_000_000);
        return Regex(pattern).compile(pattern) orelse @compileError("invalid regex: " ++ pattern);
    }
}

pub fn Regex(comptime pattern: []const u8) type {
    @setEvalBranchQuota(1_000_000);
    const operations, const sets = mvzr.resourcesNeeded(pattern);
    return mvzr.SizedRegex(operations, sets);
}

/// Whether `text` is in `format`. Allocates only for `jwt`, to decode its header.
pub fn check(comptime format: Format, allocator: Allocator, text: []const u8) Allocator.Error!bool {
    // mvzr's `$` also matches before a final newline; no format allows one.
    if (std.mem.indexOfAny(u8, text, "\r\n") != null) return false;
    return switch (format) {
        .email => matches("^[A-Za-z0-9_'+\\-.]*[A-Za-z0-9_+-]@([A-Za-z0-9][A-Za-z0-9\\-]*\\.)+[A-Za-z]{2,}$", text) and
            text[0] != '.' and std.mem.indexOf(u8, text, "..") == null,
        .url => isUrl(text),
        .uuid => matches("^([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-8][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}|00000000-0000-0000-0000-000000000000|ffffffff-ffff-ffff-ffff-ffffffffffff)$", text),
        .guid => matches("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", text),
        .cuid => matches("^[cC][^\\s-]{8,}$", text),
        .cuid2 => matches("^[0-9a-z]+$", text),
        .ulid => matches("^[0-9A-HJKMNP-TV-Za-hjkmnp-tv-z]{26}$", text),
        .nanoid => matches("^[a-zA-Z0-9_-]{21}$", text),
        .ipv4 => isIpv4(text),
        .ipv6 => isIpv6(text),
        .cidrv4 => isCidr(text, isIpv4, "^(3[0-2]|[12][0-9]|[0-9])$"),
        .cidrv6 => isCidr(text, isIpv6, "^(12[0-8]|1[01][0-9]|[1-9][0-9]|[0-9])$"),
        .base64 => matches("^([0-9a-zA-Z+/]{4})*(([0-9a-zA-Z+/]{2}==)|([0-9a-zA-Z+/]{3}=))?$", text),
        .base64url => isBase64Url(text),
        .hex => matches("^[0-9a-fA-F]*$", text),
        .jwt => isJwt(allocator, text),
        .md5 => matches("^[0-9a-fA-F]{32}$", text),
        .sha1 => matches("^[0-9a-fA-F]{40}$", text),
        .sha256 => matches("^[0-9a-fA-F]{64}$", text),
        .sha384 => matches("^[0-9a-fA-F]{96}$", text),
        .sha512 => matches("^[0-9a-fA-F]{128}$", text),
        .datetime => text.len > 10 and isDate(text[0..10]) and
            matches("^T" ++ time_pattern ++ "Z$", text[10..]),
        .date => isDate(text),
        .time => matches("^" ++ time_pattern ++ "$", text),
        .duration => isDuration(text),
    };
}

const time_pattern = "([01]\\d|2[0-3]):[0-5]\\d(:[0-5]\\d(\\.\\d+)?)?";

fn matches(comptime pattern: []const u8, text: []const u8) bool {
    const regex = comptime compile(pattern);
    return regex.isMatch(text);
}

fn isUrl(text: []const u8) bool {
    _ = std.Uri.parse(text) catch return false;
    return true;
}

fn isIpv4(text: []const u8) bool {
    const octet = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9][0-9]|[0-9])";
    return matches("^(" ++ octet ++ "\\.){3}" ++ octet ++ "$", text);
}

fn isIpv6(text: []const u8) bool {
    // std accepts a `%zone` suffix, which zod does not.
    if (std.mem.indexOfScalar(u8, text, '%') != null) return false;
    _ = std.Io.net.Ip6Address.parse(text, 0) catch return false;
    return true;
}

fn isCidr(text: []const u8, isAddress: fn ([]const u8) bool, comptime prefix_pattern: []const u8) bool {
    const slash = std.mem.lastIndexOfScalar(u8, text, '/') orelse return false;
    return isAddress(text[0..slash]) and matches(prefix_pattern, text[slash + 1 ..]);
}

fn isBase64Url(text: []const u8) bool {
    return matches("^[A-Za-z0-9_-]*$", text);
}

/// Three base64url parts whose header is a JSON object naming an `alg`, with
/// `typ`, if present, equal to "JWT".
fn isJwt(allocator: Allocator, text: []const u8) Allocator.Error!bool {
    var parts = std.mem.splitScalar(u8, text, '.');
    const header = parts.next().?;
    const payload = parts.next() orelse return false;
    const signature = parts.next() orelse return false;
    if (parts.next() != null) return false;
    if (header.len == 0 or !isBase64Url(header) or !isBase64Url(payload) or !isBase64Url(signature)) return false;

    const decoder = std.base64.url_safe_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(header) catch return false;
    const decoded = try allocator.alloc(u8, size);
    defer allocator.free(decoded);
    decoder.decode(decoded, header) catch return false;

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, decoded, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const algorithm = parsed.value.object.get("alg") orelse return false;
    if (algorithm != .string or algorithm.string.len == 0) return false;
    if (parsed.value.object.get("typ")) |kind| {
        if (kind != .string or !std.mem.eql(u8, kind.string, "JWT")) return false;
    }
    return true;
}

/// `YYYY-MM-DD` naming a real calendar day.
fn isDate(text: []const u8) bool {
    if (!matches("^\\d{4}-\\d{2}-\\d{2}$", text)) return false;
    const year = std.fmt.parseInt(u16, text[0..4], 10) catch unreachable;
    const month = std.fmt.parseInt(u8, text[5..7], 10) catch unreachable;
    const day = std.fmt.parseInt(u8, text[8..10], 10) catch unreachable;
    if (month < 1 or month > 12 or day < 1) return false;
    const leap = (year % 4 == 0 and year % 100 != 0) or year % 400 == 0;
    const days_in_month = [_]u8{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return day <= days_in_month[month - 1];
}

/// ISO 8601 durations as zod accepts them: `PnW`, or `PnYnMnDTnHnMnS` with
/// every part optional but at least one present, and a decimal only on seconds.
fn isDuration(text: []const u8) bool {
    if (text.len < 2 or text[0] != 'P') return false;
    const rest = text[1..];
    if (rest[rest.len - 1] == 'W') return isDigits(rest[0 .. rest.len - 1]);
    const t = std.mem.indexOfScalar(u8, rest, 'T');
    const date_part = rest[0 .. t orelse rest.len];
    if (!hasUnits(date_part, "YMD", false)) return false;
    if (t) |index| {
        const time_part = rest[index + 1 ..];
        return time_part.len > 0 and hasUnits(time_part, "HMS", true);
    }
    return date_part.len > 0;
}

/// `text` is a run of `<number><unit>` pairs with units in the order of
/// `units`, each at most once. Only the last unit may take a fraction.
fn hasUnits(text: []const u8, comptime units: []const u8, last_takes_fraction: bool) bool {
    var position: usize = 0;
    var next_unit: usize = 0;
    while (position < text.len) {
        const start = position;
        while (position < text.len and std.ascii.isDigit(text[position])) position += 1;
        if (position == start or position == text.len) return false;
        var fractional = false;
        if (text[position] == '.' or text[position] == ',') {
            position += 1;
            const fraction_start = position;
            while (position < text.len and std.ascii.isDigit(text[position])) position += 1;
            if (position == fraction_start or position == text.len) return false;
            fractional = true;
        }
        const unit = std.mem.indexOfScalarPos(u8, units, next_unit, text[position]) orelse return false;
        if (fractional and !(last_takes_fraction and unit == units.len - 1)) return false;
        next_unit = unit + 1;
        position += 1;
    }
    return true;
}

fn isDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |character| if (!std.ascii.isDigit(character)) return false;
    return true;
}

test "formats accept and reject like zod" {
    const allocator = std.testing.allocator;
    const Case = struct { Format, []const u8, bool };
    const cases = [_]Case{
        .{ .email, "ada.lovelace+zrpc@example.co.uk", true },
        .{ .email, ".ada@example.com", false },
        .{ .email, "ada..lovelace@example.com", false },
        .{ .uuid, "123e4567-e89b-12d3-a456-426614174000", true },
        .{ .uuid, "123e4567-e89b-92d3-a456-426614174000", false },
        .{ .ipv4, "192.168.0.255", true },
        .{ .ipv4, "192.168.0.256", false },
        .{ .ipv6, "2001:db8::1", true },
        .{ .ipv6, "fe80::1%eth0", false },
        .{ .cidrv4, "10.0.0.0/32", true },
        .{ .cidrv4, "10.0.0.0/33", false },
        .{ .base64, "aGVsbG8=", true },
        .{ .base64, "aGVsbG8", false },
        .{ .jwt, "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxIn0.c2ln", true },
        .{ .jwt, "eyJ0eXAiOiJKV1QifQ.eyJzdWIiOiIxIn0.c2ln", false }, // header has no alg
        .{ .date, "2024-02-29", true },
        .{ .date, "2023-02-29", false },
        .{ .datetime, "2024-02-29T23:59:59.123Z", true },
        .{ .datetime, "2024-02-29T23:59:59", false },
        .{ .time, "24:00", false },
        .{ .duration, "P1Y2M3DT4H5M6.5S", true },
        .{ .duration, "PT1H30M", true },
        .{ .duration, "P1W", true },
        .{ .duration, "P1.5Y", false },
        .{ .duration, "PT", false },
        .{ .hex, "c0ffee\n", false },
    };
    inline for (cases) |case| {
        const format, const text, const expected = case;
        if (expected != try check(format, allocator, text)) {
            std.debug.print("{s} \"{s}\" should be {}\n", .{ @tagName(format), text, expected });
            return error.TestUnexpectedResult;
        }
    }
}
