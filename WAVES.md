# Bolt waves

This file is the plan for waves `017` through `166`. Waves `001` through `016` named the HTTP/1.1 library, HTTP/2, HTTP/3, TCP TLS, the public client, QUIC 0-RTT with Retry and path migration, unary gRPC, server-streaming gRPC, the HTTPS client, the HTTP/3 client, and client headers. That work is in `src/`. Waves `017` through `056` are the feature batch, `057` through `156` are the optimization batch, and `157` through `166` are the hardening batch, which makes what shipped dependable before `0.1.0`. Several of those slices are in `src/` and covered by `zig build test`. TLS tickets, client certificates, multiple certificates, HTTPS client resumption, WebSocket over HTTP/2, the server-streaming and HTTP/3 gRPC clients, and the QPACK dynamic table on a live HTTP/3 connection still need their full gates. Waves `164` and `165` collect them.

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

# Optimization batch: 057 through 156

Correct first, measured second, fast third. A speed number for a server that drops responses is not a result, so `057` through `086` come before any wave that claims a gain.

Rules for the speed waves, `087` through `151`:

- Profile first. If the named cost is under 2% of server CPU on its workload, close the wave with that number and change nothing.
- The speed gate is five runs before and five after on the same machine with the same command. The median improves by more than the spread of the runs, and no other published workload regresses. A wave that misses it is reverted and the numbers are kept in the wave.
- Input validation does not change. A gain that comes from skipping a check is refused.
- A macOS gain that loses on Linux is refused. A Linux-only wave is measured on Linux.

---

## Correctness before speed

### 057 — Host header on the short path

A `GET /plaintext` or `GET /document` with only `Host` reaches a custom handler with that header. RFC 9112.

- In: the canonical shortcut runs only for the benchmark handler. Every other handler gets a parsed head.
- Out: the benchmark shortcut itself. That is 080.
- Depends: none.
- Gate: `req.header("host")` returns the value for both targets.
- Done when: a test covers both targets with a custom handler.

### 058 — TLS record version

Every plaintext TLS record carries version `0x0303`. RFC 8446, section 5.1.

- In: ServerHello, ChangeCipherSpec, and ClientHello records.
- Out: TLS 1.2.
- Depends: none.
- Gate: an OpenSSL client finishes the handshake.
- Done when: a test reads the version from both flights.

### 059 — HTTP/2 scheme over TLS

A request over TLS carries `:scheme = https` and is served. RFC 9113, section 8.3.1.

- In: `https` on a TLS connection, `http` on cleartext. The other value is a stream error.
- Out: proxy schemes.
- Depends: 058.
- Gate: a Node HTTP/2 client gets 200 over TLS. `https` on cleartext is still refused.
- Done when: tests cover both schemes on both kinds of connection.

### 060 — HTTP/2 response flow control

A response larger than the peer window waits for WINDOW_UPDATE and then continues. RFC 9113, section 5.2.

- In: the unsent rest is copied once and kept on the stream. Trailers wait for the body. gRPC uses the same path.
- Out: sending without a copy. That is 118.
- Depends: none.
- Gate: a 300000-byte body arrives whole at a client that keeps the default window.
- Done when: tests cover the stream window, the connection window, a reset while waiting, and gRPC trailers.

### 061 — HTTP/2 slow readers

A full socket pauses the response instead of closing the connection.

- In: output that does not fit waits for the socket to become writable. No new handler runs while output is blocked.
- Out: per-stream priority. That is 120.
- Depends: 060.
- Gate: a client that stops reading for a while still gets the whole body on every backend.
- Done when: a live-socket test covers it.

### 062 — HTTP/2 peer initial window

`SETTINGS_INITIAL_WINDOW_SIZE` sets the window of new streams and adjusts open ones. RFC 9113, section 6.9.2.

- In: a change up or down. A window may go negative. Overflow is a connection error.
- Out: the window bolt advertises.
- Depends: 060, 061.
- Gate: a peer window of 0 sends no DATA until it is raised.
- Done when: tests cover zero, raise, and overflow.

### 063 — Pipelined requests past a full buffer

Requests left over when the write buffer fills are answered after it drains. RFC 9112, section 9.3.

- In: resume after small responses fill the buffer and after a large body is sent.
- Out: a larger write buffer.
- Depends: none.
- Gate: 300 pipelined requests get 300 responses in order. Three pipelined 300000-byte responses all arrive.
- Done when: live-socket tests cover both on every backend.

### 064 — TLS sealing state per connection

A blocked TLS write resumes with its own session and does not lose a partly sent record.

- In: the session index and sealed offset are set for the connection being served. A partly written record is kept.
- Out: record size. That is 125.
- Depends: 058.
- Gate: two TLS clients that read slowly each get a whole 300000-byte body.
- Done when: a live-socket test covers two slow clients at once.

### 065 — Response body lifetime

A body that points at the request or at `resp.scratch` stays valid until it is sent.

- In: a body inside connection memory is copied before that memory is reused.
- Out: caller-owned static bodies. They stay zero-copy.
- Depends: 063.
- Gate: a 200000-byte echo to a slow reader is byte-exact while another connection uploads.
- Done when: a test covers the echo and a scratch body on a nearly full buffer.

