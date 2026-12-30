# Bolt waves

This file is the plan for waves `017` through `066`. Waves `001` through `016` named the HTTP/1.1 library, HTTP/2, HTTP/3, TCP TLS, the public client, QUIC 0-RTT with Retry and path migration, unary gRPC, server-streaming gRPC, the HTTPS client, the HTTP/3 client, and client headers. That work is in `src/`. Most of waves `017` through `056` are in `src/` and covered by `zig build test`. TLS tickets, client certificates, multiple certificates, HTTPS client resumption, WebSocket over HTTP/2, the server-streaming and HTTP/3 gRPC clients, and the QPACK dynamic table on a live HTTP/3 connection still need their full gates. Waves `064` and `065` collect them. Waves `057` through `066` are the current batch. They make what shipped dependable before `0.1.0`.

Do not restore `specs/`, `.specify/`, or a Spec Kit tree. Tests stay in Zig sources. A wave lands with `zig build test`. A change to parsing, I/O, buffering, or the connection loop also runs the benchmarks it touches. HTTPS, HTTP/2, HTTP/3, and a client API stay outside a speed claim until that wave has its own benchmark and conformance suite. A new flag defaults off. The HTTP/1.1 hot path stays allocation-free, lock-free, and copy-free on a warm connection. `ConnMeta` stays 64 bytes. New connection state goes in a side table.

Each wave is one shippable slice. Later waves wait on the depends line. A wave that is only docs or a measurement says so.

## Already in `src/`

- HTTP/1.1 on TCP, with keep-alive, pipelining, chunked bodies, `Expect: 100-continue`, and smuggling rejection.
- Cleartext HTTP/2 on the same port, HPACK with a 4096-byte dynamic table, and the same handler.
- Opt-in TLS 1.3 on TCP (`Limits.tls`). ALPN `h2` selects HTTP/2. Suites are AES-128-GCM and ChaCha20-Poly1305. X25519. ECDSA P-256. `server_name` is read, and `KeyUpdate` is answered. One certificate, sent without its chain. No resumption, no early data, no client certificates, no SNI selection.
- Opt-in HTTP/3 (`Limits.http3`). QUIC v1, QPACK with dynamic-table capacity 0, loss recovery with a NewReno window, one-shot 0-RTT when early keys were installed, Retry when `http3_retry` is true, and path migration after `PATH_RESPONSE`.
- Opt-in gRPC on HTTP/2 and HTTP/3: unary, server-streaming, client-streaming, and bidirectional. Up to 32 messages each way, and the handler runs once. `grpc_gzip` accepts gzip on one message.
- `resp.setStream` (up to 8 chunks), `resp.acceptWebSocket` (HTTP/1.1, fragmented messages, payload cap 1 MiB), `resp.html`, `resp.json`, `cache`, and `notModified`.
- `bolt.protobuf` singular, repeated, optional, oneof, and map fields, and a proto3 reader that writes Zig structs.
- Listen address is IPv4, IPv6 with optional dual stack, or a Unix socket path.
- `bolt.Client.fetch` sends one request on HTTP/1.1, cleartext HTTP/2, HTTPS, or HTTP/3. The caller owns the response buffers. HTTPS and HTTP/3 need `Tls.cert_pem`. `Call.headers` is capped at 32.

## Rules for every wave

- Name the RFC the wave follows.
- Keep the public API small. A new type is exported from `src/root.zig` only when a caller needs it.
- Fail closed. An unsupported frame, method, or encoding is rejected before the handler runs.
- Leave `processBuffer` on the HTTP/1.1 path. HTTP/2, HTTP/3, TLS, gRPC, and WebSocket stay in their own modules.
- A warm claimed HTTP/1.1 workload does not take a new branch when the new flag is false.
- Docs for a wave name what the caller passes and what stays available.

---

## Clients

### 017 — Client deadline

A caller deadline closes the socket and returns a timeout error. RFC 9110 does not define a client timer; the deadline is local.

- In: `timeout_ms` on the request. `0` means wait until the peer closes or the response completes.
- Out: retry, hedging, a background timer thread.
- Depends: 012.
- Gate: a server that never answers returns the timeout. A response that arrives in time still succeeds.
- Done when: tests cover both outcomes on HTTP/1.1.

### 018 — Client connection reuse

A second request on the same `Client` reuses the open connection when the protocol allows it. HTTP/1.1 keep-alive follows RFC 9112.

- In: HTTP/1.1 keep-alive and one HTTP/2 or HTTP/3 connection kept for the next call on that `Client`.
- Out: a pool of many hosts, idle eviction policy beyond closing on `Client.deinit`, pipelining.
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
- Out: client samples beyond the client guide.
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

Generated `encode` and `decode` accept a repeated integer, bool, float, or double. Wire format is proto3.

