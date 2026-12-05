# Research: Cleartext HTTP/2 Server

Phase 0 resolves the technical unknowns in [plan.md](./plan.md). The compiler inspected is Zig 0.16.0. Feature 002 already classifies the connection preface and codecs the 9-byte frame header in `src/transport.zig`. The HTTP/1.1 loop rejects that preface in `src/conformance.zig`.

## Decision: Prior knowledge only

**Rationale**: The listener is cleartext TCP. RFC 9113 §3.4 is a preface check in front of the existing accept path. §3.1 upgrade and §3.3 TLS ALPN need either an HTTP/1.1 upgrade dance or a TLS stack. The constitution lists HTTPS as its own workload. A TLS client hello is already classified and stays a hard close.

**Alternatives considered**: `Upgrade: h2c` on HTTP/1.1. Rejected because it threads HTTP/2 setup through the HTTP/1.1 parser this wave is required to leave alone. ALPN `h2`. Rejected until the TCP TLS wave named in [spec.md](./spec.md).

## Decision: Separate connection object, one classification

**Rationale**: `ConnMeta` is a 64-byte HTTP/1.1 record. Folding stream tables into it would slow every claimed request. The worker classifies the first read with `detectProtocolPreface` and then calls either the existing loop or `h2`. `processBuffer` grows no HTTP/2 branch, so a warm HTTP/1.1 request does not test a protocol flag.

**Alternatives considered**: A per-read tag on the HTTP/1.1 connection. Rejected because that branch sits on the claimed hot path and would need a benchmark to justify it. A vtable `Protocol` on the socket. Rejected by Principle III; the direct call is the simple form.

## Decision: HPACK in Zig, fixed tables

**Rationale**: RFC 7541 is required for a conforming peer (`curl --http2-prior-knowledge`, browsers are out of scope until TLS). `std` has no HPACK. A C library is allowed only after pure Zig loses a claimed workload, and HTTP/2 is not yet a claim. The dynamic table is 4,096 bytes reserved on `H2Conn`, matching the default `SETTINGS_HEADER_TABLE_SIZE`. Huffman decoding is included; refusing Huffman is not conforming.

**Alternatives considered**: Static table only. Rejected because peers use the dynamic table immediately. nghttp2 or ls-hpack. Rejected as a C dependency with no measurement that Zig cannot meet.

## Decision: One handler at a time, credit only the selected stream

**Rationale**: `Request` slices are borrowed until the handler returns, and the handler is a plain function on the worker thread. Running two streams' handlers at once needs another body buffer or a lock. Advertising a large window on every stream would store up to `max_body_len` per stream. The connection grants the body window to the stream about to run, and parks the others at window 0. Header blocks for parked streams sit in a 64 KiB arena reserved with the connection. That is enough for many small requests and for one 8,192-byte block. A block that fits the header limit and misses the arena refuses that stream only.

**Alternatives considered**: Concurrent handlers per stream. Rejected; it changes the handler contract. Preallocating 128 × 8 KiB header buffers and 128 × 1 MiB body buffers per connection. Rejected; 16,384 connections could not carry that. `MAX_CONCURRENT_STREAMS = 1`. Rejected because user story 4 requires three in-flight streams. Their headers fit the arena; their bodies wait for credit.

## Decision: Keep the receive frame size at 16,384

**Rationale**: RFC 9113 default `SETTINGS_MAX_FRAME_SIZE` is 16,384. Advertising that value means the read buffer is bounded when the connection is created. Raising it is an optimization that has not beaten this size. A peer frame larger than 16,384 is `FRAME_SIZE_ERROR`.

**Alternatives considered**: Honor a peer `MAX_FRAME_SIZE` up to 16,777,215. Rejected because the buffer would be sized from untrusted settings or would reallocate on the connection.

## Decision: Raise the connection window, leave idle stream windows alone

**Rationale**: The protocol default window is 65,535 bytes. The published body limit is 1,048,576. A selected stream must be able to deliver that body. After local `SETTINGS`, the connection sends a `WINDOW_UPDATE` that lifts the connection window to the body limit, and lifts the selected stream the same way. This is what makes FR-316 possible, not a latency experiment. Idle streams stay at the default until selected, then get a `WINDOW_UPDATE`.

**Alternatives considered**: Leave every window at 65,535 and round-trip. Rejected because a legal body of the published limit would stall many times and the handler would see a short read unless we loop. The handler contract is a complete body.

## Decision: Tests are Zig, curl is optional

**Rationale**: Principle IV requires `zig build test` to be deterministic and self-contained. Conformance drives `h2` over `transport.BufferTransport` and over a loopback socket. `curl --http2-prior-knowledge` is a manual check in [quickstart.md](./quickstart.md) when the operator has curl. It is not a build dependency.

**Alternatives considered**: Shelling out to curl or h2spec from `zig build test`. Rejected because those binaries are not pinned and are absent on the ranking image we control.

## Decision: HTTP/2 numbers are a measurement mode

**Rationale**: Principle I forbids a speed claim without a workload, hardware, competitors, and a command. This wave has no comparison set. `rank.zig` can print an HTTP/2 measurement when asked. The default `zig build rank` report stays the four HTTP/1.1 workloads. Shipping the feature includes a before/after of that report so SC-305 is evidence, not a hope.

**Alternatives considered**: Adding nghttp2 or a Go server to the ranking harness now. Rejected; building and pinning them is a later claim, and this wave's gate is non-regression of HTTP/1.1.