### 066 — Full-size TLS records

The server accepts a 16384-byte plaintext record. RFC 8446, section 5.1.

- In: the receive cap rises from 4500 to the RFC limit, with memory taken only when a connection needs it.
- Out: larger records out. That is 125.
- Depends: 064.
- Gate: an OpenSSL client uploads 100000 bytes. A record over the limit closes the connection.
- Done when: tests cover the largest legal record and one byte more.

### 067 — Cap on waiting output

One connection cannot make the server hold unlimited response bytes.

- In: a limit on bytes kept by 060 per connection. Past it, new handlers wait.
- Out: a global limit.
- Depends: 060, 061.
- Gate: 128 streams with large bodies and a zero window stay under the limit, then all finish.
- Done when: a test covers the limit and the recovery.

### 068 — HTTP/3 large responses

An HTTP/3 body larger than the peer's stream and connection credit arrives whole. RFC 9000, section 4.

- In: a check of MAX_STREAM_DATA and MAX_DATA handling, with fixes for what it finds.
- Out: throughput.
- Depends: none.
- Gate: a 5 MiB body arrives whole with small initial credit and 1% packet loss.
- Done when: a test covers both credit limits and the loss.

---

## Gates

### 069 — Tests in CI

`zig build test` runs on Linux and macOS for every pull request.

- In: a `test` job in `ci.yml`.
- Out: benchmarks in CI. Shared runners are too noisy.
- Depends: none.
- Gate: a failing test fails the pull request.
- Done when: both systems are green.

### 070 — Every backend under test

The live-socket tests run on io_uring, kqueue, and poll.

- In: the backend becomes a test parameter.
- Out: Windows.
- Depends: 069.
- Gate: a bug planted in one backend fails that backend's run.
- Done when: CI shows poll and the native backend on both systems.

### 071 — Release waits for tests

A tag does not publish unless its tests pass.

- In: `release.yml` runs lint and tests before the build job.
- Out: signing.
- Depends: 069.
- Gate: a tag on a failing commit publishes nothing.
- Done when: the build job needs the test job.

### 072 — Interoperability checks

Other implementations talk to bolt. Bolt's own client hid 058 and 059.

- In: a script with curl, Node, and OpenSSL over HTTP/1.1, HTTP/2, and TLS, and an HTTP/3 client where one is installed.
- Out: a new dependency in the package.
- Depends: 058, 059, 060.
- Gate: small and large bodies in both directions.
- Done when: CI runs it on Linux.

### 073 — HTTP/2 conformance suite

`h2spec` runs against bolt.

- In: a CI job, and a list of accepted failures with a reason for each.
- Out: RFC 7540 priority.
- Depends: 062, 069.
- Gate: a new failure fails CI.
- Done when: the list is short and explained.

### 074 — Parser fuzzing

Fuzz targets for the HTTP/1.1 head, chunked bodies, HPACK, QPACK, HTTP/2 frames, TLS records, and QUIC packets.

- In: Zig's built-in fuzzer with seeds from the conformance tests.
- Out: a hosted fuzzing service.
- Depends: 069.
- Gate: ten minutes per target without a crash.
- Done when: every crash found has a regression test.

### 075 — Allocation gate

A test fails when a warm request allocates.

- In: a counting allocator around warm HTTP/1.1 and HTTP/2 requests.
- Out: handshakes and large bodies.
- Depends: 060.
- Gate: zero allocations after warm-up.
- Done when: a planted allocation fails the test.

### 076 — Tests with optimization on

The suite also runs in `ReleaseSafe` and `ReleaseFast`.

- In: a CI matrix entry for each mode.
- Out: sanitizers for C code. There is none.
- Depends: 069.
- Gate: the same tests pass in all three modes.
- Done when: CI shows three modes.

---

## Honest measurement

### 077 — Ordinary handler workload

The benchmark measures a handler that has no shortcut.

- In: a bench server mode with a routed handler that reads one header and sets two.
- Out: removing the old workloads.
- Depends: 057.
- Gate: the run proves the handler was called once per request.
- Done when: results show both workloads side by side.

### 078 — Varied HTTP/2 requests

The HTTP/2 load uses browser-like headers instead of one fixed block.

- In: rotating paths, cookies, Huffman strings, and dynamic table entries.
- Out: replaying recorded traffic.
- Depends: 077.
- Gate: the fixed-block shortcut never matches this load.
- Done when: the workload has its own row.

### 079 — Remove the HTTP/2 shortcut

`acceptFastPlaintext` and `pumpFast` go away.

- In: the published number comes from HPACK and the handler. One local measurement put the shortcut near 5% of CPU per request.
- Out: the HTTP/1.1 shortcut.
- Depends: 078.
- Gate: `handler_calls` equals the request count under load.
- Done when: the docs state the new number and why it changed.

### 080 — Remove the HTTP/1.1 shortcut

The benchmark handler runs through the same path as any other handler.

- In: `use_fast_routes` and the canonical route parser go away.
- Out: general speedups. They are 087 onwards.
- Depends: 077.
- Gate: no comparison with `benchmarkHandler` is left outside the bench tools.
- Done when: the docs state the new number and why it changed.