- In: a Zig slice field. Packed encoding on the wire for proto3 scalars. Caller-owned decode storage.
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

The TCP TLS handshake reads `server_name`. One certificate still serves every name. A name that is not a valid DNS host fails the handshake. RFC 6066.

- In: parse the SNI extension. Store the name only for the life of the handshake.
- Out: multiple certificates. That is 040.
- Depends: none.
- Gate: a ClientHello with SNI completes. A ClientHello with a malformed SNI fails.
- Done when: tests cover both. HTTP/1.1 cleartext stays unchanged.

### 038 — TLS session tickets

TCP TLS issues and accepts a session ticket. Default off behind `Limits.tls_resumption`. RFC 8446.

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

The TCP TLS session answers `KeyUpdate` and may send one. RFC 8446.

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

HTTP/1.1 chunked requests may carry trailers. The handler reads them after the body. RFC 9112.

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

`Range: bytes=` on GET. One range. Status 206 and `content-range`. RFC 9110.

- In: a helper that slices `resp.body` or sets 416 when the range is unsatisfiable. Multiple ranges stay 200 with the full body, unless a later wave adds multipart.
- Out: multipart byteranges, `If-Range`.
- Depends: none.
- Gate: `bytes=0-4` on `Hello, World!` returns `Hello`. `bytes=99-100` returns 416.
- Done when: tests cover 206, 416, and a request with no Range that still returns 200.

### 049 — Early Hints

The handler may send status 103 with `Link` headers, then the final response. RFC 8297.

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

A fragmented client message is assembled up to the payload cap, then delivered once. RFC 6455.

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

Ordinary HTTP/2 responses may end with a trailing HEADERS block. RFC 9113.

- In: the same trailer list as 047. gRPC trailers stay on the gRPC path.
- Out: HTTP/2 request trailers beyond what gRPC already reads.
- Depends: 047.
- Gate: a trailing HEADERS block carries one field. A second HEADERS block that is not trailers is a stream error.
- Done when: tests cover the trailer and the protocol error.

### 054 — WebSocket over HTTP/2

RFC 8441 extended CONNECT. Default off behind `Limits.websocket_h2`.

- In: `:protocol = websocket`, then the current WebSocket frame codec on that stream.
- Out: WebSocket over HTTP/3. That stays later.
- Depends: 051.
- Gate: a bootstrapped HTTP/2 WebSocket echoes one payload. Flag off refuses the extended CONNECT.
- Done when: tests cover flag on and flag off. HTTP/1.1 WebSocket stays unchanged.

---

## HTTP/3 and QUIC

### 055 — Dynamic QPACK decode

The HTTP/3 decoder stores a dynamic table up to a capacity the server advertises. Default capacity stays 0 until this wave's flag is on. RFC 9204.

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

---

## Hardening

### 057 — CI and honest flags

A pull request runs the conformance suite, and a limit nothing implements fails instead of being ignored.

- In: `zig build test` on Linux and macOS in CI, a ReleaseFast build, `error.Unsupported` from `listen` for `websocket_h2`, `tls_resumption`, and a nonzero `qpack_capacity`, and docs that match the server.
- Out: implementing those three limits. That is 064 and 065.
- Depends: none.
- Gate: a failing test fails CI. Each unimplemented limit fails before bind.
- Done when: CI is green on both platforms and tests cover the three limits and cleartext on a TLS port.

### 058 — Connection limits

An idle TCP connection is closed, and an HTTP/2 client cannot reset streams without bound. RFC 9112 and RFC 9113.

- In: `idle_timeout_ms` on a silent connection and on an idle keep-alive connection, on io_uring, kqueue, and poll. A cap on client RST_STREAM frames, answered with GOAWAY `ENHANCE_YOUR_CALM`.
- Out: per-address limits, a request deadline.
- Depends: 057.
- Gate: with a 1 s limit both idle connections close on time. A reset flood gets GOAWAY. The claimed HTTP/1.1 workloads do not regress.
- Done when: tests cover both idle cases on every backend the platform has, and the reset cap.

### 059 — QUIC loss recovery

A lost datagram is retransmitted. RFC 9002. In `src/`: acknowledgements, loss detection, probe timeouts, retransmission, and the congestion window on the server, and acknowledgement and repetition on the client. Still open: a response body larger than the reply buffer, which also needs the peer's flow-control limits.

- In: sent-packet tracking, ACK processing, loss detection, probe timeouts, retransmission of CRYPTO and STREAM data, and the congestion window, on the server and on the HTTP/3 client.
- Out: CUBIC, BBR, pacing, ECN.
- Depends: 057.
- Gate: a request completes when any single datagram of the exchange is dropped, in either direction.
- Done when: tests drop each datagram in turn through a relay, and a body larger than the window completes under loss.

### 060 — Real certificates

A certificate issued by a CA works on TCP TLS and on HTTP/3. RFC 8446 and RFC 5280.

