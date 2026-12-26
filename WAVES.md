# Bolt waves

This file is the plan for the next 60 waves. Waves `001` through `011` named the HTTP/1.1 library, the HTTP/2 boundary, HTTP/3, TCP TLS, the public client, QUIC 0-RTT with Retry and path migration, unary gRPC, server-streaming gRPC, the HTTPS client, and the HTTP/3 client. Server work through `011` is in `src/`. The public client (`006`), the HTTPS client (`010`), and the HTTP/3 client (`011`) are still open, and they start this list as `012` through `015`.

Do not restore `specs/`, `.specify/`, or a Spec Kit tree. Tests stay in Zig sources. A wave lands with `zig build test`. A change to parsing, I/O, buffering, or the connection loop also runs the benchmarks it touches. HTTPS, HTTP/2, HTTP/3, and a client API stay outside a speed claim until that wave has its own benchmark and conformance suite. A new flag defaults off. The HTTP/1.1 hot path stays allocation-free, lock-free, and copy-free on a warm connection. `ConnMeta` stays 64 bytes. New connection state goes in a side table.

Each wave is one shippable slice. Later waves wait on the depends line. A wave that is only docs or a measurement says so.

## Already in `src/`

- HTTP/1.1 on TCP, with keep-alive, pipelining, chunked bodies, `Expect: 100-continue`, and smuggling rejection.
- Cleartext HTTP/2 on the same port, HPACK with a 4096-byte dynamic table, and the same handler.
- Opt-in TLS 1.3 on TCP (`Limits.tls`). ALPN `h2` selects HTTP/2. Suites are AES-128-GCM and ChaCha20-Poly1305. X25519. ECDSA P-256. No resumption, no early data, no client certificates, no SNI selection.
- Opt-in HTTP/3 (`Limits.http3`). QUIC v1, QPACK with dynamic-table capacity 0, NewReno, one-shot 0-RTT when early keys were installed, Retry when `http3_retry` is true, and path migration after `PATH_RESPONSE`.
- Opt-in unary gRPC and server-streaming gRPC on HTTP/2 and HTTP/3. One request message. Up to 32 response messages. No client streaming, no bidirectional streaming, no compression.
- `resp.setStream` (up to 8 chunks), `resp.acceptWebSocket` (HTTP/1.1, unfragmented, payload cap 65535), `resp.html`, `resp.json`, `cache`, and `notModified`.
- `bolt.protobuf` singular fields. Packed lists are walked with `Reader`. Generated `encode` and `decode` are singular only.
- Listen address is IPv4.
- `bolt.Client.fetch` sends one request on HTTP/1.1, cleartext HTTP/2, HTTPS, or HTTP/3. The caller owns the response buffers. HTTPS and HTTP/3 need `Tls.cert_pem`.

## Rules for every wave

- Name the RFC the wave follows.
- Keep the public API small. A new type is exported from `src/root.zig` only when a caller needs it.
- Fail closed. An unsupported frame, method, or encoding is rejected before the handler runs.
- Leave `processBuffer` on the HTTP/1.1 path. HTTP/2, HTTP/3, TLS, gRPC, and WebSocket stay in their own modules.
- A warm claimed HTTP/1.1 workload does not take a new branch when the new flag is false.
- Docs for a wave name what the caller passes and what stays available.

---

## Clients

### 012 — Public HTTP/1.1 client

Done. `bolt.Client.fetch` sends one cleartext HTTP/1.1 request. The caller owns the wire, header, and body buffers. `h2c`, `https`, and `http3` fail before connect.

One request on cleartext HTTP/1.1. The caller owns the response body buffer.

- In: `bolt.Client`, `Protocol.http1`, host, port, method, target, optional headers, optional body. Status, headers, and body written into caller buffers.
- Out: redirects, cookies, a pool, concurrent requests, TLS, HTTP/2, HTTP/3.
- Depends: none.
- Gate: a GET against the example server returns `Hello, World!`. A body that does not fit the caller buffer is an error. `https` and `http3` fail before connect.
- Done when: `zig build test` covers the GET, a POST with a body, a 404, and the pre-connect refusals.