### 081 — TLS benchmark

Handshakes per second, requests per second on a warm connection, and bytes per second.

- In: HTTP/1.1 and HTTP/2 over TLS in the load generator.
- Out: a ranking.
- Depends: 064, 066.
- Gate: three rows with machine, command, and spread.
- Done when: a `moon` task runs it.

### 082 — HTTP/3 benchmark

Requests per second and bytes per second over loopback, with and without packet loss.

- In: a repeatable loss setting in the load generator.
- Out: a ranking.
- Depends: 068.
- Gate: the row reports packets lost and sent again.
- Done when: a `moon` task runs it.

### 083 — Client benchmark

`bolt.Client` is measured against a fixed server for each protocol.

- In: one-shot requests today, reused connections after 146.
- Out: a comparison with other clients.
- Depends: none.
- Gate: connection setup is reported apart from the request.
- Done when: a `moon` task runs it.

### 084 — Latency at a fixed rate

The load generator sends on a schedule, so a stall counts against every request it delayed.

- In: a rate option and p50, p99, p99.9, and maximum.
- Out: changing the closed-loop workloads.
- Depends: 077.
- Gate: a planted 100 ms stall shows up in p99.9.
- Done when: the results name the rate.

### 085 — CPU per request

Every workload reports server CPU time per request and system calls per request.

- In: `getrusage` on the server process, and counters in bench builds only.
- Out: counters in release builds.
- Depends: 077.
- Gate: five runs agree within 3%.
- Done when: each row has both numbers.

### 086 — Before and after comparison

One command measures two commits and says better, worse, or no difference.

- In: alternating runs, median, and spread.
- Out: a stored history.
- Depends: 085.
- Gate: the same commit against itself reports no difference.
- Done when: the speed gate above uses this command.

---

## HTTP/1.1 hot path

### 087 — One scan per request head

The parser finds line ends and colons in one pass instead of finding the end first and splitting after.

- In: a vector scan that records positions. NEON and SSE2 widths, with a scalar fallback.
- Out: looser parsing.
- Depends: 074, 086.
- Gate: the speed gate on 077. The fuzzer finds no difference from the old parser.
- Done when: the old scan is removed.

### 088 — Small parsed head

`Head` stops being returned by value with room for 64 headers.

- In: the head is written into storage the caller owns.
- Out: the header limit.
- Depends: 086.
- Gate: the speed gate on 077.
- Done when: no copy of the header array shows in the profile.

### 089 — Token checks by vector

Header names and values are checked 16 bytes at a time.

- In: the same accepted bytes as the table.
- Out: new accepted bytes.
- Depends: 087.
- Gate: all 256 byte values agree with the table at every position. The speed gate on 077.
- Done when: a test covers every byte and position.

### 090 — Header lookup

`req.header` compares length and first byte before the whole name.

- In: lookups for common names use positions noted while parsing.
- Out: a hash map.
- Depends: 088.
- Gate: the speed gate with a request of 20 headers.
- Done when: duplicate and mixed-case names behave as before.

### 091 — Response reset cost

Preparing a `Response` writes only the fields a handler can read.

- In: arrays stay undefined until their length covers them.
- Out: public API changes.
- Depends: 086.
- Gate: the speed gate on 077. `ReleaseSafe` tests pass.
- Done when: the reset is a fixed small number of stores.

### 092 — Response head writer

The head is written with one capacity check instead of one per field.

- In: compute the size, check once, then copy.
- Out: header order changes.
- Depends: 091.
- Gate: the speed gate on 077. Output is byte-identical.
- Done when: a test compares old and new bytes over the conformance responses.

### 093 — Status lines from a table

Common status lines are copied whole.

- In: all registered codes. Others keep the current path.
- Out: custom reason text.
- Depends: 092.
- Gate: the speed gate on 077.
- Done when: a test covers every code from 100 to 599.

### 094 — Prepared headers

A caller can build a header block once and attach it to many responses.

- In: one checked block type for constant headers.
- Out: caching whole responses.
- Depends: 092.
- Gate: the speed gate with six constant headers. CR and LF are refused when it is built.
- Done when: the docs show one example.

### 095 — Move leftover bytes less

A partial request is moved to the front only when the buffer needs the room.

- In: a read offset next to the length, held outside `ConnMeta` if it does not fit.
- Out: a ring buffer.
- Depends: 063.
- Gate: the speed gate on a pipelined load split at odd sizes.
- Done when: `ConnMeta` is still 64 bytes.

### 096 — Resume partial bodies

A slow upload is not parsed again from the start on every read.

- In: the parsed head and chunk position are kept while the body arrives.
- Out: streaming the body to the handler.
- Depends: 095.
- Gate: CPU for a 1 MiB upload in 1 KiB writes grows with its size, not with its square.
- Done when: a test counts parser calls.

### 097 — Batch bodies with writev

Pipelined responses with bodies go out in one call without copying the bodies.

- In: up to 16 slices per call.
- Out: bodies under 1 KiB. Copying them is cheaper.
- Depends: 063, 065.
- Gate: the speed gate with 4 KiB and 16 KiB bodies.
- Done when: system calls per request fall on both.

