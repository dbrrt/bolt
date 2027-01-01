# Changelog

All notable changes to this project are documented in this file.

## [Unreleased]

### Changed

- `Server.listen` returns `error.Unsupported` when `websocket_h2`, `tls_resumption`, or `qpack_capacity` is set. These limits had no effect before.
- CI runs the tests on Linux and macOS, and compiles the ReleaseFast build.

### Fixed

- HTTP/3 retransmits. A lost datagram, in the handshake or after it, no longer times the request out. The server acknowledges packets, detects loss, probes on a timer, and keeps to a congestion window (RFC 9002). The HTTP/3 client acknowledges packets and repeats what went unanswered.
- A request that arrives twice on HTTP/3 runs the handler once.
- An HTTP/3 reply is split into datagrams of at most 1,200 bytes. It was one datagram of up to 8 KiB.
- The HTTP/3 server sends HANDSHAKE_DONE, and keeps its control and QPACK streams open. It closed them with the first reply, which RFC 9114 makes a connection error.
- The docs no longer say that cleartext requests are answered on a TLS port, or that `idle_timeout_ms` closes an idle keep-alive connection.

## [0.0.4] - 2026-12-27

### Added

- The public client sends one request on HTTP/1.1, cleartext HTTP/2, HTTPS, or HTTP/3. The caller owns the response buffers. HTTPS and HTTP/3 need `Tls.cert_pem`. Use `var client`, then `client.deinit()` when you are done.
- `Client.fetch` takes `timeout_ms`. `0` waits until the response completes. A passed deadline closes the socket and returns `error.Timeout`.
- A second `fetch` on the same `Client` reuses the open connection when the host, port, and protocol match.
- Unary gRPC on `Client`: `.grpc = true` frames one request message and reads `grpc-status` from the trailers. Cleartext HTTP/2 and HTTPS with `.alpn = .h2` are covered.
- `bolt.protobuf` generated `encode` and `decode` accept repeated fields, proto3 `optional`, one `oneof`, and `map` entries. Decode storage stays caller-owned. A list past that storage is `error.NoSpace`.
- `proto_gen.writeZig` reads a proto3 file and writes a Zig struct with a `proto` list.
- The handler may set `grpc-status` from 0 through 16. A missing status stays 0. Status 17 becomes 13.
- A `grpc-timeout` that has already expired skips the handler and returns trailer 4. A malformed timeout returns 13.
- Client-streaming and bidirectional gRPC: the handler sees `req.grpc_messages`. Up to 32 request messages. HTTP/2 and HTTP/3.
- `.grpc_gzip = true` accepts `grpc-encoding: gzip` on one message. Default off. Identity stays the default.
- TCP TLS reads `server_name`. One certificate still serves every name. A name that is not a valid DNS host fails the handshake.
- The TCP TLS session answers `KeyUpdate` and may send one.
- `Server.init` accepts an IPv6 address. `.dual_stack = true` on a `::` bind also accepts IPv4-mapped connections.
- `Server.init` accepts a filesystem path and listens on a Unix socket. `.http3 = true` with that path fails before listen.
- HTTP/1.1 chunked requests may carry trailers. A trailer named `content-length`, `transfer-encoding`, or `host` is 400. The handler reads `req.trailers`.
- `resp.setTrailer` adds up to 8 trailers on a chunked HTTP/1.1 response, and a trailing HEADERS block on HTTP/2.
- `resp.applyRange` answers one `Range: bytes=` slice with 206, or 416 when the range is unsatisfiable.
- `resp.earlyHints` sends status 103 with a `Link` header, then the final response.
- `resp.sse` writes `text/event-stream` using `setStream`.
- WebSocket accepts fragmented client messages and the 127-length form, still capped at 1 MiB.
- `Server.quic_alpn` offers extra ALPNs beside `h3`. `quic_app` handles a connection whose ALPN is not `h3`. `quic_close` runs when that connection leaves the table.
- Docs add a TLS reference page, Limits fields for TLS, HTTP/3 retry, gRPC, dual stack, and the new response helpers.

### Changed

- A second uncompressed gRPC request message reaches the handler. Unary calls stay one message in `req.body`.
- HTTP/2 and HTTP/3 deliver response bodies larger than the write buffer. A slow reader still receives the rest.

### Fixed

- macOS re-arms the kqueue write filter after `EV_ONESHOT` so a large body is not cut off.
- `bolt-bench` ReleaseFast compiles the HTTP/3 load worker against the current client call.

## [0.0.3] - 2026-12-12

### Added

- `bolt.App` runs middleware, then the router.
- `.tls = true` serves TLS 1.3 on TCP. ALPN `h2` selects HTTP/2.
- `resp.html`, `resp.json`, `resp.cache`, and `resp.notModified` write the response.
- `resp.setStream` sends the body in chunks.
- `resp.setGrpcMessages` sends an ordered list and one trailer.
- `resp.acceptWebSocket` completes an HTTP/1.1 upgrade.
- `http3_retry` answers the first Initial with Retry.
- A 0-RTT packet is delivered once after the handshake.
- A new path waits for `PATH_RESPONSE`.

## [0.0.2] - 2026-12-11

First release. Zig 0.16.0.

- HTTP/1.1 and HTTP/2 answer on the port you bind.
- HTTP/3 answers when you bring a certificate.
- A unary gRPC call answers when you turn it on.
- A route takes a parameter or a trailing wildcard.
