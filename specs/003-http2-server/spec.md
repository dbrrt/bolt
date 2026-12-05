# Feature Specification: Cleartext HTTP/2 Server

**Feature Branch**: `003-http2-server`

**Created**: 2026-12-04

**Status**: Draft

**Input**: User description: "Add HTTP/2 support and plan it as the next wave after HTTP/1.1. HTTP/3 over QUIC is the wave after this one."

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Serve one cleartext HTTP/2 request with the existing handler (Priority: P1)

A service author keeps the handler they already wrote. A client opens a cleartext connection, announces HTTP/2 by prior knowledge, and sends one retrieval. The handler runs once and sees the method, target, headers, and body. The client receives the status, headers, and body the handler chose, tied to that request.

**Why this priority**: Without a single successful request, HTTP/2 support does not exist. Reusing the handler is the reason an author turns the feature on.

**Independent Test**: Open one cleartext connection, send the HTTP/2 connection preface and one well-formed retrieval, and confirm the handler ran once and the response body is the one the handler set.

**Acceptance Scenarios**:

1. **Given** a service with the existing handler, **When** a client completes the HTTP/2 connection preface and sends one well-formed retrieval for a fixed short body, **Then** the client receives that status and that exact body on the same stream.
2. **Given** a handler that reads the method, target, and a request header, **When** the client sends those fields as HTTP/2 pseudo-headers and headers, **Then** the handler observes the same method, target, and header value it would have observed for the equivalent HTTP/1.1 request.
3. **Given** a handler that sets a status, headers, and a body, **When** the response is written, **Then** the client observes that status and body, and does not observe a connection-level or transfer-encoding header the handler did not set.
4. **Given** the handler returns, **When** the client sends a second retrieval on a new stream of the same connection, **Then** the second response matches the second request and contains no leftover bytes from the first.

---

### User Story 2 - Leave HTTP/1.1 on the same listener alone (Priority: P1)

A client that speaks HTTP/1.1 to the same address receives the HTTP/1.1 behavior already specified. A client that opens with a TLS handshake, or with a broken HTTP/2 announcement, is refused on that connection. Those bytes are never accepted as a successful HTTP/1.1 request.

**Why this priority**: The published HTTP/1.1 workloads are the current speed claim. HTTP/2 has to arrive without changing their results or their rejection rules.

**Independent Test**: Repeat the existing HTTP/1.1 acceptance scenarios against a server that also contains this feature. Separately, send a TLS client hello and a truncated HTTP/2 preface and confirm each connection is refused.

**Acceptance Scenarios**:

1. **Given** the published HTTP/1.1 acceptance scenarios, **When** they run against a build that includes this feature, **Then** every scenario still passes with the same responses.
2. **Given** a client that sends an HTTP/1.1 request to the listening address, **When** the server answers, **Then** the response is an HTTP/1.1 response and the HTTP/2 machinery does not run for that connection.
3. **Given** a client that begins with a TLS client hello, **When** the server reads it, **Then** the connection is refused and no handler runs.
4. **Given** a client that sends only part of the HTTP/2 preface and then stops past the idle limit, **When** the limit expires, **Then** the connection closes and the partial bytes are not parsed as a request.

---

### User Story 3 - Reject illegal HTTP/2 framing (Priority: P1)

A client sends a frame, a header block, or a stream identifier that HTTP/2 forbids. The server refuses that stream or the whole connection with a defined error, and does not call the handler for the bad request. Other connections are unaffected.

**Why this priority**: A second protocol that guesses on bad framing would violate the same correctness rule HTTP/1.1 already follows.

**Independent Test**: Send each malformed case below on its own connection and confirm the handler does not run for that request and the peer receives a stream error or a connection error.

**Acceptance Scenarios**:

1. **Given** a frame larger than the negotiated maximum frame size, **When** the server reads it, **Then** the connection ends with a connection error and the handler does not run.
2. **Given** a client that opens a stream with an even stream identifier, or sends application data on stream 0, **When** the server reads that frame, **Then** the connection ends with a connection error.
3. **Given** a header block that is not valid compressed header data, or that omits a required pseudo-header, **When** the server reads it, **Then** that stream or the connection is refused and the handler does not run.
4. **Given** a header block one byte over the published header limit, **When** the server reads it, **Then** the request is refused. A header block exactly at the limit is delivered if it is otherwise well-formed.
5. **Given** a request body one byte over the published body limit, **When** the server reads it, **Then** the request is refused and the extra bytes are not delivered to the handler.
6. **Given** two connections where only the second is malformed, **When** both have been read, **Then** the first connection's response is still correct.

---

### User Story 4 - Several streams on one connection (Priority: P2)

A client starts several requests on one connection before reading their responses. The server runs the handler once per well-formed request, one request at a time on that connection, and returns each response on the stream that carried the request. The client cannot force the server to store an unbounded amount of request data.

**Why this priority**: Multiplexing is the reason to speak HTTP/2. It comes after a single stream is correct, because a wrong single stream makes a multiplexed connection wrong too.

**Independent Test**: Start three retrievals with distinct targets on one connection without reading, then read the responses and match each body to its target.

**Acceptance Scenarios**:

1. **Given** three well-formed streams with distinct targets, **When** the client reads the connection, **Then** three responses arrive, each on its own stream, and each body matches its target.
2. **Given** a client that sends more request body than the server has allowed, **When** the excess arrives, **Then** the server does not accept those bytes until it grants more credit, and it does not grow storage without a bound to hold them.
3. **Given** a client that cancels a stream before the handler runs, **When** the cancel is read, **Then** the handler does not run for that stream and other streams on the connection still complete.
4. **Given** more concurrent streams than the server's published maximum, **When** the extra stream arrives, **Then** that stream is refused and streams already under the maximum still complete.

---

### User Story 5 - Deliver a submitted body (Priority: P2)

A client submits a body at or under the published body limit. The handler sees those exact bytes before the response is sent. Framing around the body stays inside the server.

**Why this priority**: Retrieval-only HTTP/2 is not enough for the submission method the library already accepts on HTTP/1.1.

**Independent Test**: Submit a known body under the limit and confirm the handler observes those bytes. Submit one byte over the limit and confirm refusal.

**Acceptance Scenarios**:

1. **Given** a submission whose body is at or under the published limit, **When** the handler runs, **Then** the handler sees exactly the bytes the client sent.
2. **Given** a submission whose declared length disagrees with the bytes actually sent, **When** the server finishes the stream, **Then** the request is refused and the handler does not see a successful body.
3. **Given** a header-only retrieval, **When** the handler sets a body, **Then** the client receives the headers and the length it would have received for a normal retrieval, and receives no body bytes.

---

### User Story 6 - Show that HTTP/1.1 did not slow down (Priority: P3)

An operator re-runs the published HTTP/1.1 ranking. The existing leads still hold. A separate HTTP/2 measurement procedure prints requests per second and latency percentiles for a published cleartext HTTP/2 workload, and names the command that reproduces it. That report is a measurement. It becomes a speed claim only after a comparison set is published for it.

**Why this priority**: The constitution allows a new protocol only with its own measurement and only when the existing claim is intact. The measurement is meaningless until the serving and rejection stories are true.

**Independent Test**: Run the existing ranking procedure and the new HTTP/2 measurement command. Confirm the HTTP/1.1 report still satisfies the existing lead rules, and the HTTP/2 report names its workload and command.

**Acceptance Scenarios**:

1. **Given** the published HTTP/1.1 ranking procedure, **When** an operator runs it on a build that includes this feature, **Then** the four existing workloads still meet their published lead and tail-latency rules.
2. **Given** the published HTTP/2 measurement procedure, **When** an operator runs it once as documented, **Then** the report lists requests per second and the 50th and 99th percentile latency for the cleartext one-stream workload and the multiplexed workload.
3. **Given** an HTTP/2 report that does not name a comparison set, **When** a reader checks it, **Then** the report is a measurement and is not presented as a speed claim.

---

### Edge Cases

- The connection preface arrives in several reads. The server waits until the preface is complete or the idle limit expires. A preface that diverges from the required bytes is refused.
- Settings that must be acknowledged are not treated as active before the acknowledgement. A maximum frame size below the protocol minimum is a connection error.
- An unknown frame type is ignored. A frame type this feature does not implement and that the protocol forbids from a client (a promised push) ends the connection.
- Priority information sent by the client is ignored. Responses are still matched to the correct stream.
- A header block split across several frames is assembled and then judged against the header limit. Trailing headers after the body are consumed and are not a new request. They are not shown to the handler.
- `Connection` and `Transfer-Encoding` on an HTTP/2 request are refused. A scheme other than cleartext `http` is refused on this feature.
- The handler asks the connection to close. The server finishes the responses it has already started, refuses new streams, and then closes.
- A client disconnects mid-request or mid-response. Only that connection is dropped.
- A ping receives a matching acknowledgement.
- The client announces it will close. Streams at or below the announced last stream still finish when they are well-formed. A new stream above that identifier is refused.
- Window credit of zero length is a stream error on a stream and a connection error on the connection.
- The server never pushes a response the client did not request.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-301**: A service author MUST be able to serve a well-formed cleartext HTTP/2 request with the same handler they use for HTTP/1.1, without writing a second handler.
- **FR-302**: The handler MUST observe method, target, headers, and the decoded body. Pseudo-headers MUST be presented as that method, target, and authority, not as ordinary headers the handler has to decode.
- **FR-303**: The server MUST answer retrieval, header-only retrieval, and submission on HTTP/2 under the same method policy as HTTP/1.1, including the switch that admits the extended methods.
- **FR-304**: Header-only retrieval MUST send no body.
- **FR-305**: A cleartext connection that begins with the HTTP/2 connection preface MUST be served as HTTP/2. A connection that begins as HTTP/1.1 MUST stay on the HTTP/1.1 behavior.
- **FR-306**: The published HTTP/1.1 acceptance scenarios MUST still pass after this feature is added.
- **FR-307**: A TLS client hello on this listener MUST be refused. No handler runs.
- **FR-308**: The server MUST reject a frame larger than the negotiated maximum, a frame that violates stream-identifier rules, and a header block that does not decompress or that omits a required pseudo-header.
- **FR-309**: The server MUST enforce the published header limit and body limit. One byte over either limit MUST be refused. The exact limit MUST be accepted when the request is otherwise well-formed.
- **FR-310**: A refused HTTP/2 request MUST NOT call the handler, and MUST NOT change the responses of other connections.
- **FR-311**: Several well-formed streams on one connection MUST each receive their own handler call and their own response on that stream.
- **FR-312**: On one connection the handler MUST run one request at a time. Request slices MUST remain valid until that handler call returns, and MUST NOT be valid after it returns.
- **FR-313**: The server MUST apply stream and connection flow control so that unread request data is bounded by the credit the server has granted.
- **FR-314**: A stream cancelled before the handler runs MUST NOT run the handler. Other streams on that connection MUST still be able to complete.
- **FR-315**: Streams beyond the published concurrent-stream maximum MUST be refused without failing streams already accepted.
- **FR-316**: A submitted body at or under the limit MUST be exactly the bytes the handler sees. A length that disagrees with the bytes sent MUST be refused.
- **FR-317**: The server MUST NOT emit a pushed stream. A client push promise MUST end the connection.
- **FR-318**: The server MUST answer a ping and MUST honor a peer announcement that the connection is closing, finishing already-accepted streams and refusing new ones.
- **FR-319**: Connection-specific headers and a non-cleartext scheme MUST be refused on this feature.
- **FR-320**: The published HTTP/1.1 ranking MUST still satisfy its lead and tail-latency rules on a build that includes this feature.
- **FR-321**: The project MUST publish an HTTP/2 measurement procedure that names the workload, the machine class, and the reproducing command, and reports requests per second and the 50th and 99th percentile latency. Until that procedure names a comparison set, its report MUST NOT be presented as a speed claim.
- **FR-322**: The same acceptance scenarios MUST pass on the ranking platform and on the secondary desktop platform.