### 098 — File bodies

A response can name an open file and a range, and the kernel sends it.

- In: `sendfile` on macOS and Linux for cleartext HTTP/1.1. Other protocols read and copy.
- Out: a static file router.
- Depends: 097.
- Gate: a 10 MiB file uses less server CPU than the same bytes from memory.
- Done when: tests cover ranges and a file that gets shorter.

---

## Connection loop and I/O

### 099 — Idle timers without a scan

Closing idle connections no longer walks the whole table.

- In: a timer wheel, or a list ordered by deadline, per worker.
- Out: new timeout options.
- Depends: 086.
- Gate: 10000 idle connections add no measurable CPU to an active load.
- Done when: the tests for `idle_timeout_ms` pass unchanged.

### 100 — Clock reads

A worker reads the clock once per batch of events.

- In: one timestamp per loop turn.
- Out: coarser timeouts.
- Depends: 099.
- Gate: the speed gate on HTTP/2 multiplex, where every read takes a timestamp now.
- Done when: timeouts stay within one loop turn.

### 101 — Batched worker hand-off

Accepted sockets move to another worker in groups.

- In: one pipe write and one read for many descriptors.
- Out: a lock-free queue.
- Depends: 086.
- Gate: the speed gate on a load with one request per connection.
- Done when: no descriptor is lost when the pipe is full.

### 102 — Accept balance

New connections go to the worker with the fewest open ones.

- In: per-worker counts, replacing the 32-connection rotation on kqueue.
- Out: moving open connections.
- Depends: 101.
- Gate: p99 at a fixed rate improves with 64 connections and 8 workers.
- Done when: the count difference stays small under churn.

### 103 — Buffers on demand

An idle connection does not hold its read and write buffers.

- In: a per-worker pool. A buffer goes back when the connection is quiet.
- Out: smaller buffers.
- Depends: 095.
- Gate: resident memory for 10000 idle connections falls by half. The speed gate shows no loss.
- Done when: 153 reports it.

### 104 — kqueue change batching

Filter changes travel with the next wait instead of their own call.

- In: the write filter and accept bursts.
- Out: edge-triggered reads.
- Depends: 085.
- Gate: system calls per request do not rise on any workload and fall on large bodies.
- Done when: a full change list cannot lose an event.

### 105 — io_uring multishot receive

One receive request serves many reads from a shared buffer ring.

- In: provided buffers, with the current path as fallback on older kernels.
- Out: kernels below the version the docs name.
- Depends: 070, 103.
- Gate: the speed gate on Linux.
- Done when: running out of buffers falls back without losing bytes.

### 106 — io_uring fixed files

Accepted sockets use registered file slots.

- In: direct accept where the kernel has it.
- Out: registered buffers.
- Depends: 070.
- Gate: the speed gate on Linux with small requests.
- Done when: slot reuse is covered by a churn test.

### 107 — io_uring ring flags

`SINGLE_ISSUER`, `DEFER_TASKRUN`, and `COOP_TASKRUN` are used when the kernel accepts them.

- In: setup that retries without a flag the kernel refuses.
- Out: SQPOLL. It burns a core.
- Depends: 070.
- Gate: the speed gate on Linux.
- Done when: startup works on a kernel without them.

### 108 — io_uring zero-copy send

Large bodies use `SEND_ZC`.

- In: bodies above a measured size. The buffer is held until the kernel reports it free.
- Out: small responses.
- Depends: 065, 107.
- Gate: less CPU per byte at 64 KiB and above over a real network card. Loopback copies anyway.
- Done when: a test covers closing with a send still in flight.

### 109 — Worker placement

Workers can be pinned to cores. Default off.

- In: a flag for Linux affinity. macOS has no equivalent and says so.
- Out: NUMA policy.
- Depends: 084.
- Gate: p99 improves on Linux with the flag on. Nothing changes with it off.
- Done when: the docs say when it hurts.

### 110 — Poll backend cost

The poll fallback stops rebuilding its descriptor list on every turn.

- In: update only the entries that changed.
- Out: epoll.
- Depends: 070.
- Gate: the speed gate with 1000 mostly idle connections.
- Done when: the swap on close keeps the list right.

---

## HTTP/2 speed

### 111 — Stream lookup

Finding a stream by id stops scanning the table.

- In: a small index keyed by stream id.
- Out: more than 128 streams.
- Depends: 079.
- Gate: the speed gate with 100 open streams.
- Done when: id reuse and closed streams behave as before.

### 112 — Stream slots

Opening a stream takes a slot from a free list, and counting open streams is a counter.

- In: replaces the scans in `alloc` and `openCount`.
- Out: a larger table.
- Depends: 111.
- Gate: the speed gate with 100 open streams.
- Done when: a test opens and closes in mixed order.

### 113 — HPACK Huffman decode

Decoding handles several bits per step from a table.

- In: a table shared with QPACK. Padding and EOS checks stay. RFC 7541, section 5.2.
- Out: a decoder per protocol.
- Depends: 078.
- Gate: the speed gate on 078. Every invalid ending is still refused.
- Done when: the fuzzer finds no difference from the old decoder.

### 114 — HPACK dynamic table