### 013 — Public cleartext HTTP/2 client

Done. `Protocol.h2c` sends the prior-knowledge preface and one stream on the same `Client.fetch` call.

The same `Client` call with `Protocol.h2c`. One stream. Prior-knowledge preface.

- In: one request and one response on a new connection. HPACK static table is enough for the first slice; the client may use the existing `h2load` codec internally.
- Out: multiplexed streams, server push, a public `h2load`.
- Depends: 012.
- Gate: `GET /plaintext` over prior-knowledge HTTP/2 returns `Hello, World!`.
- Done when: tests cover the preface, one GET, and a refused protocol that is not `h2c`.

### 014 — HTTPS client

Done. `Protocol.https` runs TLS 1.3 and matches `Tls.cert_pem` exactly. ALPN is only `http/1.1` or only `h2`. A missing certificate fails before connect.

Fills `Protocol.https`. TLS 1.3, exact certificate match against the PEM the caller passes.

- In: `Tls.cert_pem`. ALPN is only `http/1.1` or only `h2`, as the caller asked. Suites match the TCP TLS server.
- Out: system trust store, redirects, ticket cache, pool, client certificates, early data.
- Depends: 012 and 013.
- Gate: a matching PEM completes one HTTP/1.1 request and one HTTP/2 request. A mismatched PEM fails the handshake. A missing PEM fails before connect.
- Done when: tests cover both ALPN values, the mismatch, and the missing PEM. Cleartext `http1` and `h2c` stay unchanged.

### 015 — HTTP/3 client

Done. `Protocol.http3` sends one request after the QUIC handshake when `Tls.cert_pem` matches. A missing certificate fails before a UDP socket is opened.

Fills `Protocol.http3` on the same `Client` when `Tls.cert_pem` is set.

- In: one request after the QUIC handshake. Exact certificate match. UDP opens only after the certificate is present.
- Out: 0-RTT send, path migration, a shared handshake with the HTTPS client. `h3_test_client.zig` stays private.
- Depends: 012 and 014.
- Gate: `GET /plaintext` against a server with `http3 = true` returns `Hello, World!`. A missing certificate fails before a UDP socket is opened.
- Done when: tests cover the GET, the missing certificate, and a mismatched certificate.

### 016 — Client request headers and methods

Done. `Call.headers` is capped at 32. HTTP/1.1 sends the method and those headers. The handler sees `PUT` when the server allows extended methods.

The client from 012–015 sends caller headers and `PUT`, `DELETE`, `OPTIONS`, and `PATCH` when the caller asks.

- In: a header list capped at 32. Methods the server already accepts when `allow_extended_methods` is true.
- Out: automatic `Host` rewriting beyond the authority the caller passed, trailer fields.
- Depends: 012.
- Gate: a custom header round-trips. An extended method reaches a server that allows it.
- Done when: tests cover one extra header and one extended method on HTTP/1.1.

### 017 — Client deadline

A caller deadline closes the socket and returns a timeout error.

- In: `timeout_ms` on the request. `0` means wait until the peer closes or the response completes.
- Out: retry, hedging, a background timer thread.
- Depends: 012.
- Gate: a server that never answers returns the timeout. A response that arrives in time still succeeds.
- Done when: tests cover both outcomes on HTTP/1.1.

### 018 — Client connection reuse

A second request on the same `Client` reuses the open connection when the protocol allows it.

- In: HTTP/1.1 keep-alive and one HTTP/2 or HTTP/3 connection kept for the next call on that `Client`.
- Out: a pool of many hosts, idle eviction policy beyond closing on `Client` deinit, pipelining.
- Depends: 012, 013, 015.
- Gate: two sequential GETs on one `Client` use one TCP connection for HTTP/1.1.
- Done when: tests count accepts on the server and see one accept for two calls.

---

## Docs for shipped APIs

### 019 — Reference for TLS, stream, WebSocket, and gRPC messages

`docs/reference/` names the APIs that `src/` already exports and the current pages omit.

