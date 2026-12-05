# Implementation Plan: Cleartext HTTP/2 Server

**Branch**: `003-http2-server` | **Date**: 2026-12-04 | **Spec**: [spec.md](./spec.md)

**Input**: Feature specification from `/specs/003-http2-server/spec.md`

## Summary

Serve RFC 9113 HTTP/2 on the existing TCP listener when the client opens with the connection preface. The handler from `001-fast-http-library` stays the only callback: one synchronous call per well-formed stream, slices valid until it returns. HTTP/1.1 connections never enter this code. TLS and HTTP/3 stay refused or unimplemented. Decisions are in [research.md](./research.md).

## Technical Context

**Language/Version**: Zig 0.16.0, `minimum_zig_version` in `build.zig.zon`.

**Primary Dependencies**: Zig standard library only. Header compression is implemented in this tree. No C HPACK library.

**Storage**: N/A. One HTTP/2 connection holds a fixed stream table, a fixed header arena, and a 4,096-byte dynamic table. Body bytes for the stream being assembled use the worker's existing body buffer.

**Testing**: `zig build test` for preface, framing, HPACK, flow control, and loopback acceptance. `zig build rank` re-run for the four HTTP/1.1 workloads. HTTP/2 measurements are a separate documented command, not a new lead claim. See [quickstart.md](./quickstart.md).

**Target Platform**: Linux x86_64 or aarch64 for the HTTP/1.1 non-regression claim. macOS must pass the same HTTP/2 acceptance scenarios. Other targets use the `poll` backend.

**Project Type**: Library. The ranking harness gains a measurement mode. It does not gain a new comparison member in this wave.

**Performance Goals**: No new "fastest" claim. SC-305: the four HTTP/1.1 workloads still meet `001` lead and p99 rules. The warm HTTP/1.1 request path does not call HTTP/2 code. HTTP/2 itself must serve the quickstart retrieval correctly; throughput targets wait until a comparison set exists.

**Constraints**: Header limit 8,192. Body limit 1,048,576. Idle limit 60 seconds. Concurrent streams default 128. Incoming frame size stays 16,384. Must not grow the HTTP/1.1 connection metadata. Must not put a vtable or an HTTP/2 branch inside the HTTP/1.1 parse loop.

**Scale/Scope**: Prior-knowledge cleartext only (`PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n`). One listener. Same methods as HTTP/1.1. Server push is not implemented.

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

Gates are taken from `.specify/memory/constitution.md` v1.0.0.

| Gate | Plan condition | Result |
|------|----------------|--------|
| I. Speed is a measured claim | This wave does not call HTTP/2 fastest. [contracts/measurement.md](./contracts/measurement.md) names workloads and the command, and forbids a lead claim without a comparison set. HTTP/1.1 claims stay on `zig build rank`. | Pass |
| II. Protocol correctness | [contracts/framing.md](./contracts/framing.md) maps refusal rules to RFC 9113 and RFC 7541. Unsupported surface (TLS, upgrade, push) fails closed. | Pass |
| III. Hot path does no extra work | Classification happens once, on the first bytes. After that, an HTTP/1.1 connection stays in the existing loop. HTTP/2 state sits on its own object, not in the HTTP/1.1 connection metadata. Warm HTTP/2 requests reuse the connection's table and arena. | Pass |
| IV. Conformance and benchmarks gate changes | New behavior lands with `zig build test` cases that fail first. Landing this wave includes a before/after `zig build rank` on the four HTTP/1.1 workloads. | Pass |
| V. Complexity must win a benchmark | No SIMD HPACK, no new I/O backend, no C library. A larger flow-control window is specified because the 65,535-byte default cannot carry the published body limit without a stall, not as a speed experiment. | Pass |
| Performance standards | Zig only. Linux ranks HTTP/1.1. macOS must pass acceptance. This workload is outside the speed claim until its own comparison set exists, and it must not slow the claim. | Pass |
| Development workflow | Spec, then this plan. Tasks and implementation are later commands. | Pass |

**Post-design re-check**: Passed. Phase 1 keeps a single handler, puts HTTP/2 beside the HTTP/1.1 loop, and adds `Version.http_2` with a migration note. No TCP TLS stack and no QUIC code are pulled in.

## Project Structure

### Documentation (this feature)

```text
specs/003-http2-server/
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
├── contracts/
│   ├── handler-mapping.md
│   ├── framing.md
│   └── measurement.md
└── tasks.md
```

### Source Code (repository root)

```text
src/
├── transport.zig        # existing preface detector and 9-byte frame header
├── hpack.zig            # static table, Huffman, dynamic table
├── h2.zig               # connection loop, streams, flow control, response frames
├── conn.zig             # unchanged HTTP/1.1 loop; Version gains http_2
├── server.zig           # first-bytes dispatch into the HTTP/1.1 slab or the HTTP/2 slab
├── conformance.zig      # HTTP/2 acceptance cases next to the existing suite
└── rank.zig             # optional HTTP/2 measurement mode; default report stays HTTP/1.1
```