Inserting and evicting move no other entry.

- In: a ring for bytes and entries.
- Out: a table above 4096 bytes.
- Depends: 078.
- Gate: the speed gate on 078.
- Done when: tests cover wrap-around and a size update to 0.

### 115 — HPACK response encoding

Repeated response headers are sent as table indexes.

- In: static indexes first, then inserts for headers the peer table can hold.
- Out: Huffman encoding when it costs more CPU than it saves.
- Depends: 114.
- Gate: fewer bytes per response on 078 and no loss on the speed gate.
- Done when: a peer table size of 0 is respected.

### 116 — Frames read in place

A complete frame in the read buffer is parsed there.

- In: the copy into `in_buf` stays only for a frame split across reads.
- Out: larger frames.
- Depends: 079.
- Gate: the speed gate on 078.
- Done when: a test splits a stream at every byte.

### 117 — One write per batch

All frames from one read batch leave in one system call.

- In: responses, settings, and window updates share the output buffer.
- Out: delaying output to wait for more.
- Depends: 061, 085.
- Gate: system calls per request fall on multiplex.
- Done when: keep-alive latency does not rise.

### 118 — DATA without a copy

Large bodies go out with `writev`, frame headers beside the caller's bytes.

- In: caller-owned bodies above a measured size. The waiting copy of 060 stays for connection memory.
- Out: TLS.
- Depends: 065, 117.
- Gate: less CPU per byte at 64 KiB and above.
- Done when: resets and closes release every reference.

### 119 — Window updates

Fewer WINDOW_UPDATE frames during uploads.

- In: updates at half the window for both the stream and the connection.
- Out: tuning by round-trip time.
- Depends: 062.
- Gate: a 1 MiB upload sends fewer updates at the same speed.
- Done when: an upload never waits on a missing update.

### 120 — Stream fairness

Large responses take turns, and small ones are not stuck behind them.

- In: one frame per stream per turn, and `priority` urgency from RFC 9218.
- Out: the RFC 7540 priority tree.
- Depends: 117.
- Gate: p99 of a small response beside ten large ones falls by half.
- Done when: every stream makes progress.

### 121 — Smaller connection object

An HTTP/2 connection takes less than its current 114 KiB or so.

- In: buffers borrowed while a batch is being read.
- Out: fewer streams.
- Depends: 103, 116.
- Gate: an idle connection holds under 16 KiB. No loss on the speed gate.
- Done when: 153 reports it.

---

## TLS speed

### 122 — Keep AEAD keys expanded

The AES key schedule is computed once per traffic key, not once per record.

- In: an expanded context for each direction in the session.
- Out: new cipher suites.
- Depends: 081.
- Gate: the speed gate on small TLS responses.
- Done when: key update replaces the context and wipes the old one.

### 123 — Seal in place

Outgoing plaintext is encrypted where it lies.

- In: record headers are reserved before the response is written. Removes the copies in `sealOutgoing` and `writeApp`.
- Out: caller memory. It is never overwritten.
- Depends: 064, 122.
- Gate: the speed gate on 081.
- Done when: no plaintext copy shows in the profile.

### 124 — Open in place

Incoming records are decrypted in the read buffer.

- In: removes the copies through `rec`, `frag_buf`, `inner`, and `plain`.
- Out: partial record decryption.
- Depends: 066, 122.
- Gate: the speed gate on uploads.
- Done when: a failed tag releases no plaintext.

### 125 — Record size

Bulk data uses 16 KiB records. The first bytes of a response use small ones.

- In: small until a measured amount is sent, then large, and small again after idle.
- Out: a public option.
- Depends: 123.
- Gate: more bytes per second at 1 MiB and no slower first byte.
- Done when: both numbers are in the wave.

### 126 — One write for head and body

A TLS response head and its large body share records and system calls.

- In: `writeSealedExt` fills the output buffer before it writes.
- Out: kernel TLS.
- Depends: 123.
- Gate: system calls per response fall at 16 KiB and 64 KiB.
- Done when: slow readers still pass 064.

### 127 — Handshake CPU

The certificate message and the parsed signing key are prepared once.

- In: work that does not depend on the client moves to `listen`.
- Out: a new signature scheme.
- Depends: 081.
- Gate: more handshakes per second.
- Done when: the profile shows only signing, key exchange, and hashing.

### 128 — Handshake fairness

A burst of handshakes does not stall requests on open connections.

- In: a limit on handshakes per loop turn.
- Out: a separate crypto thread.
- Depends: 084, 127.
- Gate: p99 of warm requests during a burst falls by half.
- Done when: every waiting handshake completes.

### 129 — Resumption saving

Ticket resumption is measured and its cost lowered.

- In: ticket sealing with a kept key context. RFC 8446, section 4.6.1.
- Out: TLS 0-RTT on TCP.
- Depends: 037, 127.
- Gate: a resumed handshake uses less than half the CPU of a full one.
- Done when: an expired or changed ticket falls back to a full handshake.

### 130 — Smaller TLS session

Handshake buffers are released when the handshake ends.

- In: the transcript and handshake buffers leave the session.
- Out: closing idle connections early.
- Depends: 124.
- Gate: a warm idle session holds under 1 KiB.
- Done when: key update and tickets still work.

