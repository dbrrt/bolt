# Research: gRPC Unary Calls

## Decision: Unary only, on the existing listeners

**Rationale**: gRPC defines four call shapes. Unary is one request message and one response message, which matches the handler this library already runs once per request. Streaming needs flow control across many messages and a handler that yields. That is a later wave. HTTP/2 cleartext already exists. HTTP/3 is the QUIC listener from wave 004. gRPC does not get its own port.

**Alternatives considered**: A new listener and a generated service stub. Rejected. The constitution keeps one handler. A protobuf compiler in the build. Rejected. The handler can already read and write bytes.

## Decision: Opt-in `Limits.grpc`, default false

**Rationale**: Principle III says the claimed HTTP/1.1 path must not gain a content-type branch it does not need. With the flag false, `processBuffer` stays the HTTP/1.1 loop and never looks for `application/grpc`. HTTP/2 and HTTP/3 consult the flag only after the request is already classified as that protocol. `grpc = true` with `http3 = false` serves gRPC on cleartext HTTP/2 and binds no UDP socket.

**Alternatives considered**: Always sniff `content-type`. Rejected. That reads a header on every HTTP/1.1 request for a protocol HTTP/1.1 does not speak.

## Decision: A small codec, not a gRPC library

**Rationale**: The wire form of one message is five bytes plus the payload: a compression flag and a 32-bit length. The response is the same prefix around the handler body, then trailers. No schema, no compression, no reflection. A C gRPC stack would own the connection and hide the handler. Principle V keeps the simpler form until a benchmark says otherwise. There is no gRPC speed claim in this wave.

**Alternatives considered**: Linking grpc-go, grpc-c, or tonic. Rejected. They replace the server. Implementing client streaming now. Rejected. The spec refuses a second message.

## Decision: Trailers are a follow-up HEADERS block, not a new handler

**Rationale**: gRPC puts `grpc-status` after the response message. HTTP/2 already ends a stream with HEADERS plus END_STREAM. HTTP/3 uses a HEADERS frame on the same request stream after DATA. The handler keeps writing a body. If it sets a header named `grpc-status`, that value is removed from the response headers and sent as the trailer. Absent, the trailer is `0`. `grpc-message` is the same, optional. The HTTP status on the wire is 200 when the handler ran. The handler's HTTP status is not the gRPC status.

**Alternatives considered**: A new `grpc_status` field on `Response`. Rejected for this wave. A header the handler already can set avoids a second callback and keeps existing `Response` literals valid. A field can replace the header later if call sites want it. That would be a small API addition with a default, not a break.

## Decision: HTTP/3 gRPC waits until wave 004 can write trailers

**Rationale**: Wave 004 today writes `:status` and DATA for one request and does not send a later HEADERS block. gRPC over QUIC is HTTP/3 with those trailers. Implementing the HTTP/3 half before that frame exists would fork `h3.zig`. The HTTP/2 half does not need QUIC and can land once tasks exist. The HTTP/3 half is blocked on wave 004, including a trailer on a finished request stream. This wave does not implement path migration, early data, or WebTransport.

**Alternatives considered**: gRPC only on HTTP/2. Rejected. The request is gRPC on QUIC as well. gRPC only on HTTP/3. Rejected. Cleartext HTTP/2 is the transport that already works, and HTTP/3 is still unfinished.

## Decision: Two content types, POST, `/Service/Method`

**Rationale**: The gRPC HTTP mapping accepts `application/grpc` and `application/grpc+proto` for protobuf. Other suffixes, including gRPC-Web, are a different framing. The path has two non-empty segments and no query. HTTP/2 requires `te: trailers` on the request. HTTP/3 has no `te` header. That check is HTTP/2 only.

**Alternatives considered**: Accepting any `application/grpc+` suffix. Rejected. `+json` and web encodings are different payloads. Treating a missing `te` as success. Rejected. The mapping requires it on HTTP/2.

## Decision: Refusals do not call the handler

**Rationale**: Principle II says ambiguous framing fails closed. A set compression flag, a second message, a length that overruns or underruns the body, or a message past `max_body_len` is not delivered. A message of exactly `max_body_len` is delivered. Oversized calls report gRPC status 8 (`RESOURCE_EXHAUSTED`). The other framing failures report status 13 (`INTERNAL`). Bad path, method, or content type never start a gRPC response: HTTP/2 and HTTP/3 answer with a non-gRPC refusal and do not invent a trailer. A second connection's well-formed call still completes.

**Alternatives considered**: Best-effort delivery of the first message when a second is present. Rejected. The call would look unary and drop bytes.

## Decision: No ranking row

**Rationale**: Principle I forbids a speed claim without a workload, hardware, competitor, and command. gRPC is a new workload. This wave adds conformance only. `zig build rank` stays the four HTTP/1.1 workloads and does not turn gRPC on. A measurement can be a later wave after both transports pass conformance.

**Alternatives considered**: `zig build rank -- --protocol grpc` now. Rejected. HTTP/3's own measurement is still unfinished, and a gRPC number with one client would repeat the mistake of comparing unlike clients.