**Structure Decision**: HTTP/2 is two new modules (`hpack.zig`, `h2.zig`) plus a one-time dispatch in the worker when a connection is first readable. `parse.zig` and the HTTP/1.1 `processBuffer` path stay as they are. `transport.zig` from feature 002 remains the preface and frame-header codec.

## Complexity Tracking

No constitution violation needs an exception. `Version.http_2` is a source-breaking addition for exhaustive switches. The package version in `build.zig.zon` is still `0.0.0`. The change ships with the migration note in [contracts/handler-mapping.md](./contracts/handler-mapping.md). A MAJOR bump is due when the first numbered release cuts, because no release has shipped the old enum.

## Public API

- `parse.Version` gains `http_2`. Handlers that switch on `req.version` add that arm. Handlers that ignore `version` keep compiling.
- `Limits` gains `max_concurrent_streams: u32 = 128`. Existing `.{}` literals stay valid.
- `Server.init` is unchanged. Cleartext HTTP/2 is always available on the TCP listener. There is no second server type.
- `Request` and `Response` fields are unchanged. `:authority` is visible through `req.header("host")`. Pseudo-headers are not copied into `req.headers`.

## Dispatch

1. The worker accepts a TCP connection as it does today.
2. The first read is classified with `transport.detectProtocolPreface`.
3. `.http_1_x` attaches the socket to the existing connection slab and calls the existing loop. Later reads on that socket do not classify again.
4. `.http_2_preface` moves the bytes and the socket onto an `H2Conn` from a per-worker freelist and runs `h2` until the connection closes.
5. `.tls_client_hello` closes the socket. No handler runs.
6. `.incomplete` keeps the socket in a small unclassified holding slot until the preface is decided or `idle_timeout_ms` fires.

`ConnMeta` stays the HTTP/1.1 record it is now. `H2Conn` is a different slab: stream table, 64 KiB header arena, 4,096-byte HPACK dynamic table, read buffer of 16,384 + 9 bytes.

## Streams and memory

- Stream identifiers from the client must be odd and increasing. Even identifiers and data on stream 0 are connection errors (`PROTOCOL_ERROR`).
- At most `max_concurrent_streams` streams are open. One more is `REFUSED_STREAM` or a connection error if the peer violates the setting. Default advertised `SETTINGS_MAX_CONCURRENT_STREAMS` is 128.
- Header bytes for streams that are open but not yet in the handler live in the connection's 64 KiB arena. A header block that fits the 8,192 limit but does not fit the remaining arena refuses that stream (`ENHANCE_YOUR_CALM`) and leaves other streams up.
- Only the stream selected to run next receives a data window. Other streams are held at window 0 so their bodies cannot allocate. The selected stream's body is written into the worker body buffer, capped at `max_body_len`.
- The handler runs on the worker thread, one call at a time per connection, which is already one call at a time per worker. After it returns, the response is framed from `resp.status`, `resp` headers, and `resp.body`.
- `Connection` and `Transfer-Encoding` are not written on the wire. A chunked body set by the handler is sent as `DATA` frames of the decoded bytes. `Content-Length` is written when the body length is known, which it is for this handler model.
- `resp.close` sends `GOAWAY` after the current responses flush, then closes.

## Settings advertised

| Setting | Value |
| --- | --- |
| `HEADER_TABLE_SIZE` | 4,096 |
| `ENABLE_PUSH` | 0 |
| `MAX_CONCURRENT_STREAMS` | `Limits.max_concurrent_streams` |
| `INITIAL_WINDOW_SIZE` | 65,535 |
| `MAX_FRAME_SIZE` | 16,384 |
| `MAX_HEADER_LIST_SIZE` | `Limits.max_head_len` |

After the local settings are sent, the connection window is raised so one selected body of `max_body_len` can move without a round trip. Stream windows stay at the default until a stream is selected, then that stream's window is raised to the body limit. Peer settings that set `MAX_FRAME_SIZE` below 16,384 are a connection error. We do not raise our own receive size if the peer asks to send larger frames; an oversized frame is `FRAME_SIZE_ERROR`.

## Out of scope for implementation

- HTTP/1.1 `Upgrade: h2c`
- TLS and ALPN `h2`
- Server push (`PUSH_PROMISE` from a client is `PROTOCOL_ERROR`)
- `PRIORITY` scheduling (frames are ignored, per RFC 9113 §5.3 being deprecated)
- Trailer delivery to the handler (trailers are consumed)
- WebSocket and extended CONNECT (`:protocol` is a stream error)
- `:scheme` other than `http`
