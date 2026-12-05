# Feature Specification: HTTP/3 over QUIC

**Feature Branch**: `004-http3-quic`

**Created**: 2026-12-04

**Status**: Draft

**Input**: User description: "Add HTTP/3 over QUIC as the wave after cleartext HTTP/2. Plan the waves that follow."

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Serve one HTTP/3 request with the existing handler (Priority: P1)

A service author turns HTTP/3 on and supplies a certificate and private key. A client completes a QUIC handshake to the same port number on UDP and sends one retrieval. The handler they already use runs once. The client receives the status and body the handler chose.

**Why this priority**: HTTP/3 has no cleartext mode. A finished handshake plus one request is the smallest useful server.

**Independent Test**: Enable the feature with a test certificate, complete one handshake from a test client, send one retrieval, and confirm the handler body comes back on that stream.

**Acceptance Scenarios**:

1. **Given** HTTP/3 enabled with a certificate and key, **When** a client completes the handshake and sends one well-formed retrieval, **Then** the client receives the handler's status and exact body.
2. **Given** a handler written for HTTP/1.1, **When** the same handler serves this request, **Then** it sees the method, target, headers, and body, and the author does not register a second callback.
3. **Given** HTTP/3 left at its default of off, **When** a client sends a UDP datagram to the server port, **Then** the server has no UDP socket for it and the TCP listener behaves as it did before this feature.

---

### User Story 2 - Refuse bad handshakes and bad HTTP/3 framing (Priority: P1)

A client that fails the handshake, exceeds the amplification budget, or sends an illegal HTTP/3 frame is refused on that connection. The handler does not run for the bad request. Other connections keep their responses.

**Why this priority**: QUIC is encrypted and datagram-based. Accepting ambiguous packets, or answering them with a large reply, is a correctness and abuse failure.

**Independent Test**: Replay each refusal case (bad handshake, amplification attempt, illegal frame, header block over the limit) and confirm the handler does not run and a quiet or explicitly closed connection is the only effect.

**Acceptance Scenarios**:

1. **Given** a handshake that does not authenticate, **When** the server processes it, **Then** no request is delivered to the handler.
2. **Given** a new sender that has transmitted only a small datagram, **When** the server replies before the handshake completes, **Then** the reply stays within three times the bytes received from that sender.
3. **Given** an HTTP/3 frame or header block the protocol rejects, **When** the server reads it, **Then** that request does not call the handler.
4. **Given** a header block or body one byte over the published limit, **When** the server reads it, **Then** the request is refused. The exact limit is accepted when the request is otherwise well-formed.
5. **Given** a second, well-formed connection beside a refused one, **When** both proceed, **Then** the well-formed connection still receives its response.

---

### User Story 3 - Several streams, with backpressure (Priority: P2)

A client starts several requests on one QUIC connection. Each well-formed request runs the handler once, one at a time on that connection, and the response returns on the matching stream. The client cannot force unbounded buffering.

**Why this priority**: Stream multiplexing is the part of HTTP/3 authors actually use. It follows a correct single-stream handshake.

**Independent Test**: Send three retrievals with distinct targets on one connection and match each response body to its target. Send a body larger than the granted credit and confirm the excess is not stored without bound.

**Acceptance Scenarios**:

1. **Given** three well-formed streams with distinct targets, **When** the client reads the responses, **Then** each body matches its target.
2. **Given** a cancelled stream before the handler runs, **When** the cancel is processed, **Then** the handler does not run for that stream and the other streams still complete.
3. **Given** more concurrent streams than the published maximum, **When** the extra stream is opened, **Then** it is refused and accepted streams still complete.
4. **Given** request data beyond granted credit, **When** it arrives, **Then** the server does not accept it into unbounded storage.

---

### User Story 4 - Keep the TCP servers unchanged (Priority: P1)

With HTTP/3 enabled or disabled, the published HTTP/1.1 behavior still holds. Cleartext HTTP/2, once present, still holds. UDP handling does not run on the TCP request path.

**Why this priority**: HTTP/3 is a new listener. It is not allowed to slow or reinterpret the workloads the project already claims.

**Independent Test**: Run the HTTP/1.1 acceptance scenarios with HTTP/3 compiled in and left off. Run them again with HTTP/3 enabled on a spare port and confirm the TCP scenarios still pass.