- In: the whole PEM chain in the Certificate message, a leaf signed with ECDSA SHA-384, and client verification against CA roots with a host name check. `Tls.cert_pem` keeps pinning one certificate.
- Out: RSA server keys, CRL, OCSP, reload from disk.
- Depends: 057.
- Gate: a leaf with an intermediate verifies in `openssl s_client` and in `bolt.Client`. A wrong host name and an unknown root fail.
- Done when: tests cover the chain, SHA-384, both refusals, and the pinned certificate, on TLS and HTTP/3.

### 061 — Graceful drain

`stop` can finish the requests in progress. RFC 9113 and RFC 9114 GOAWAY.

- In: a drain deadline. Listeners close first, HTTP/1.1 answers with `connection: close`, HTTP/2 and HTTP/3 send GOAWAY, and what is left at the deadline is closed.
- Out: signal handling, passing sockets to a new process.
- Depends: 058.
- Gate: under load, every request the server accepted before `stop` gets its whole response.
- Done when: tests cover each protocol and the deadline.

### 062 — Handler context and hooks

A handler reaches application state without a global.

- In: an optional context pointer and the peer address on the request, an access log hook, and per-worker counters. The `Handler` signature stays.
- Out: a metrics format, tracing, a new handler signature.
- Depends: 057.
- Gate: a handler reads its state from the request. With nothing set, the claimed HTTP/1.1 workloads do not regress.
- Done when: tests cover the context through `App` on every protocol, the peer address, and one log call per request.

### 063 — Streaming bodies

A handler produces a response as the socket drains and reads a request body as it arrives.

- In: a pull callback for the response and an incremental reader for the request, on HTTP/1.1, HTTP/2, and HTTP/3, under each protocol's flow control. State lives in a side table.
- Out: running the handler on another thread, interleaved bidirectional gRPC.
- Depends: 059, 061, and 062.
- Gate: a 1 GB response and a 1 GB upload complete with constant memory. A client that leaves midway releases the producer.
- Done when: tests cover both directions, a slow reader, and a disconnect on each protocol.

### 064 — TLS sessions and identities

The TLS waves that did not land: 038, 039, 040, and 041.

- In: session tickets, client certificates, several identities selected by SNI, and client resumption, as those waves describe. `tls_resumption` leaves `Limits.hasUnsupported`.
- Out: 0-RTT on TCP.
- Depends: 060.
- Gate: the gates of 038 through 041.
- Done when: the tests those waves name pass.

### 065 — Unfinished protocol waves

054, the HTTP/3 side of 055 and 056, 033, and 036.

- In: WebSocket over HTTP/2, the QPACK dynamic table on the HTTP/3 connection, and the server-streaming, TLS, and HTTP/3 gRPC clients. `Limits.hasUnsupported` is removed once it is empty.
- Out: WebSocket over HTTP/3.
- Depends: 059, 063, and 064.
- Gate: the gates of those waves, through a live connection and not only the codec.
- Done when: the tests those waves name pass and every `Limits` field changes what the server does.

### 066 — Fuzzing, Linux numbers, and 0.1.0

The parsers survive hostile input, and the published numbers come from the ranking platform.

- In: fuzz targets for HTTP/1.1, HPACK, QPACK, HTTP/2 frames, QUIC packets, TLS records, WebSocket, and protobuf. Linux requests per second, p50, and p99 with the commands that reproduce them. Package `0.1.0`.
- Out: new protocol code.
- Depends: 057 through 065.
- Gate: a timed fuzz run of each target finds no crash. The README names the Linux hardware and the command.
- Done when: the targets run in CI on a short budget and `0.1.0` is tagged.

---

## Later

Work after `066` stays planned and is not this batch: WebSocket over HTTP/3, QUIC datagrams, WebTransport, HTTP/3 client 0-RTT, HTTP/3 client path migration, request deadline, and TLS and gRPC rank measurements.

## Order

`017` and `018` stay on the public client. `019` through `021` document APIs that already shipped. Protobuf `022` through `027` do not wait on the client. gRPC `028` through `031` do not wait on the client either. gRPC clients `032`, `033`, and `036` wait on the matching transport client. TLS `037` through `042` can start immediately, except `040` waits on `037` and `041` waits on `038`. Addressing `043` through `045` can start immediately. HTTP `046` through `054` can start immediately, except `053` waits on `047` and `054` waits on `051`. HTTP/3 `055` and `056` wait on each other as the depends lines say.

Hardening `057` goes first, so the suite guards what follows. `058`, `059`, `060`, and `062` can start after it. `061` waits on `058`. `063` waits on `059`, `061`, and `062`. `064` waits on `060`. `065` waits on `059`, `063`, and `064`. `066` goes last.

A wave that misses its gate does not start the waves that depend on it.
