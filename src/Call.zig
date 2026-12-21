//! One procedure invocation. Resolvers and middleware receive it to allocate,
//! do I/O, read the request and fail with a message.

const std = @import("std");
const Allocator = std.mem.Allocator;

const errors = @import("errors.zig");
const Request = @import("Request.zig");
const EventSink = @import("subscription.zig").EventSink;

const Call = @This();

pub const Kind = enum { query, mutation, subscription };

/// Freed when the request finishes; everything a call allocates may live here.
allocator: Allocator,
io: std.Io,
request: *const Request,
path: []const u8,
kind: Kind,
/// The input as sent, before validation. `null` when absent.
raw_input: ?std.json.Value,
/// Set by `fail`; the message sent with the error.
failure: ?errors.Failure = null,
/// The encoded output of a query or mutation; `null` for void.
output: ?[]const u8 = null,
/// Where a subscription writes its events.
events: ?*EventSink = null,
/// The parsed input, stored before the middleware chain runs. Its type is the
/// procedure's `Input`; only that procedure writes and reads it.
input: ?*const anyopaque = null,
/// The first error raised in the middleware chain, set by `raise`. The
/// procedure returns it as its exact `Error` set.
raised: ?anyerror = null,
/// Set once the resolver has returned successfully.
resolved: bool = false,

/// Fails the call with `code` and a formatted message:
///
///     return call.fail(.NOT_FOUND, "no user with id {d}", .{id});
pub fn fail(call: *Call, code: errors.Code, comptime format: []const u8, arguments: anytype) errors.Error {
    const message = std.fmt.allocPrint(call.allocator, format, arguments) catch format;
    // Keep the first failure, matching `raise`: it is the one the call returns.
    if (call.failure == null) call.failure = .{ .code = code, .message = message };
    return code.toError();
}

/// Whether middleware or the resolver later in the chain has failed. Middleware
/// checks it after `next` returns when it must react, e.g. to roll back.
pub fn failed(call: *const Call) bool {
    return call.raised != null;
}

/// Records an error from the middleware chain, keeping the first one.
pub fn raise(call: *Call, err: anyerror) void {
    if (call.raised == null) call.raised = err;
}

/// What gets sent when the call returned `err`.
pub fn failureFor(call: *const Call, err: anyerror) errors.Failure {
    return call.failure orelse errors.Failure.fromError(err);
}
