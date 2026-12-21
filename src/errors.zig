//! tRPC-compatible error codes and the mapping between them, JSON-RPC numbers,
//! HTTP statuses and Zig error names.

const std = @import("std");
const Writer = std.Io.Writer;
const Stringify = std.json.Stringify;

pub const Code = enum {
    PARSE_ERROR,
    BAD_REQUEST,
    INTERNAL_SERVER_ERROR,
    NOT_IMPLEMENTED,
    BAD_GATEWAY,
    SERVICE_UNAVAILABLE,
    GATEWAY_TIMEOUT,
    UNAUTHORIZED,
    PAYMENT_REQUIRED,
    FORBIDDEN,
    NOT_FOUND,
    METHOD_NOT_SUPPORTED,
    TIMEOUT,
    CONFLICT,
    PRECONDITION_FAILED,
    PAYLOAD_TOO_LARGE,
    UNSUPPORTED_MEDIA_TYPE,
    UNPROCESSABLE_CONTENT,
    PRECONDITION_REQUIRED,
    TOO_MANY_REQUESTS,
    CLIENT_CLOSED_REQUEST,

    pub fn jsonRpcCode(code: Code) i32 {
        return switch (code) {
            .PARSE_ERROR => -32700,
            .BAD_REQUEST => -32600,
            .INTERNAL_SERVER_ERROR,
            .NOT_IMPLEMENTED,
            .BAD_GATEWAY,
            .SERVICE_UNAVAILABLE,
            .GATEWAY_TIMEOUT,
            => -32603,
            .UNAUTHORIZED => -32001,
            .PAYMENT_REQUIRED => -32002,
            .FORBIDDEN => -32003,
            .NOT_FOUND => -32004,
            .METHOD_NOT_SUPPORTED => -32005,
            .TIMEOUT => -32008,
            .CONFLICT => -32009,
            .PRECONDITION_FAILED => -32012,
            .PAYLOAD_TOO_LARGE => -32013,
            .UNSUPPORTED_MEDIA_TYPE => -32015,
            .UNPROCESSABLE_CONTENT => -32022,
            .PRECONDITION_REQUIRED => -32028,
            .TOO_MANY_REQUESTS => -32029,
            .CLIENT_CLOSED_REQUEST => -32099,
        };
    }

    pub fn httpStatus(code: Code) u16 {
        return switch (code) {
            .PARSE_ERROR, .BAD_REQUEST => 400,
            .INTERNAL_SERVER_ERROR => 500,
            .NOT_IMPLEMENTED => 501,
            .BAD_GATEWAY => 502,
            .SERVICE_UNAVAILABLE => 503,
            .GATEWAY_TIMEOUT => 504,
            .UNAUTHORIZED => 401,
            .PAYMENT_REQUIRED => 402,
            .FORBIDDEN => 403,
            .NOT_FOUND => 404,
            .METHOD_NOT_SUPPORTED => 405,
            .TIMEOUT => 408,
            .CONFLICT => 409,
            .PRECONDITION_FAILED => 412,
            .PAYLOAD_TOO_LARGE => 413,
            .UNSUPPORTED_MEDIA_TYPE => 415,
            .UNPROCESSABLE_CONTENT => 422,
            .PRECONDITION_REQUIRED => 428,
            .TOO_MANY_REQUESTS => 429,
            .CLIENT_CLOSED_REQUEST => 499,
        };
    }

    /// The Zig error for this code, e.g. `NOT_FOUND` -> `error.NotFound`.
    pub fn toError(code: Code) Error {
        return switch (code) {
            inline else => |tag| @field(Error, zigErrorName(@tagName(tag))),
        };
    }

    /// The code for a Zig error named like a code (`error.NotFound` -> `.NOT_FOUND`).
    pub fn fromErrorName(name: []const u8) ?Code {
        return codes_by_error_name.get(name);
    }
};

/// One Zig error per tRPC code. Resolvers and middleware may return these
/// directly; clients receive them back.
pub const Error = error{
    ParseError,
    BadRequest,
    InternalServerError,
    NotImplemented,
    BadGateway,
    ServiceUnavailable,
    GatewayTimeout,
    Unauthorized,
    PaymentRequired,
    Forbidden,
    NotFound,
    MethodNotSupported,
    Timeout,
    Conflict,
    PreconditionFailed,
    PayloadTooLarge,
    UnsupportedMediaType,
    UnprocessableContent,
    PreconditionRequired,
    TooManyRequests,
    ClientClosedRequest,
};

/// An error to be sent to the client.
pub const Failure = struct {
    code: Code,
    message: []const u8,

    /// Turns any Zig error a procedure returned into a failure. Errors named
    /// like a code keep that code; anything else is an internal error.
    pub fn fromError(err: anyerror) Failure {
        const name = @errorName(err);
        if (Code.fromErrorName(name)) |code| return .{ .code = code, .message = name };
        return .{ .code = .INTERNAL_SERVER_ERROR, .message = name };
    }
};

/// Writes `failure` in tRPC's error shape:
/// `{"message", "code", "data": {"code", "httpStatus", "path"}}`
pub fn writeShape(stringify: *Stringify, failure: Failure, path: ?[]const u8) Writer.Error!void {
    try stringify.beginObject();
    try stringify.objectField("message");
    try stringify.write(failure.message);
    try stringify.objectField("code");
    try stringify.write(failure.code.jsonRpcCode());
    try stringify.objectField("data");
    try stringify.beginObject();
    try stringify.objectField("code");
    try stringify.write(@tagName(failure.code));
    try stringify.objectField("httpStatus");
    try stringify.write(failure.code.httpStatus());
    if (path) |known| {
        try stringify.objectField("path");
        try stringify.write(known);
    }
    try stringify.endObject();
    try stringify.endObject();
}

fn zigErrorName(comptime code_name: []const u8) []const u8 {
    comptime {
        var name: []const u8 = "";
        var upper_next = true;
        for (code_name) |character| {
            if (character == '_') {
                upper_next = true;
            } else if (upper_next) {
                name = name ++ [_]u8{character};
                upper_next = false;
            } else {
                name = name ++ [_]u8{std.ascii.toLower(character)};
            }
        }
        return name;
    }
}

const codes_by_error_name = map: {
    @setEvalBranchQuota(10_000);
    const info = @typeInfo(Code).@"enum";
    var entries: [info.field_names.len]struct { []const u8, Code } = undefined;
    for (info.field_names, info.field_values, &entries) |name, value, *entry| {
        entry.* = .{ zigErrorName(name), @fromBackingInt(@intCast(value)) };
    }
    break :map std.StaticStringMap(Code).initComptime(entries);
};

test "zig error names map back to codes" {
    try std.testing.expectEqual(Code.NOT_FOUND, Code.fromErrorName("NotFound").?);
    try std.testing.expectEqual(error.TooManyRequests, Code.TOO_MANY_REQUESTS.toError());
    try std.testing.expectEqual(Code.INTERNAL_SERVER_ERROR, Failure.fromError(error.OutOfMemory).code);
}