**Acceptance Scenarios**:

1. **Given** HTTP/3 support present and left off, **When** the HTTP/1.1 acceptance scenarios run, **Then** they pass with the same responses as before this feature.
2. **Given** HTTP/3 enabled, **When** a client sends an HTTP/1.1 request on TCP to the same port number, **Then** the response is HTTP/1.1 and no QUIC state is created for that TCP connection.
3. **Given** the published HTTP/1.1 ranking, **When** it is re-run with this feature included and HTTP/3 left off, **Then** the four workloads still meet their lead and tail-latency rules.

---

### User Story 5 - Publish an HTTP/3 measurement (Priority: P3)

An operator runs a published HTTP/3 measurement. The report names the workload, the machine class, and the command, and lists requests per second and latency percentiles. It is a measurement until it names a comparison set. The HTTP/1.1 ranking is unchanged.

**Why this priority**: A new protocol needs its own numbers, and those numbers are not a speed claim by default.

**Independent Test**: Run the documented command and read the report. Confirm the workload name, the machine class, and the command are present.

**Acceptance Scenarios**:

1. **Given** the published HTTP/3 measurement procedure, **When** an operator runs it once, **Then** the report lists requests per second and the 50th and 99th percentile latency for one-stream and multi-stream short-plaintext workloads.
2. **Given** a report with no comparison set, **When** a reader checks it, **Then** it is not presented as a speed claim.

---

### Edge Cases

- Datagrams for an unknown connection are dropped. The server does not send a large reply to an unverified source.
- The client's first flight is replayed. The server completes at most one handshake for it and does not run the handler twice for the same early data. Early data before the handshake finishes is not delivered to the handler.
- The peer moves to a new network path. This feature keeps the original path. A path change fails the connection closed rather than migrating it.
- Packet loss and reordering on the test double still deliver each accepted stream body exactly once, in order, to the handler.
- A stream reset mid-body before the handler runs does not call the handler.
- The client sends a protocol identifier other than HTTP/3. The connection is refused.
- Settings that exceed the header or body policy are clamped to the published limits. The client observes the clamped values.
- The idle limit expires with a handshake or a request still incomplete. The connection is discarded and no later datagram is parsed as that request.
- The certificate or key is missing or unreadable when HTTP/3 is turned on. The server fails to start and does not listen partially.
- A shutdown finishes streams already in the handler and then closes. New streams after shutdown are refused.
- Datagrams larger than the path allows are not accepted as a single request body in place of flow control.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-401**: HTTP/3 MUST be off unless the operator turns it on. The default MUST NOT bind a UDP socket.
- **FR-402**: Turning HTTP/3 on MUST require a certificate and private key. If either cannot be read, startup MUST fail before serving.
- **FR-403**: When HTTP/3 is on, the server MUST accept QUIC version 1 on UDP at the same address and port number as the TCP listener.
- **FR-404**: A well-formed HTTP/3 retrieval and a well-formed submission MUST run the same handler as HTTP/1.1, one call at a time per connection, with method, target, headers, and the decoded body.
- **FR-405**: The method policy MUST match HTTP/1.1, including the switch that admits extended methods.
- **FR-406**: Header-only retrieval MUST send no body.
- **FR-407**: A failed handshake MUST NOT call the handler.
- **FR-408**: Before the handshake completes, bytes sent toward an unverified source MUST stay within three times the bytes received from that source.
- **FR-409**: Early data MUST NOT be delivered to the handler.
- **FR-410**: Illegal HTTP/3 framing, a bad header block, and a request over the published header or body limit MUST be refused without calling the handler.
- **FR-411**: Several well-formed streams MUST each receive one handler call and one matching response. A cancel before the handler runs MUST skip the handler. Streams above the published concurrent maximum MUST be refused.
- **FR-412**: Flow control MUST bound how much request data the server accepts.
- **FR-413**: A connection that changes path MUST be closed. The server MUST NOT continue it on the new path.
- **FR-414**: Accepted stream data MUST be delivered to the handler exactly once and in order, including across loss and reordering on the test double.
- **FR-415**: Datagrams for an unknown connection MUST be dropped.
- **FR-416**: With HTTP/3 left off, the published HTTP/1.1 acceptance scenarios and ranking rules MUST still pass. With HTTP/3 on, TCP HTTP/1.1 on the same port number MUST still behave as HTTP/1.1.
- **FR-417**: The project MUST publish an HTTP/3 measurement procedure naming the workload, the machine class, and the command, with requests per second and the 50th and 99th percentile latency. Without a comparison set the report MUST NOT be presented as a speed claim.
- **FR-418**: The same acceptance scenarios MUST pass on the ranking platform and on the secondary desktop platform.