- In: `Limits.tls`, `tls_cert_pem`, `tls_key_pem`, `http3_retry`, `resp.setStream`, `resp.setGrpcMessages`, `resp.acceptWebSocket`.
- Out: new protocol code.
- Depends: none.
- Gate: each name appears on a reference page with the caller action and the result.
- Done when: the Limits, Response, and a short TLS page match `src/conn.zig` and `src/response.zig`.

### 020 — Guide for TLS, stream, WebSocket, and HTTP/3 retry

`docs/guide/protocols.md` shows how to turn on the shipped optional surface.

- In: `.tls = true`, `resp.setStream`, `resp.acceptWebSocket`, `.http3_retry = true`.
- Out: client samples. Those wait on 012–015.
- Depends: 019.
- Gate: each sample compiles against the current API.
- Done when: the guide pages match the README usage paragraph.

### 021 — Limits tables

Guide and reference Limits tables list every field on `Limits`.

- In: `tls`, `tls_cert_pem`, `tls_key_pem`, `http3_retry`, plus the fields already listed.
- Out: new `Limits` fields.
- Depends: 019.
- Gate: a reader can start TLS from the table alone.
- Done when: both Limits pages match `src/conn.zig`.

---

## Protobuf

### 022 — Repeated scalars

Generated `encode` and `decode` accept a repeated integer, bool, float, or double.

- In: a Zig slice field. Packed encoding on the wire for proto3 scalars. Caller-owned decode storage, or a cap the caller sets.
- Out: maps, oneof, proto2 required.
- Depends: none.
- Gate: a packed repeated `int32` round-trips. A list longer than the caller slice is `error.NoSpace`.
- Done when: tests cover packed and unpacked input for one repeated scalar.

### 023 — Repeated length-delimited fields

Generated codec accepts repeated `string`, `bytes`, and nested `message`.

- In: a slice of slices or a slice of structs. Decode aliases string and bytes to the input.
- Out: maps.
- Depends: 022.
- Gate: two strings and one nested message round-trip.
- Done when: tests cover those three kinds and an unknown field between them.

### 024 — Proto3 optional

A field marked optional keeps presence separate from the zero value.

- In: `?T` on the struct. Absent stays `null`. Present zero is encoded.
- Out: proto2 required, default values other than the Zig zero.
- Depends: none.
- Gate: `null` omits the field. `0` writes the field.
- Done when: tests cover both for one integer and one string.

### 025 — Oneof

One `oneof` group on a message. At most one member is set.

- In: a Zig union field named in `proto`. Encode writes the set member. Decode fills that member.
- Out: nested oneof, overlapping field numbers.
- Depends: none.
- Gate: setting one member clears the others on decode of a later member.
- Done when: tests cover two members and a message with no member set.

### 026 — Map fields

A `map<string, T>` or `map<int32, T>` as repeated entry messages.

- In: caller-owned entry slice. Decode fills that slice. Encode writes one entry message per item.
- Out: maps with message keys, automatic allocation of the map.
- Depends: 023.
- Gate: two string keys round-trip. A third entry past the caller slice is `error.NoSpace`.
- Done when: tests cover string keys and int32 keys.

### 027 — `.proto` reader

A build step reads a proto3 file and writes a Zig struct with a `proto` list.

- In: `syntax = "proto3"`, messages, singular and repeated fields, nested messages, optional, oneof, and map. Output is Zig source the handler imports.
- Out: `protoc`, gRPC service stubs, proto2, extensions, `Any`.
- Depends: 022 through 026.
- Gate: the Greeter `Hello` file in the guide produces a struct that round-trips `name`.
- Done when: `zig build test` compiles the generated struct and round-trips one message.

---

## gRPC

### 028 — Handler `grpc-status`

The handler may set any status from 0 through 16. A missing status stays 0.

- In: `grpc-status` as a response header, moved to trailers, same as today. Codes 0–16.
- Out: a new `Response` field, gRPC-Web.
- Depends: none.
- Gate: status 5 (`NOT_FOUND`) reaches the trailer. Status 17 is refused and the trailer is 13.
- Done when: tests cover 0, 5, and 17 on HTTP/2.

