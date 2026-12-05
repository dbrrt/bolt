# Feature Specification: gRPC Unary Calls

**Feature Branch**: `008-grpc`

**Created**: 2026-12-05

**Status**: Draft

**Input**: User description: "Plan support for gRPC as well as QUIC."

## User Scenarios & Testing *(mandatory)*

### User Story 1 - One gRPC call on HTTP/2 (Priority: P1)

An operator turns gRPC on. A client sends one unary call on the cleartext HTTP/2 listener: one request message in, one response message out, and a status in the trailing metadata. The existing handler runs once. The request the handler sees is the message bytes, not the length prefix. With gRPC left off, that same call is an ordinary HTTP/2 request and the HTTP/1.1 listener is unchanged.

**Why this priority**: Unary is the call shape almost every gRPC service starts with. HTTP/2 is the transport those clients already speak, and this listener already accepts cleartext HTTP/2.

**Independent Test**: Turn gRPC on. Send one unary call for `/Echo/Once` with a short message and read the same handler bytes back, with a success status in the trailers. Turn gRPC off and confirm the HTTP/1.1 acceptance suite is unchanged.

**Acceptance Scenarios**:

1. **Given** gRPC enabled, **When** a client sends one well-formed unary call, **Then** the handler runs once and the client receives the handler's response bytes and a success status in the trailers.
2. **Given** the handler sets a non-success status, **When** the call completes, **Then** the client observes that status in the trailers and the handler still ran once.
3. **Given** gRPC left off, **When** a client sends the same bytes, **Then** the server does not treat them as a gRPC call and the HTTP/1.1 listener is unchanged.
4. **Given** an HTTP/1.1 request, **When** gRPC is enabled, **Then** the response is still HTTP/1.1 and the gRPC handler path does not run.

---

### User Story 2 - The same call on HTTP/3 (Priority: P1)

With HTTP/3 and gRPC both enabled, the same unary call succeeds over HTTP/3. The handler runs once and sees the same message bytes, target, and status behavior as on HTTP/2. With HTTP/3 left off, gRPC does not bind a UDP socket. A TCP client on that port is still HTTP/1.1.

**Why this priority**: The operator asked for gRPC on QUIC as well as on HTTP/2. HTTP/3 is the request protocol on that UDP listener. The call must not depend on which of the two transports carried it.

**Independent Test**: Enable HTTP/3 and gRPC. Complete one HTTP/3 unary call and match the response bytes and trailer status to the HTTP/2 call. Disable HTTP/3 and confirm no UDP socket is bound.

**Acceptance Scenarios**:

1. **Given** HTTP/3 and gRPC enabled, **When** a client sends one well-formed unary call over HTTP/3, **Then** the handler runs once and the response bytes and trailer status match the HTTP/2 result for the same message.
2. **Given** HTTP/3 left off and gRPC enabled, **When** the server starts, **Then** no UDP socket is bound and the HTTP/2 unary call still succeeds.
3. **Given** HTTP/3 enabled and gRPC left off, **When** a client sends a gRPC call over HTTP/3, **Then** it is not handled as gRPC and an ordinary HTTP/3 retrieval still returns its body.
4. **Given** both features enabled, **When** a TCP client sends HTTP/1.1 to the same port, **Then** the response is HTTP/1.1 and no gRPC call is created.

---

### User Story 3 - Refuse a bad call (Priority: P2)

A call that is not one uncompressed message does not run the handler. A second well-formed call on another connection still completes.

**Why this priority**: gRPC framing is easy to confuse with a raw body. Accepting a compressed flag, a second message, or a length that does not match would deliver the wrong bytes.

**Independent Test**: For each refusal, send the bad call and confirm the handler does not run. Then send one well-formed call and confirm it still returns the handler bytes.

**Acceptance Scenarios**:

1. **Given** a message marked compressed, **When** it arrives, **Then** the handler does not run and the client receives a non-success status.
2. **Given** two length-prefixed messages in one call, **When** they arrive, **Then** the handler does not run.
3. **Given** a length prefix that does not match the following bytes, **When** it arrives, **Then** the handler does not run.
4. **Given** a message one byte over the configured body limit, **When** it arrives, **Then** the handler does not run and a message of exactly that limit still runs the handler.
5. **Given** a path that is not `/Service/Method`, a method other than POST, or a content type other than the two accepted gRPC types, **When** it arrives on HTTP/2 or HTTP/3, **Then** the handler does not run as a gRPC call.

---

### Edge Cases