### Key Entities

- **QUIC connection**: One client session on UDP, identified by a connection identifier, with handshake state, encryption keys for the current phase, and streams.
- **QUIC path**: The source address the handshake was verified on. This feature has one path per connection.
- **HTTP/3 stream**: One request and response on a QUIC stream. Independent of other streams except when the connection closes.
- **Certificate material**: The certificate and private key the operator supplies. Required to start when HTTP/3 is on.
- **Credit**: Bytes of data the peer is allowed to send. Excess is not stored without a bound.
- **Handler call**: One invocation of the existing handler. Request slices last until that call returns.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-401**: With a test certificate, a client completes a handshake and one retrieval, and the first response body equals the handler body.
- **SC-402**: In the published refusal set (bad handshake, amplification, illegal frame, oversize headers, oversize body), zero cases call the handler.
- **SC-403**: During an incomplete handshake, measured reply bytes stay at or below three times the bytes received from that sender.
- **SC-404**: Three multiplexed retrievals match their targets across at least 100 batches with zero mismatches. A lossy test double delivers each accepted body once, in order.
- **SC-405**: With HTTP/3 off, every HTTP/1.1 acceptance scenario passes, and a re-run of the HTTP/1.1 ranking still meets that specification's lead and 99th-percentile rules.
- **SC-406**: The HTTP/3 measurement report names workload, machine class, and command. A report without a comparison set is not presented as a speed claim.
- **SC-407**: An author with a working HTTP/1.1 handler turns the feature on, provides a certificate and key, and serves one HTTP/3 retrieval without a second callback.

## Assumptions

- Cleartext HTTP/2 (`specs/003-http2-server/spec.md`) is the previous wave. This feature does not require it at runtime. Both waves share the same handler. Implementing this wave before that one is allowed only if the handler contract from the HTTP/1.1 specification is the contract this wave uses.
- QUIC version 1 is the only version accepted. HTTP/3 is the only application protocol accepted on it.
- The handshake uses TLS 1.3 as QUIC defines it. That is part of this feature because HTTP/3 has no cleartext. A general TLS terminator for TCP, used by browsers for HTTPS and for HTTP/2, is a later wave and is not sufficient by itself for QUIC.
- The certificate is provided by the operator. Issuing or renewing certificates is out of scope. Tests ship a local fixture.
- Default concurrent streams: 128. Header limit 8,192 bytes. Body limit 1,048,576 bytes. Idle limit 60 seconds. Same published limits as HTTP/1.1.
- One handler call at a time per connection. Connection migration, early data delivered to the handler, a retry packet for address validation, connection-identifier rotation, unreliable datagrams, and WebTransport are out of scope.
- Unknown connection identifiers are dropped. That is the amplification policy for packets that are not part of a known handshake.
- Congestion control starts as the simple loss-based controller. A more aggressive controller is allowed later only when a measurement shows it ahead on the published HTTP/3 workloads.
- The measurement workloads match the HTTP/2 wave: reused connection, one stream, short plaintext; and reused connection, many streams, short plaintext. They are not a speed claim until a comparison set is published.
- IPv4 only, matching the current listener.

### Waves after this one

Specified separately. None of them is required to finish HTTP/3.

- **TCP TLS** ([spec](../005-tcp-tls/spec.md)): HTTPS for HTTP/1.1, and HTTP/2 negotiated on TLS. Depends on cleartext HTTP/2 for the application protocol. Does not replace the QUIC handshake.
- **Client role** ([spec](../006-client-api/spec.md)): open a connection and send a request. This wave's private test client is not that API.
- **QUIC extensions** ([spec](../007-quic-extensions/spec.md)): path migration, early data delivered to the handler, and a narrow WebTransport session. Each has its own conformance tests. This wave replaces the "close on path change" and "do not deliver early data" rules above.
