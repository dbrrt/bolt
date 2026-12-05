# Implementation Plan: Client API

**Branch**: `006-client-api` | **Date**: 2026-12-05 | **Spec**: [spec.md](./spec.md)

**Input**: Feature specification from `/specs/006-client-api/spec.md`

## Summary

Export a small client that sends one request at a time. HTTP/1.1 is the default. Cleartext prior-knowledge HTTP/2 is opt-in. The caller provides the response buffer and a deadline. HTTPS and HTTP/3 return an error before connect. Redirects and cookies are not handled. Decisions are in [research.md](./research.md).

## Technical Context

**Language/Version**: Zig 0.16.0, pinned in `build.zig.zon`.

**Primary Dependencies**: The existing parser, HPACK encoder, and HTTP/2 frame codec. No new C library. No `std.http.Client`.

**Storage**: N/A. The caller owns the response buffer. The connection holds one read scratch and one write scratch, reused across sequential requests. A warm keep-alive request does not allocate.

**Testing**: `zig build test` against the in-process server. See [quickstart.md](./quickstart.md).

**Target Platform**: Linux and macOS. Socket creation uses the existing Darwin rule: no `SOCK.CLOEXEC` at create time; set `FD_CLOEXEC` and `O_NONBLOCK` with `fcntl`.

**Project Type**: Library. A public client beside the server. Not a command-line program.

**Performance Goals**: No client speed claim. SC-606: the HTTP/1.1 server ranking is unchanged. This wave does not add a ranked client workload.

**Constraints**: One request at a time per connection. Header limit 8,192. Body limit 1,048,576, or lower if the caller says so. No redirect following. No cookie jar. No pool. IPv4 only. HTTPS and HTTP/3 are refused.

**Scale/Scope**: HTTP/1.1 and cleartext HTTP/2. Sequential reuse when the response allows it.

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

Gates are taken from `.specify/memory/constitution.md` v1.0.0.

| Gate | Plan condition | Result |
|------|----------------|--------|
| I. Speed is a measured claim | No client ranking is added. [contracts/client.md](./contracts/client.md) does not use "fastest" or a lead line. The HTTP/1.1 server claim stays on `zig build rank`. | Pass |
| II. Protocol correctness | The client rejects a short body, a bad HTTP/2 preface response, and an over-limit header block. It does not invent a status. | Pass |
| III. Hot path does no extra work | The server accept path is unchanged. The client copies the body once, into the caller buffer. Warm reuse does not allocate. | Pass |
| IV. Conformance and benchmarks gate changes | The retrievals and refusal cases land as `zig build test`. The HTTP/1.1 ranking is re-run because the server binary is rebuilt with the client in the library. | Pass |
| V. Complexity must win a benchmark | No pool, no concurrent streams, no redirect policy. The bench client stays private. | Pass |
| Performance standards | Core code is Zig. A C HTTP client is not introduced. Linux ranks the existing server claim. macOS must pass the client tests. | Pass |
| Development workflow | Spec, then this plan. Tasks and implementation follow. Does not wait on HTTP/3 or TCP TLS. | Pass |

**Post-design re-check**: Passed. New public surface is the client named in the contract. `h2load` is not documented as that client. Server handler signature is unchanged.

## Project Structure

### Documentation (this feature)

```text
specs/006-client-api/
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
├── contracts/
│   └── client.md
└── tasks.md             # later, /speckit-tasks
```

### Source Code (repository root)

```text
src/
├── client.zig           # public request API
├── root.zig             # exports client
└── h2load.zig           # unchanged, still not a documented public client
```

**Structure Decision**: `client.zig` speaks HTTP/1.1 with the existing request writer rules and speaks cleartext HTTP/2 with the existing frame and HPACK helpers. It does not import the benchmark harness. Tests live next to the client, same as the other suites.

## Public API

One obvious call. Names in the contract, not a second builder framework:

```zig
pub const Protocol = enum { http1, h2c, https, http3 };

pub const Request = struct {
    method: []const u8,
    target: []const u8,
    headers: []const Header,
    body: []const u8,
};

pub fn request(
    gpa: std.mem.Allocator,
    io: std.Io,
    address: std.Io.net.Ip4Address,
    protocol: Protocol,
    req: Request,
    body_buf: []u8,
    deadline_ms: u32,
) error{ ProtocolUnavailable, Connect, Timeout, Closed, TooLarge, Protocol }!Response;
```

`Protocol.https` and `Protocol.http3` return `error.ProtocolUnavailable` before `socket`. `Protocol.http1` is what callers use when they do not care. A connection object, separate from the one-shot call, supports sequential reuse:

```zig
pub fn connect(...) !*Conn;
pub fn requestOn(conn: *Conn, ...) !Response;
pub fn close(conn: *Conn) void;
```

`Conn.request` fails with `error.Busy` if a request is already running, and `error.Closed` if the previous response forbade reuse and the caller did not reconnect.

`Response` holds status, a header slice valid until the next request or `close`, and `body` as a sub-slice of `body_buf`.

Exact signatures may move a word during tasks. The contract is the behavior, not the parameter order.

## Behavior

HTTP/1.1 writes one request and reads one response. It rejects ambiguous framing the server would reject if the peer were this library. A `Connection: close` response marks the connection closed. A content-length past `body_buf.len` or past the caller limit is `error.TooLarge`.

Cleartext HTTP/2 writes the preface, empty settings, and one request with end-of-stream. It acknowledges settings and applies window updates the same way the bench client does, enough to finish one request and a sequential second request. It does not open eight streams.

Redirect status codes are returned as `Response.status`. No second request is written. `Set-Cookie` is a header on the response and is not stored.

The deadline is a monotonic deadline on the call. Poll uses the remaining time. On expiry the socket is closed and the call returns `error.Timeout`.

## Waves around this one

[HTTP/3](../004-http3-quic/plan.md) and [TCP TLS](../005-tcp-tls/plan.md) are not clients. When those exist, a later change can fill in `https` and `http3` on this same API. This plan does not stub a handshake.

[QUIC extensions](../007-quic-extensions/plan.md) are server behavior.

## Complexity

No new dependency. No pool. No C client.