### 131 — Kernel TLS

Linux encrypts records in the kernel when it can. Default off.

- In: transmit only, AES-128-GCM, with file bodies from 098.
- Out: receive offload and macOS.
- Depends: 098, 126.
- Gate: less CPU per byte for a 10 MiB file on Linux.
- Done when: a kernel without it uses the normal path.

---

## QUIC and HTTP/3 speed

### 132 — Datagrams sent in batches

Several datagrams leave in one `sendmmsg` call on Linux.

- In: a per-worker batch flushed at the end of each loop turn.
- Out: macOS. It keeps `sendto`.
- Depends: 082.
- Gate: the speed gate on Linux.
- Done when: a blocked socket keeps the unsent part.

### 133 — Segmentation offload

Equal-size datagrams for one peer go out as one `UDP_SEGMENT` send.

- In: detection at startup and a fallback to 132.
- Out: hardware tuning.
- Depends: 132.
- Gate: more bytes per second at 1 MiB on Linux.
- Done when: a refused send is retried without offload.

### 134 — Datagrams received in batches

`recvmmsg` and `UDP_GRO` read several datagrams per call on Linux.

- In: one scratch area divided per datagram.
- Out: macOS.
- Depends: 132.
- Gate: the speed gate on Linux uploads.
- Done when: datagrams from different peers stay apart.

### 135 — QUIC packet protection

Packet and header protection keep expanded keys.

- In: the contexts from 122 for each encryption level.
- Out: new suites.
- Depends: 122.
- Gate: the speed gate on 082.
- Done when: key update and old-key packets still pass.

### 136 — ACK handling

Received ranges are merged, and ACKs are sent every second packet or at the delay limit.

- In: a bounded range list. RFC 9000, section 13.2.
- Out: the ACK frequency extension.
- Depends: 082.
- Gate: fewer ACK packets at the same speed, and reordering is still acknowledged at once.
- Done when: tests cover gaps and duplicates.

### 137 — Sent packet records

Acknowledging a packet does not scan all packets in flight.

- In: a ring indexed by packet number.
- Out: a different loss rule.
- Depends: 136.
- Gate: the speed gate at 1 MiB and above.
- Done when: loss and spurious loss tests pass.

### 138 — Pacing

Packets are spread over the round trip instead of sent in a burst. RFC 9002, section 7.7.

- In: a token bucket and a loop timer.
- Out: kernel pacing.
- Depends: 137.
- Gate: less loss through a small buffer without lower speed.
- Done when: a short response is not delayed.

### 139 — Congestion control

NewReno is checked against RFC 9002, then CUBIC from RFC 9438 is added if it wins.

- In: slow start, recovery, and idle restart tests before the new algorithm.
- Out: BBR.
- Depends: 138.
- Gate: more bytes per second at 50 ms and 1% loss, and a fair share beside a NewReno flow.
- Done when: one algorithm is the default and the numbers say why.

### 140 — Larger datagrams

Path MTU discovery raises the datagram size above 1200 bytes. RFC 8899.

- In: probes after the handshake and a drop back on a black hole.
- Out: jumbo frames by default.
- Depends: 137.
- Gate: fewer packets per MiB on a 1500-byte path.
- Done when: a path that drops large packets recovers.

### 141 — QUIC stream table

Finding, opening, and closing a stream take constant time.

- In: the same index as 111.
- Out: more streams.
- Depends: 111.
- Gate: the speed gate with 100 open streams.
- Done when: retired ids are refused as before.

### 142 — QPACK static lookup

Encoding finds a static table entry without a linear search.

- In: a lookup built at compile time.
- Out: the dynamic table of 056.
- Depends: 082.
- Gate: the speed gate on 082.
- Done when: a test looks up all 99 entries.

### 143 — HTTP/3 handler hand-off

Short handlers run on the worker instead of waking another thread.

- In: a measurement of the mutex and condition cost, then a choice of default.
- Out: async handlers.
- Depends: 084.
- Gate: lower p50 on 082. A blocking handler does not stall other connections when the thread mode is on.
- Done when: the docs state the rule for handlers.

### 144 — Stream data without a copy

Response bytes are encrypted from the caller's body straight into the datagram.

- In: retransmission keeps a reference for caller-owned bodies and a copy for the rest.
- Out: request bodies.
- Depends: 065, 137.
- Gate: less CPU per byte at 1 MiB.
- Done when: a reset releases every reference.

### 145 — QUIC connection memory

An idle HTTP/3 connection holds less memory.

- In: handshake state released after confirmation, and stream buffers taken on demand.
- Out: fewer connections per worker.
- Depends: 141.
- Gate: idle memory falls by half.
- Done when: 153 reports it.

---

## Client, gRPC, and Protobuf speed

### 146 — Client connection reuse

A client can keep a connection and send the next request on it.

- In: an explicit session the caller owns, for HTTP/1.1 and HTTPS. One retry only when no byte was answered and the method is safe.
- Out: a hidden global pool.
- Depends: 083.
- Gate: the second request does no connect and no handshake.
- Done when: a closed connection is noticed before it is used.

### 147 — Client multiplexing