### 029 — `grpc-timeout`

A request whose `grpc-timeout` has already expired does not call the handler. Trailer status is 4 (`DEADLINE_EXCEEDED`).

- In: parse the gRPC timeout header (`H`, `M`, `S`, `m`, `u`, `n`). Compare with the time the request became complete.
- Out: cancelling a handler that is already running, a timer that interrupts the handler.
- Depends: 028.
- Gate: a timeout of `1n` with a delayed call skips the handler. A missing header still calls the handler.
- Done when: tests cover the expired case, a live timeout, and a malformed timeout (status 13).

### 030 — Client-streaming gRPC

Several request messages, one response message. The handler runs once after the client half-closes.

- In: decode a sequence of uncompressed length-prefixed messages into a caller-visible list, capped by count and `max_body_len`. HTTP/2 and HTTP/3.
- Out: calling the handler per message, compression, a public streaming client.
- Depends: 028.
- Gate: two request messages reach the handler as two payloads. A compressed flag is trailer 13. A 33rd message is trailer 8 or a reset, as the cap decides, and the handler does not run.
- Done when: tests cover HTTP/2 and HTTP/3, the compressed refusal, and unary calls unchanged.

### 031 — Bidirectional streaming gRPC

Several request messages and several response messages. The handler still returns once.

- In: the request list from 030, plus `setGrpcMessages` for the reply. HTTP/2 and HTTP/3.
- Out: interleaving handler execution with incoming messages, flow-control callbacks.
- Depends: 030.
- Gate: two request messages and two response messages complete with trailer 0.
- Done when: tests cover that exchange on HTTP/2 and HTTP/3. Unary and server-streaming stay unchanged.

### 032 — Unary gRPC client

`Client` sends one gRPC call and reads one response message plus trailers.

- In: path `/Service/Method`, request bytes, response buffer. `grpc-status` returned to the caller. Cleartext HTTP/2 first.
- Out: streaming RPCs, compression, a generated stub.
- Depends: 013 and 028.
- Gate: a call to the example server with `.grpc = true` returns the handler body and status 0.
- Done when: tests cover status 0, a handler status 5, and a missing `te: trailers` on a server that requires it.

### 033 — Server-streaming gRPC client

The client from 032 reads up to 32 response messages, then the trailer.

- In: a caller-owned list of message slices into the response buffer.
- Out: client streaming, bidirectional streaming.
- Depends: 032.
- Gate: two server messages arrive in order, then status 0.
- Done when: tests cover two messages and an empty stream.

### 034 — gRPC gzip for one message

A unary call may use `grpc-encoding: gzip` when a new `Limits` flag is on. Default off.

- In: decompress one request message, compress one response message. Identity stays the default.
- Out: streaming compression, deflate, a C zlib dependency. Use a Zig inflate/deflate that fits the existing buffer caps.
- Depends: 028.
- Gate: a gzip request reaches the handler as plain bytes. Identity calls stay unchanged. The flag off rejects gzip with trailer 13.
- Done when: tests cover flag on, flag off, and a corrupt gzip payload.

### 035 — gRPC over TLS

Unary and server-streaming gRPC on TLS HTTP/2, using the existing `Limits.tls` and `Limits.grpc`.

- In: ALPN `h2`, then the current gRPC path. No new `Limits` field.
- Out: gRPC on TLS HTTP/1.1, gRPC-Web.
- Depends: none. TLS and gRPC are already in `src/`.
- Gate: one unary call over TLS returns status 0. Cleartext gRPC stays unchanged.
- Done when: tests cover the TLS unary call and that `tls = false` still serves cleartext gRPC.

### 036 — gRPC client on TLS and HTTP/3

The clients from 032 and 033 run on HTTPS HTTP/2 and on HTTP/3.

- In: the same call shape. Certificate rules from 014 and 015.
- Out: streaming clients beyond server-streaming.
- Depends: 014, 015, 032, 033, 035.
- Gate: one unary call on TLS and one on HTTP/3 return status 0.
- Done when: tests cover both transports.

---

## TLS