### Key Entities

- **HTTP/2 connection**: One cleartext client session that began with the connection preface. It carries settings, flow-control credit, and zero or more streams.
- **Stream**: One request and its response. Identified by the client. Cancelled, refused, or completed independently of other streams, except when the whole connection is refused.
- **Header block**: The compressed headers of one request, including the pseudo-headers that become method, target, and authority. Bounded by the published header limit.
- **Flow-control credit**: The amount of request or response data the peer has allowed. Data beyond that credit is not accepted into unbounded storage.
- **Handler call**: One invocation of the existing handler for one well-formed request. At most one call is active on a connection.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-301**: A client that sends one well-formed cleartext HTTP/2 retrieval receives the handler's exact body on the first attempt.
- **SC-302**: In the published malformed-framing set, zero cases call the handler or leave a later request parsed from the refused bytes.
- **SC-303**: Three multiplexed retrievals with distinct targets produce three responses, each matched to its own target, in a single run and across a repeated run of at least 100 such batches with zero mismatches.
- **SC-304**: Every HTTP/1.1 acceptance scenario still passes on the ranking platform and on the secondary desktop platform.
- **SC-305**: A re-run of the published HTTP/1.1 ranking still meets that specification's lead and 99th-percentile rules on all four workloads.
- **SC-306**: The HTTP/2 measurement report names the workload, the machine class, and the command. A reader can see that it is not a speed claim when no comparison set is listed.
- **SC-307**: A service author who already has a working HTTP/1.1 handler enables this feature without writing a second callback, and the first well-formed HTTP/2 retrieval returns the body that handler already returns.

## Assumptions

- The audience is the same service author and ranking operator as the HTTP/1.1 specification. This feature adds a protocol on the existing listener. It does not add a new public handler shape.
- "Cleartext HTTP/2" means prior knowledge: the client starts with the connection preface on TCP. Negotiating HTTP/2 by upgrading an HTTP/1.1 connection is out of scope.
- TLS, HTTPS, and HTTP/2 negotiated by an application-layer protocol identifier are out of scope. They are a later wave. A TLS client hello is refused.
- HTTP/3 over QUIC is the following wave (`specs/004-http3-quic/spec.md`), not part of this feature.
- A later wave after HTTP/3 may add TLS on TCP so browsers can reach HTTP/2, and may add a client role. Neither is required to finish this feature.
- The handler still runs synchronously, one call at a time per connection. Concurrent handler calls on one connection are out of scope.
- Server push, WebSocket, extended connect, trailing headers visible to the handler, and client priority scheduling are out of scope. Priority frames are accepted and ignored. Push promises from a client close the connection.
- The published header limit (8,192 bytes), body limit (1,048,576 bytes), and idle limit (60 seconds) are the same limits as HTTP/1.1 unless the operator tightens them.
- The default concurrent-stream maximum is 128. The operator can lower it. Raising it without a bound is not offered.
- Informational `100-continue` responses are not generated for HTTP/2. The handler sees a complete body, or the request is refused.
- The HTTP/2 measurement workloads are: one stream at a time, reused connection, short plaintext; and many streams in parallel on reused connections, short plaintext. They are measurements, not a new speed claim, until a comparison set is written down.
- No new comparison members are added to the HTTP/1.1 ranking by this feature.
