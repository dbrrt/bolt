# Research: Fast HTTP Library

Phase 0 resolves every technical unknown for [spec.md](./spec.md). The compiler inspected is the installed Zig 0.16.0 standard library.

## Decision: Pin Zig 0.16.0

**Rationale**: The constitution requires the compiler version pinned in `build.zig.zon`. 0.16.0 is the compiler installed here. Its standard library exposes `std.os.linux.IoUring` (including `accept_multishot`, `recv`, and `send`) and `posix.Kevent` / `kqueue`. Public Zig HTTP rankings already mention 0.17.x revisions of some rivals. Those revisions are not members until this pin moves and they can be built.

**Alternatives considered**: Tracking Zig master. Rejected because a ranking that only builds on an unpinned compiler is not reproducible. Jumping to 0.17 without that compiler installed. Rejected because the plan would describe APIs that were not checked.

## Decision: Do not serve through `std.http.Server` or `std.Io`

**Rationale**: `std.http.Server` is a connection helper over `std.Io.Reader` and `std.Io.Writer`. `std.Io` dispatches through a vtable. On macOS, `std.Io.Evented` is Dispatch, not kqueue. The constitution requires a native macOS path and forbids a hot-path abstraction that has not beaten the direct form. `std.http.Server` also collapses invalid heads into a single error, which is a poor fit for the distinct rejection rules in the spec. http.zig's own documentation treats `std.http.Server` as the slow, well-behaved-client path.

**Alternatives considered**: `std.Io.Evented` (`Uring` on Linux, `Dispatch` on macOS). Rejected for the vtable and because macOS would not be kqueue. Wrapping `std.http.Server` in a thread pool. Rejected because the parser and the write path would still be the general-purpose ones, and a published critique of that server is that it assumes well-behaved clients.

## Decision: Three internal I/O backends, one public server

**Rationale**:

- `io_poll.zig` uses `std.posix.poll`, `read`, `write`, and `accept`. It is the simplest correct loop. Tests use it so a failure is a protocol failure rather than a ring failure. It is the baseline the other backends must beat.
- `io_linux.zig` uses `std.os.linux.IoUring` directly: one ring per worker, `recv` into the connection buffer, `send` of the response bytes, `accept_multishot` when the kernel accepts it and single `accept` otherwise. No `SQPOLL` and no provided-buffer pool in this design.
- `io_macos.zig` uses `kqueue` and `kevent` from the Zig 0.16 POSIX layer, with `read` and `write`. This is the native secondary-platform path the constitution names.

`SO_REUSEPORT` lets each worker bind the same port and accept without a shared lock. The handler is a plain function called on the worker thread. A slow handler stalls only that worker.

**Gate**: On Linux, `io_uring` must beat `poll` on reused-connection plaintext before a ranking report may list `io_uring` as the Bolt backend. On macOS, `kqueue` must beat `poll` on the same workload before it replaces `poll` for `zig build test` there. Until a backend wins, that platform runs `poll`. Losing the gate means deleting the unused backend, not keeping both.

**Alternatives considered**: One backend everywhere. Rejected because a poll loop is not the Linux ceiling, and Dispatch would ignore the constitution's kqueue requirement. `SQPOLL` and registered buffers. Rejected until a later benchmark cites them against this simpler ring.

## Decision: Scalar in-place parser, owned by this library

**Rationale**: The request head is scanned in the receive buffer. Slices for method, target, and header values point into that buffer and live until the handler returns. The scanner rejects obsolete line folding, NUL bytes, and a head that exceeds 8,192 bytes. Chunked bodies are decoded by a small state machine in the same module. `std.http.HeadParser` already vector-scans for the header terminator, but it does not implement the smuggling rules and would be a second parser to keep honest. A scalar scanner is the simple form. A SIMD terminator scan is allowed only after it beats this scanner on the plaintext workload.

**Alternatives considered**: llhttp or picohttpparser. Rejected because they are C dependencies, and the constitution allows C only after pure Zig loses a measured workload. `std.http.HeadParser` plus a separate validator. Rejected as two passes over the same bytes with no measurement.

