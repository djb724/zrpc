//! Transports that serve a router: `http` for tRPC clients, `rpc` for JSON-RPC 2.0 streams.

pub const http = @import("adapters/http.zig");
pub const rpc = @import("adapters/rpc.zig");