### 037 — SNI

The TCP TLS handshake reads `server_name`. One certificate still serves every name. A name that is not a valid DNS host fails the handshake.

- In: parse the SNI extension. Store the name only for the life of the handshake.
- Out: multiple certificates. That is 040.
- Depends: none.
- Gate: a ClientHello with SNI completes. A ClientHello with a malformed SNI fails.
- Done when: tests cover both. HTTP/1.1 cleartext stays unchanged.

### 038 — TLS session tickets

TCP TLS issues and accepts a session ticket. Default off behind `Limits.tls_resumption`.

- In: TLS 1.3 NewSessionTicket, PSK resumption, one ticket key rotated on listen.
- Out: 0-RTT on TCP, ticket cache on the client. Client cache is 041.
- Depends: none.
- Gate: a second handshake with the ticket skips the certificate flight. Flag off ignores the ticket.
- Done when: tests cover resumption on, resumption off, and a ticket with a bad MAC.

### 039 — Client certificates

`Limits.tls_client_ca_pem` asks for a client certificate and checks it against that CA. Default empty, which keeps today's handshake.

- In: CertificateRequest, client Certificate and CertificateVerify, ECDSA P-256.
- Out: a client certificate callback, CRL, OCSP.
- Depends: none.
- Gate: a matching client certificate completes. A missing client certificate fails when the CA is set. An empty CA leaves the handshake as it is today.
- Done when: tests cover those three cases.

### 040 — Multiple certificates

`Limits` accepts more than one identity. SNI selects the certificate.

- In: up to 8 identities. Unknown SNI uses the first identity.
- Out: a certificate callback, on-disk reload.
- Depends: 037.
- Gate: two names present two certificates. An unknown name presents the first.
- Done when: tests cover both names and the fallback.

### 041 — HTTPS client resumption

The HTTPS client from 014 offers the ticket from 038 on the next handshake to the same host.

- In: one ticket stored on the `Client`.
- Out: a ticket file, sharing tickets across `Client` values.
- Depends: 014 and 038.
- Gate: the second handshake resumes. A `Client` with no ticket still does a full handshake.
- Done when: tests cover both.

### 042 — TLS 1.3 key update

The TCP TLS session answers `KeyUpdate` and may send one.

- In: RFC 8446 key update for the application traffic keys.
- Out: QUIC key update. That stays on the QUIC path.
- Depends: none.
- Gate: a KeyUpdate from the client is followed by application data that decrypts under the new keys.
- Done when: tests cover one update in each direction.

---

## Addressing

### 043 — IPv6 listen

`Server.init` accepts an IPv6 address. HTTP/3 binds UDP on that address.

- In: `sockaddr.in6` beside the current IPv4 path. `::1` serves the example handler.
- Out: dual-stack on one socket. That is 044.
- Depends: none.
- Gate: `GET /plaintext` on `[::1]` returns `Hello, World!`. IPv4 listen stays unchanged.
- Done when: tests cover IPv6 HTTP/1.1 and a bad IPv6 address.

### 044 — Dual stack

Address `::` with a new flag accepts IPv4-mapped connections when the OS allows it.

- In: `IPV6_V6ONLY` cleared when the flag is on. Default remains IPv6-only for an IPv6 bind, matching today's explicit address.
- Out: Happy Eyeballs on the client.
- Depends: 043.
- Gate: with the flag on, an IPv4 client reaches a `::` listener on Linux. With the flag off, that IPv4 client does not.
- Done when: tests cover both on a platform that supports the socket option. macOS records the same expectation or documents the OS refusal.

### 045 — Unix domain sockets

`Server.init` accepts a filesystem path and listens on `AF_UNIX`.

- In: HTTP/1.1 and cleartext HTTP/2 on that socket. HTTP/3 stays off, because QUIC needs UDP.
- Out: abstract Linux sockets, passing credentials.
- Depends: none.
- Gate: `GET /plaintext` over the Unix socket returns `Hello, World!`. `.http3 = true` with a Unix path fails before listen.
- Done when: tests cover the GET and the HTTP/3 refusal.

---

