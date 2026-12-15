# zrpc — core processes for a Zig port of tRPC

## Context
The repo is a blank slate: `src/root.zig` is an empty module and `src/main.zig` (out of scope; user sketch only) shows the intended API: `Router.init(struct { listUsers: Procedure(.{ input, context, query }) ... })` and `router.createZrpcClient()`. The goal is to identify and order the core subsystems needed to make a tRPC-equivalent work in pure Zig 0.16, plus a zod-like validation layer.

Decisions taken:
- **Wire format is tRPC HTTP-compatible** — a TypeScript `@trpc/client` must be able to call a Zig server.
- **Transport-agnostic core** + a thin `std.http.Server` adapter.
- **v1 covers query, mutation, and subscription** (subscriptions over SSE, matching tRPC v11's `httpSubscriptionLink`, so no WebSocket is needed).

The TypeScript "type inference across the wire" maps onto Zig **comptime**: router shape, procedure input/output types, and the client's call surface are all derived at compile time from one router type.

## Core processes (in build order)

### 1. Validation schemas (zod equivalent) — `src/schema/`
- Comptime schema constructors: `string(.{ .min, .max })`, `int(i64, .{...})`, `float`, `boolean`, `literal`, `enum`, `optional`, `nullable`, `array(item)`, `object(struct { ... })`, `union`, `default`, `refine(fn)`.
- Every schema is a type exposing `pub const Output = T` and `pub fn parse(allocator, value: std.json.Value, *Issues) !Output`.
- `Issues` collects `{ path: []PathSegment, code, message }` (zod-style issue list) rather than failing on first error.
- Output types are inferred: `object(struct { name: string(.{}) })` yields `struct { name: []const u8 }`.
- This is the foundation for input/output parsing in every later step.

### 2. Error model — `src/errors.zig`
- `ZrpcError` codes matching tRPC: `PARSE_ERROR, BAD_REQUEST, UNAUTHORIZED, FORBIDDEN, NOT_FOUND, METHOD_NOT_SUPPORTED, TIMEOUT, CONFLICT, PRECONDITION_FAILED, PAYLOAD_TOO_LARGE, UNPROCESSABLE_CONTENT, TOO_MANY_REQUESTS, CLIENT_CLOSED_REQUEST, INTERNAL_SERVER_ERROR, ...`
- Tables: code → JSON-RPC number (e.g. `-32600`) and code → HTTP status.
- Resolvers return a Zig error union plus an optional error-detail payload (message, cause, validation issues) since Zig errors carry no data; use a per-call `Diagnostics` out-param in the procedure context.
- Error formatter hook (tRPC `errorFormatter`) to shape `error.data`.

### 3. Procedure definition — `src/procedure.zig`
- `Procedure(.{ .kind = .query | .mutation | .subscription, .input = Schema, .output = Schema (optional), .middleware = .{...}, .resolve = fn })`.
- Resolver signature: `fn (context: *Context, input: Input.Output) !Output` (query/mutation) or `fn (context, input, emitter: *Emitter(Output)) !void` (subscription).
- Comptime validation of the definition (resolver signature matches schemas/kind) with clear `@compileError` messages.

### 4. Context + middleware pipeline — `src/middleware.zig`
- User supplies `createContext(request: *const RequestInfo, allocator) !Context` (tRPC `createContext`).
- Middleware = comptime list of `fn (context: *InContext, next: Next) !Result` where middleware can extend/replace the context type (e.g. `authed` turns `?User` into `User`). Context type flows through the chain at comptime.
- Reusable "procedure builders" (`publicProcedure`, `protectedProcedure`) = a base config with middleware pre-applied.

### 5. Router — `src/router.zig`
- `Router.init(struct { ... })` accepts procedures and nested routers as fields.
- Comptime flattening to dotted paths (`users.list`, `users.create`), building a `std.StaticStringMap` from path → type-erased handler `fn (*CallState) anyerror!void`.
- Merging routers (tRPC `mergeRouters`) is just nested struct composition.
- Exposes comptime metadata used by the client (path enum, input/output types per path).

### 6. Request resolution (transport-agnostic core) — `src/resolve.zig`, `src/wire.zig`
The heart of the server; takes an abstract request, returns an abstract response:
1. Parse path from URL (`/trpc/users.list` or batch `/trpc/a,b`).
2. Determine call type from method: GET → query, POST → mutation; reject mismatches with `METHOD_NOT_SUPPORTED`.
3. Batching: `?batch=1` → paths split by `,`, inputs as `{"0": ..., "1": ...}` from `?input=` (GET, URL-encoded JSON) or body (POST).
4. For each call: lookup → create context → run middleware → validate input (step 1) → resolve → validate output → serialize.
5. Envelope: success `{"result":{"data":<json>}}`, failure `{"error":{"message","code":<jsonrpc>,"data":{"code","httpStatus","path"}}}`; batch = JSON array; overall HTTP status per tRPC rules (single status or 207 for mixed batch).
- Memory: per-request `ArenaAllocator`; resolvers allocate freely into it.
- Serialization via `std.json` (`Stringify` for output, `parseFromSlice` into `std.json.Value` for input). No superjson transformer in v1.

### 7. Subscriptions over SSE — `src/subscription.zig`
- GET request with `Accept: text/event-stream` to a subscription path (tRPC v11 `httpSubscriptionLink` format; confirm exact event framing — `connected`, `data:` lines, `id:` for tracked events, `lastEventId` input, ping/`serialized-error`/`return` events — against tRPC source at implementation time).
- `Emitter(T)`: resolver calls `emitter.emit(value)`; each value is output-validated, JSON-serialized, and written as an SSE frame. Abstract `EventSink` interface so the core stays transport-agnostic.
- Cancellation: client disconnect surfaces as `emitter.emit` returning `error.Canceled`, so resolvers' loops end naturally; uses `std.Io` cancellation in 0.16.
- Keep-alive pings on an interval.

### 8. HTTP adapter — `src/adapters/http.zig`
- Wraps `std.http.Server` (Zig 0.16 `std.Io` based): accept loop, build `RequestInfo` (method, path, query, headers, body), call the core, write status/headers/body; streaming response for SSE.
- CORS hook and configurable base path (`/trpc`). Concurrency per connection via `std.Io` (async/concurrent tasks).

### 9. Typed Zig client — `src/client.zig`
- `Client(AppRouter)` built from router comptime metadata: `client.query(.@"users.list", input)`, `client.mutate(...)`, `client.subscribe(...)` returning an iterator of events. Input/output types fully derived from the router — the Zig analogue of tRPC's type inference.
- Link abstraction (`httpLink`, later `httpBatchLink`) over `std.http.Client`; decodes envelopes and maps errors back to `ZrpcError` + detail.
- Also a server-side caller (`router.createCaller(context)`) for in-process calls/tests, bypassing HTTP.

### 10. Public surface — `src/root.zig`
Re-exports only: `schema` (as `z`-like namespace), `Procedure`, `Router`, `ZrpcError`, `Client`, `adapters.http`.

## Files
- `src/schema/*.zig`, `src/errors.zig`, `src/procedure.zig`, `src/middleware.zig`, `src/router.zig`, `src/resolve.zig`, `src/wire.zig`, `src/subscription.zig`, `src/adapters/http.zig`, `src/client.zig`
- `src/root.zig` — re-exports
- `examples/` — ephemeral server + TS interop check (delete when no longer useful)

## Verification
- `zig build test` after each step; tests focus on real control flow only (per `docs/TESTING.md`): schema issue collection/paths, middleware context narrowing + short-circuit, batch parsing/envelopes, error-code → status mapping, SSE framing, cancellation.
- In-process: `createCaller` round-trips against a sample router.
- End-to-end: run an example server from `examples/`, hit it with `curl` (GET query, POST mutation, batch, `curl -N` SSE subscription).
- Interop: a tiny ephemeral Node script using `@trpc/client` (`httpBatchLink` + `httpSubscriptionLink`) against the Zig server to confirm wire compatibility.
- Zig client against the same server.

## Status (2026-12-15)
Implemented: steps 1–10. Run `zig test src/root.zig` (16 tests, including an end-to-end HTTP client/server test). `zig build test` currently fails only because `src/main.zig` is an unfinished sketch.

Checked against the real `@trpc/client` 11.36: `httpLink`, `httpBatchLink` (mixed 207 batches), error shapes, and `httpSubscriptionLink` with tracked ids and `last-event-id` resume.

Not yet done:
- SSE keep-alive pings (off by default in tRPC too)
- error formatter hook (the error shape is fixed; validation issues are sent as `data.issues`)
- batching in the Zig client (one request per call today)
- `application/jsonl` batch streaming, `multipart/form-data` and octet-stream inputs