- The request message length is zero. The handler runs once with an empty message, and the response may also be empty.
- The handler returns a success status and an empty response. The client observes a success trailer and no response bytes.
- `grpc-timeout` is present. This wave does not cancel the handler. The header is visible with the other ordinary headers.
- The call arrives on HTTP/2 without a request for trailers. The handler does not run.
- HTTP/3 is on, gRPC is on, and the peer sends an ordinary retrieval. The retrieval still uses the normal handler. It is not parsed as a gRPC message.
- A refused call and a well-formed call are in flight on different connections. Only the well-formed call runs the handler.
- gRPC is compiled in and left off. The HTTP/1.1 acceptance suite passes, and no UDP socket is bound because of this feature.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-801**: gRPC MUST be off unless the operator turns it on. Off MUST NOT change HTTP/1.1 framing and MUST NOT bind a UDP socket.
- **FR-802**: With gRPC on, one unary call on cleartext HTTP/2 MUST run the existing handler once and return that response as one uncompressed message, with the status in trailing metadata.
- **FR-803**: The handler MUST see the decoded message as the body, the path as `/Service/Method`, and the transport version as HTTP/2 or HTTP/3. The length prefix MUST NOT be part of the body.
- **FR-804**: With HTTP/3 and gRPC both on, the same unary call over HTTP/3 MUST produce the same handler view and the same response bytes and trailer status as HTTP/2.
- **FR-805**: With HTTP/3 off, gRPC MUST NOT bind UDP. A TCP request to the listener MUST remain HTTP/1.1.
- **FR-806**: HTTP/1.1 MUST NOT be parsed as gRPC. A gRPC content type on HTTP/1.1 stays an ordinary HTTP/1.1 request.
- **FR-807**: The accepted content types are `application/grpc` and `application/grpc+proto`. Any other content type MUST NOT take the gRPC path.
- **FR-808**: The call path MUST be `/Service/Method` with both segments non-empty and with no query. Any other path MUST NOT run the handler as gRPC.
- **FR-809**: The call method MUST be POST. On HTTP/2 the client MUST request trailers. A missing trailer request on HTTP/2 MUST NOT run the handler.
- **FR-810**: Exactly one length-prefixed message is allowed. The length may be zero. A compressed message, a second message, or a length that does not match the bytes MUST NOT run the handler.
- **FR-811**: A message longer than the configured body limit MUST NOT run the handler. A message of exactly that limit MUST run the handler.
- **FR-812**: When the handler runs, the response status on the wire is success at the transport layer, and the gRPC status is trailing metadata. The default status is success. A status the handler sets is the status the client observes.
- **FR-813**: A refused gRPC call MUST NOT prevent a later well-formed call on another connection from completing.
- **FR-814**: This feature MUST NOT add a speed claim. The default ranking command stays the four HTTP/1.1 workloads.

### Key Entities

- **Call**: One POST to `/Service/Method` with one request message, one response message, and one trailer status. It exists only while the handler runs.
- **Message**: A flag, a byte length, and that many bytes. The flag must say uncompressed. The handler sees only the bytes.
- **Trailer status**: The numeric status delivered after the response message. Success is the default.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-801**: One unary HTTP/2 call returns the handler bytes and a success trailer, and the handler runs once.
- **SC-802**: The same message on HTTP/3, when HTTP/3 is enabled, returns those same bytes and that same trailer, and the handler runs once.
- **SC-803**: Each refused call in User Story 3 leaves the handler uncalled. A following well-formed call still returns the handler bytes.
- **SC-804**: With gRPC off, the existing HTTP/1.1 acceptance checks pass and this feature binds no UDP socket. With HTTP/3 off, gRPC binds no UDP socket.

## Assumptions

- Unary only. Client streaming, server streaming, and bidirectional streaming are out of scope. A second message is a refusal, not a stream.
- The handler receives and returns raw message bytes. Generating code from a schema, reflection, and JSON transcoding are out of scope.
- Only the uncompressed message form is accepted. A compressed flag is a refusal.
- `application/grpc` and `application/grpc+proto` are the only content types. gRPC-Web and other suffixes are out of scope.
- `grpc-timeout` is not enforced. The handler is not cancelled. The header is still visible.
- Deadlines, load balancing, retries, and a client library are out of scope.
- The HTTP/3 half requires a finished HTTP/3 server that can carry trailing metadata. Until that exists, only the HTTP/2 half can be implemented. This feature does not replace the HTTP/3 wave.
- HTTP/1.1, cleartext HTTP/2, and HTTP/3 stay on the listeners they already have. This feature does not add a port.
- No speed claim is made. gRPC stays outside the HTTP/1.1 ranking claim until it has its own measurement, and this wave does not add that measurement.