## HTTP features

### 046 — Request trailers

HTTP/1.1 chunked requests may carry trailers. The handler reads them after the body.

- In: trailer fields that RFC 9112 allows. Forbidden trailers reject the request.
- Out: HTTP/2 trailers. That is 053.
- Depends: none.
- Gate: a chunked POST with one allowed trailer reaches the handler. A trailer named `content-length` is 400.
- Done when: tests cover both.

### 047 — Response trailers

The handler may attach HTTP/1.1 trailers when the response is chunked.

- In: up to 8 trailer fields. Sent after the last chunk.
- Out: trailers on a response with `content-length`.
- Depends: none.
- Gate: a chunked response with one trailer is readable by a client that asked for trailers.
- Done when: tests cover the trailer bytes on the wire.

### 048 — Range

`Range: bytes=` on GET. One range. Status 206 and `content-range`.

- In: a helper that slices `resp.body` or sets 416 when the range is unsatisfiable. Multiple ranges stay 200 with the full body, unless a later wave adds multipart.
- Out: multipart byteranges, `If-Range`.
- Depends: none.
- Gate: `bytes=0-4` on `Hello, World!` returns `Hello`. `bytes=99-100` returns 416.
- Done when: tests cover 206, 416, and a request with no Range that still returns 200.

### 049 — Early Hints

The handler may send status 103 with `Link` headers, then the final response.

- In: HTTP/1.1 103 before the final status. HTTP/2 and HTTP/3 informational HEADERS.
- Out: 100-continue changes. That path already exists.
- Depends: none.
- Gate: a client that reads 103 then 200 sees both. A handler that never sends 103 is unchanged.
- Done when: tests cover HTTP/1.1 and HTTP/2.

### 050 — Server-sent events

A helper writes `text/event-stream` using `setStream`.

- In: `resp.sse` sets the content type and the chunk list. Each chunk is one event block the caller already formatted.
- Out: a new event loop, automatic retry ids, Last-Event-ID dispatch.
- Depends: none.
- Gate: two events arrive as two chunks with the event-stream content type.
- Done when: tests cover HTTP/1.1 chunked output and HTTP/2 DATA frames.

### 051 — WebSocket fragments

A fragmented client message is assembled up to the payload cap, then delivered once.

- In: continuation frames, FIN on the last fragment. Control frames still may not fragment.
- Out: payload cap changes. That is 052.
- Depends: none.
- Gate: two fragments deliver one payload. A control frame with FIN clear closes the connection.
- Done when: tests cover both. Unfragmented frames stay as they are.

### 052 — Larger WebSocket payloads

The payload cap rises from 65535 to `max_body_len`, using the 127-length form.

- In: 64-bit length, still capped by `max_body_len`. Masking rules stay.
- Out: payload past `max_body_len`.
- Depends: 051.
- Gate: a 65536-byte payload is delivered. A payload past `max_body_len` closes the connection.
- Done when: tests cover both lengths.

### 053 — HTTP/2 response trailers

Ordinary HTTP/2 responses may end with a trailing HEADERS block.

- In: the same trailer list as 047. gRPC trailers stay on the gRPC path.
- Out: HTTP/2 request trailers beyond what gRPC already reads.
- Depends: 047.
- Gate: a trailing HEADERS block carries one field. A second HEADERS block that is not trailers is a stream error.
- Done when: tests cover the trailer and the protocol error.

### 054 — WebSocket over HTTP/2

RFC 8441 extended CONNECT. Default off behind `Limits.websocket_h2`.

- In: `:protocol = websocket`, then the current WebSocket frame codec on that stream.
- Out: WebSocket over HTTP/3. That is 057.
- Depends: 051.
- Gate: a bootstrapped HTTP/2 WebSocket echoes one payload. Flag off refuses the extended CONNECT.
- Done when: tests cover flag on and flag off. HTTP/1.1 WebSocket stays unchanged.

---

## HTTP/3 and QUIC

### 055 — Dynamic QPACK decode

The HTTP/3 decoder stores a dynamic table up to a capacity the server advertises. Default capacity stays 0 until this wave's flag is on.