One HTTP/2 or HTTP/3 session carries several requests at once.

- In: a submit call and a wait call on the session.
- Out: a background thread.
- Depends: 146.
- Gate: 100 requests on one session finish faster than 100 in a row.
- Done when: answers out of order reach the right caller.

### 148 — Client response parsing

The client uses the scanner of 087.

- In: status line, headers, and chunked bodies.
- Out: decompression.
- Depends: 087.
- Gate: the speed gate on 083.
- Done when: the fuzz targets include client responses.

### 149 — gRPC framing

Unary responses send prefix, message, and trailers in one write.

- In: small messages. Large ones follow 118.
- Out: compression.
- Depends: 117.
- Gate: the speed gate on the gRPC bench.
- Done when: server streaming uses the same path.

### 150 — Protobuf varints

One-byte varints take one branch, and longer ones decode a word at a time.

- In: reader and writer. Overlong and cut-off input is still refused.
- Out: new field types.
- Depends: 086.
- Gate: a gain in a decode bench on small and large messages.
- Done when: the fuzzer finds no difference from the old decoder.

### 151 — Protobuf size pass

Nested message sizes are computed once.

- In: generated `encode` reuses the sizes it measured.
- Out: a change to the wire format.
- Depends: 150.
- Gate: encoding ten nested levels costs time in line with its size.
- Done when: output is byte-identical.

---

## Proof and release

### 152 — Binary size

Unused protocols can be left out of the build.

- In: build options for HTTP/3, gRPC, and the client. Default stays everything.
- Out: runtime loading.
- Depends: 076.
- Gate: a build with HTTP/1.1 only is smaller, and its tests pass.
- Done when: CI builds the smallest and the full set.

### 153 — Memory per connection

A report of idle and active memory for each protocol.

- In: 10000 connections, resident memory, and bytes per connection. This wave is a measurement.
- Out: new optimizations.
- Depends: 103, 121, 130, 145.
- Gate: two runs agree within 5%.
- Done when: the docs carry the table and the command.

### 154 — Soak test

Hours of mixed load with clients that stall, reset, and disconnect.

- In: all protocols at once, with memory and descriptor counts over time.
- Out: a CI job on every pull request.
- Depends: 074, 153.
- Gate: eight hours with flat memory, flat descriptors, and no wrong response.
- Done when: each problem found has a test.

### 155 — Linux ranking

The ranking runs again on Linux with the ordinary handler.

- In: named hardware, kernel, competitors, versions, and commands. This wave is a measurement.
- Out: a claim for a protocol without its own competitor run.
- Depends: 079, 080, 086, 107.
- Gate: five runs per server. A result inside the spread is called a tie.
- Done when: the old ranking is replaced, including rows bolt loses.

### 156 — Package 0.1.0

The batch ships.

- In: version, changelog, migration notes, and docs for every new option.
- Out: 1.0 stability.
- Depends: 071, 073, 154, 155.
- Gate: a new project fetches the tag and serves a request on macOS and Linux.
- Done when: every wave from 057 to 155 is done, or closed with its number.

---

# Hardening batch: 157 through 166

Some of these meet waves of the optimization batch: `157` covers `069`, and `166` closes together with `074`, `155`, and `156`.

### 157 — CI and honest flags

A pull request runs the conformance suite, and a limit nothing implements fails instead of being ignored.

- In: `zig build test` on Linux and macOS in CI, a ReleaseFast build, `error.Unsupported` from `listen` for `websocket_h2`, `tls_resumption`, and a nonzero `qpack_capacity`, and docs that match the server.
- Out: implementing those three limits. That is 164 and 165.
- Depends: none.
- Gate: a failing test fails CI. Each unimplemented limit fails before bind.
- Done when: CI is green on both platforms and tests cover the three limits and cleartext on a TLS port.

### 158 — Connection limits

An idle TCP connection is closed, and an HTTP/2 client cannot reset streams without bound. RFC 9112 and RFC 9113.

- In: `idle_timeout_ms` on a silent connection and on an idle keep-alive connection, on io_uring, kqueue, and poll. A cap on client RST_STREAM frames, answered with GOAWAY `ENHANCE_YOUR_CALM`.
- Out: per-address limits, a request deadline.
- Depends: 157.
- Gate: with a 1 s limit both idle connections close on time. A reset flood gets GOAWAY. The claimed HTTP/1.1 workloads do not regress.
- Done when: tests cover both idle cases on every backend the platform has, and the reset cap.

### 159 — QUIC loss recovery

A lost datagram is retransmitted. RFC 9002. In `src/`: acknowledgements, loss detection, probe timeouts, retransmission, and the congestion window on the server, and acknowledgement and repetition on the client. Response bodies past the peer's flow-control limits are `068`.

- In: sent-packet tracking, ACK processing, loss detection, probe timeouts, retransmission of CRYPTO and STREAM data, and the congestion window, on the server and on the HTTP/3 client.
- Out: CUBIC, BBR, pacing, ECN.
- Depends: 157.
- Gate: a request completes when any single datagram of the exchange is dropped, in either direction.
- Done when: tests drop each datagram in turn through a relay, and a body larger than the window completes under loss.