## Decision: Buffers are per worker and per connection, never per request

**Rationale**: Each connection owns a reused 8,192-byte receive buffer (the header limit). If the body fits in what is already buffered, the handler sees a slice of it. If it does not, the worker copies it into that worker's single 1,048,576-byte body buffer. The handler is synchronous, so one body buffer per worker is enough. Connection structs live on a worker freelist; growing the freelist happens when the live count exceeds capacity, not on the warm request path. Plaintext responses are one prebuilt byte string sent as-is. The short-document workload formats into a reused per-connection write buffer on every request, so it cannot collapse into the plaintext path.

**Alternatives considered**: A 1 MiB buffer per connection. Rejected because the claimed workloads have empty or tiny bodies, and the memory would cap connection count. Allocating the body with `Allocator` per request. Rejected by the hot-path rule. Arena reset per request. Rejected because a reset that frees and reallocates is still work the plaintext workload does not need.

## Decision: Comparison set includes Zig peers plus C, C++, Rust, and Fastify equivalents

**Rationale**: Public Zig server rankings through late 2025 and the current bench tables put http.zig (pure Zig, no dependencies) and zap (C core) at the top of simple text responses. `std.http.Server` is the library a service author already has. To keep the claim honest outside the Zig ecosystem, the set also includes in-tree C (`bench/c/server.c`) and C++ (`bench/cpp/server.cpp`) servers using one non-blocking event loop per core, plus Rust (`axum` on `tokio` in `bench/rust/`) and Fastify (`bench/fastify/server.mjs`). The `std.http.Server` member must run one worker per core and many connections. A single-connection `std` demo is not a member; published discussion of those rankings showed that setup under-counts the standard library. dusty and zzz appear on some boards. They join the set only if a revision builds with Zig 0.16.0 and can serve all four workloads. A library that does not build is not a member. The report lists it as unavailable and does not treat the omission as a win.

**Alternatives considered**: Vendoring external Zig rivals inside this repository. Rejected because their licenses and build pins should stay in the harness checkout, not in Bolt's module graph. Ranking only against `std.http.Server` or only against Zig libraries. Rejected because the user requires Bolt to beat the C and C++ equivalents as well.

## Decision: The ranking client is in-tree

**Rationale**: `zig build rank` starts each member, runs the four workloads, and prints one report. The client is a small Zig load generator in the harness so a third party does not need wrk, h2load, or a container. It records completed responses, p50, and p99. The procedure is five runs, median, 256 connections, 5 seconds warmup, 30 seconds measured. Pipeline depth is 1 for the reused-connection workloads and 8 for the pipelined workloads. An external wrk cross-check is allowed as a note in the report. It does not replace the in-tree numbers.

**Alternatives considered**: wrk as the only client. Rejected because the published command would depend on an unpackaged tool. A closed-loop TechEmpower harness. Rejected as more machinery than the four workloads need.

## Decision: Honor `Expect: 100-continue` only for that exact token

**Rationale**: The spec allows either granting the pause or rejecting it. Granting the exact token `100-continue`, when a body is expected, matches what those clients wait for: one `HTTP/1.1 100 Continue` response, then the body, then the real response. Any other expectation value is `417` and the connection closes. The body is never parsed as the next request.

**Alternatives considered**: Always answering `417`. Rejected because clients that wait for `100` would stall until the idle timeout, which fails the "grant or reject" scenario in a way that looks like a hang. Ignoring `Expect`. Rejected because the body bytes would be ambiguous.

## Decision: HTTP/1.0 is one response and a close

**Rationale**: The spec allows a single answer followed by a close, or a rejection. Answering is the behavior existing clients still use. The connection is not reused. HTTP/2 prefaces and any version other than 1.0 or 1.1 are rejected and the connection closes.

**Alternatives considered**: Rejecting all HTTP/1.0. Rejected as a needless break with no speed benefit. Half-supporting HTTP/2. Rejected by scope.