- In: RFC 9204 insert, duplicate, and indexed decode. Eviction at the advertised capacity.
- Out: encoder inserts. That is 056.
- Depends: none.
- Gate: a request that indexes a dynamic entry reaches the handler. Capacity 0 still rejects a dynamic reference.
- Done when: tests cover one insert, one eviction, and the capacity-0 refusal.

### 056 — Dynamic QPACK encode

Response encoding may insert into the peer dynamic table when the client advertised capacity.

- In: encoder stream instructions, blocked streams up to a small cap.
- Out: a Huffman encoder change. Huffman stays the shared RFC 7541 table.
- Depends: 055.
- Gate: a repeated response header is sent as a dynamic index on the second response.
- Done when: tests cover the insert and a client with capacity 0, which stays on the static table.

### 057 — WebSocket over HTTP/3

Extended CONNECT for WebSocket on HTTP/3. Default off, same flag family as 054 or a sibling flag.

- In: `:protocol = websocket` on HTTP/3, then the WebSocket frame codec on that stream.
- Out: WebTransport. That is 059.
- Depends: 051 and 054.
- Gate: one echo on HTTP/3. Flag off refuses the extended CONNECT.
- Done when: tests cover flag on and flag off.

### 058 — QUIC datagrams

RFC 9221 DATAGRAM frames. Default off behind `Limits.quic_datagram`.

- In: unreliable datagrams delivered to a caller callback, capped by `max_body_len`.
- Out: WebTransport datagrams. That waits on 059.
- Depends: none.
- Gate: one datagram reaches the callback. Flag off drops the frame and keeps the connection.
- Done when: tests cover flag on, flag off, and a datagram past the cap.

### 059 — WebTransport

A WebTransport session on HTTP/3. Default off.

- In: extended CONNECT, bidirectional and unidirectional streams, session close. Datagrams if 058 is on.
- Out: WebTransport over HTTP/2, a browser-facing JavaScript API.
- Depends: 057 and 058.
- Gate: one bidirectional stream echoes a payload. Flag off refuses the session.
- Done when: tests cover the echo and the refusal.

### 060 — HTTP/3 client 0-RTT

The HTTP/3 client from 015 may send one request in 0-RTT when it holds a ticket.

- In: one early request. The server path that already delivers 0-RTT once stays as it is.
- Out: 0-RTT on the HTTPS client, replay of a second early request.
- Depends: 015.
- Gate: a resumed client sends GET in 0-RTT and reads `Hello, World!`. A client with no ticket does a full handshake.
- Done when: tests cover both.

### 061 — HTTP/3 client path migration

The HTTP/3 client from 015 answers `PATH_CHALLENGE` after a local address change.

- In: `PATH_RESPONSE`, keep the connection.
- Out: active migration initiated by the client, multipath QUIC.
- Depends: 015.
- Gate: a challenge after the handshake is answered and the next request succeeds.
- Done when: tests cover the challenge and a mismatched response, which closes.

---

## Operations

### 062 — Graceful drain

`Server.drain` stops accepting, finishes in-flight requests, then returns from `run`.

- In: a drain deadline. After the deadline, remaining connections close.
- Out: connection migration to another process, SO_REUSEPORT handoff.
- Depends: none.
- Gate: a request that started before drain completes. A new connect after drain is refused.
- Done when: tests cover both. `stop` stays the immediate halt.

### 063 — Request deadline

`Limits.request_timeout_ms` closes a request that has not finished by the deadline. `0` keeps today's idle timeout only.

- In: one deadline from the first byte of the request.
- Out: per-route deadlines, cancelling a running handler.
- Depends: none.
- Gate: a handler that returns in time still answers. A request that stalls past the deadline is closed.
- Done when: tests cover both. Idle timeout stays independent.

### 064 — Access log callback

`Limits.access_log` is a function the worker calls after the response is written. Default null.

- In: method, target, status, and duration. The callback runs off the parse path, after the write.
- Out: a log file, a log format string, sampling.
- Depends: none.
- Gate: one request invokes the callback once with status 200. A null callback adds no call.
- Done when: tests cover both. The HTTP/1.1 benchmark handler does not set the callback.