### 160 — Real certificates

A certificate issued by a CA works on TCP TLS and on HTTP/3. RFC 8446 and RFC 5280.

- In: the whole PEM chain in the Certificate message, a leaf signed with ECDSA SHA-384, and client verification against CA roots with a host name check. `Tls.cert_pem` keeps pinning one certificate.
- Out: RSA server keys, CRL, OCSP, reload from disk.
- Depends: 157.
- Gate: a leaf with an intermediate verifies in `openssl s_client` and in `bolt.Client`. A wrong host name and an unknown root fail.
- Done when: tests cover the chain, SHA-384, both refusals, and the pinned certificate, on TLS and HTTP/3.

### 161 — Graceful drain

`stop` can finish the requests in progress. RFC 9113 and RFC 9114 GOAWAY.

- In: a drain deadline. Listeners close first, HTTP/1.1 answers with `connection: close`, HTTP/2 and HTTP/3 send GOAWAY, and what is left at the deadline is closed.
- Out: signal handling, passing sockets to a new process.
- Depends: 158.
- Gate: under load, every request the server accepted before `stop` gets its whole response.
- Done when: tests cover each protocol and the deadline.

### 162 — Handler context and hooks

A handler reaches application state without a global.

- In: an optional context pointer and the peer address on the request, an access log hook, and per-worker counters. The `Handler` signature stays.
- Out: a metrics format, tracing, a new handler signature.
- Depends: 157.
- Gate: a handler reads its state from the request. With nothing set, the claimed HTTP/1.1 workloads do not regress.
- Done when: tests cover the context through `App` on every protocol, the peer address, and one log call per request.

### 163 — Streaming bodies

A handler produces a response as the socket drains and reads a request body as it arrives.

- In: a pull callback for the response and an incremental reader for the request, on HTTP/1.1, HTTP/2, and HTTP/3, under each protocol's flow control. State lives in a side table.
- Out: running the handler on another thread, interleaved bidirectional gRPC.
- Depends: 159, 161, and 162.
- Gate: a 1 GB response and a 1 GB upload complete with constant memory. A client that leaves midway releases the producer.
- Done when: tests cover both directions, a slow reader, and a disconnect on each protocol.

### 164 — TLS sessions and identities

The TLS waves that did not land: 038, 039, 040, and 041.

- In: session tickets, client certificates, several identities selected by SNI, and client resumption, as those waves describe. `tls_resumption` leaves `Limits.hasUnsupported`.
- Out: 0-RTT on TCP.
- Depends: 160.
- Gate: the gates of 038 through 041.
- Done when: the tests those waves name pass.

### 165 — Unfinished protocol waves

054, the HTTP/3 side of 055 and 056, 033, and 036.

- In: WebSocket over HTTP/2, the QPACK dynamic table on the HTTP/3 connection, and the server-streaming, TLS, and HTTP/3 gRPC clients. `Limits.hasUnsupported` is removed once it is empty.
- Out: WebSocket over HTTP/3.
- Depends: 159, 163, and 164.
- Gate: the gates of those waves, through a live connection and not only the codec.
- Done when: the tests those waves name pass and every `Limits` field changes what the server does.

### 166 — Fuzzing, Linux numbers, and 0.1.0

The parsers survive hostile input, and the published numbers come from the ranking platform.

- In: fuzz targets for HTTP/1.1, HPACK, QPACK, HTTP/2 frames, QUIC packets, TLS records, WebSocket, and protobuf. Linux requests per second, p50, and p99 with the commands that reproduce them. Package `0.1.0`.
- Out: new protocol code.
- Depends: 157 through 165.
- Gate: a timed fuzz run of each target finds no crash. The README names the Linux hardware and the command.
- Done when: the targets run in CI on a short budget and `0.1.0` is tagged.

---

## Later

Work after `166` stays planned and is not in these batches: WebSocket over HTTP/3, QUIC datagrams, WebTransport, HTTP/3 client 0-RTT, HTTP/3 client path migration, request deadline, and TLS and gRPC rank measurements.

## Order

`017` and `018` stay on the public client. `019` through `021` document APIs that already shipped. Protobuf `022` through `027` do not wait on the client. gRPC `028` through `031` do not wait on the client either. gRPC clients `032`, `033`, and `036` wait on the matching transport client. TLS `037` through `042` can start immediately, except `040` waits on `037` and `041` waits on `038`. Addressing `043` through `045` can start immediately. HTTP `046` through `054` can start immediately, except `053` waits on `047` and `054` waits on `051`. HTTP/3 `055` and `056` wait on each other as the depends lines say.

In the optimization batch, `057` through `068` go first, and `069` can land beside them. `077` through `086` follow, because every speed gate needs them. After that the HTTP/1.1, I/O, HTTP/2, TLS, QUIC, and client sections can run in parallel, within the depends lines. `152` through `156` close the batch.

Hardening `157` goes first, so the suite guards what follows. `158`, `159`, `160`, and `162` can start after it. `161` waits on `158`. `163` waits on `159`, `161`, and `162`. `164` waits on `160`. `165` waits on `159`, `163`, and `164`. `166` goes last.

A wave that misses its gate does not start the waves that depend on it.