### 065 — Counters

`Server.stats` exposes request count, reject count, and active connections. Default is still no scrape endpoint.

- In: atomic counters per worker, summed on read.
- Out: Prometheus text, histograms, a metrics port.
- Depends: none.
- Gate: one successful request increments the request count. One 400 increments the reject count.
- Done when: tests cover both. The hot path adds only the atomic increment after the response.

### 066 — Linux HTTP/1.1 rank

Run `zig build rank` on Linux and record the report. This wave is a measurement.

- In: the four HTTP/1.1 workloads, 256 connections, 5s warmup, 30s measured, 5 runs.
- Out: a README speed claim unless the ranking contract is met.
- Depends: none.
- Gate: the report names the platform, the members, and the command. macOS is not used.
- Done when: the Linux report is stored with the commit that produced it, or the wave records why a member was unavailable.

### 067 — Linux HTTP/2 rank

Run `zig build rank -- --protocol h2` on Linux. Measurement only.

- In: `h2-plaintext-keepalive` and `h2-plaintext-multiplex`.
- Out: a speed claim. HTTP/2 stays outside a claim until the ranking contract is amended.
- Depends: 066.
- Gate: the report prints rates, p50, p99, machine class, and the command.
- Done when: the Linux report is stored.

### 068 — Linux HTTP/3 rank

Run `zig build rank -- --protocol h3` on Linux. Measurement only.

- In: the existing HTTP/3 rank path, fixture certificates, port 18087.
- Out: a speed claim.
- Depends: 066.
- Gate: a sample counts only for status 200 and body `Hello, World!`.
- Done when: the Linux report is stored.

### 069 — TLS measurement

Add `zig build rank -- --protocol tls` as a measurement of TLS 1.3 HTTP/1.1 keep-alive. Default `zig build rank` stays the four cleartext HTTP/1.1 workloads.

- In: the fixture PEMs, one TLS connection reuse workload.
- Out: a speed claim, a change to the default rank set.
- Depends: 014.
- Gate: the command prints rates, p50, p99, and the command. Cleartext rank is unchanged.
- Done when: tests cover that default rank binds no TLS, and one Linux sample is stored.

### 070 — gRPC measurement

Add `zig build rank -- --protocol grpc` as a measurement of unary cleartext gRPC. Default rank stays unchanged and leaves `grpc` false.

- In: one keep-alive unary workload and one multiplexed unary workload.
- Out: a speed claim.
- Depends: none.
- Gate: a sample counts only for `grpc-status` 0 and the expected body.
- Done when: tests cover that default rank does not turn gRPC on, and one Linux sample is stored.

### 071 — Package 0.1.0

Cut `0.1.0` after the public client and the docs waves. The version bump is minor because the client is additive.

- In: `build.zig.zon` version, release notes as Markdown bullets, archives from the existing release workflow.
- Out: a major bump. A public API break still needs a major version and a migration note.
- Depends: 012, 013, 014, 015, 019, 020, 021.
- Gate: `zig build test` passes. The tag matches `.version`.
- Done when: the GitHub release lists the client, TLS docs, and the Limits tables.

---

## Order

Start with `012` through `015`. They finish the client that `006`, `010`, and `011` already named. `016` through `018` stay on that client. `019` through `021` can land beside the client, because they document APIs that already shipped.

Protobuf `022` through `027` do not wait on the client. gRPC `028` through `031` do not wait on the client either. gRPC clients `032`, `033`, and `036` wait on the matching transport client.

TLS `037` through `042` can start after `014` for the client ticket wave, and the server TLS waves can start immediately. Addressing `043` through `045` can start immediately. HTTP `046` through `054` can start immediately, except `053` waits on `047` and `054` waits on `051`. HTTP/3 `055` through `061` wait on each other as the depends lines say. Operations `062` through `065` can start immediately. Rank waves `066` through `070` need a Linux host. `071` waits on the client and the docs.

A wave that misses its gate does not start the waves that depend on it.
