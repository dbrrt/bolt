# Feature Specification: QUIC Extensions

**Feature Branch**: `007-quic-extensions`

**Created**: 2026-12-05

**Status**: Draft

**Input**: User description: "Plan the QUIC wave after a finished HTTP/3 server: path migration, early data delivered to the handler, and WebTransport. Each one has its own conformance tests."

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Continue a connection on a new path (Priority: P1)

A client that has finished the HTTP/3 handshake moves to a new source address. The server proves it still holds the connection, then accepts the next request from that address. A peer that cannot prove it is the same connection is refused. The HTTP/1.1 listener is uninvolved.

**Why this priority**: The HTTP/3 wave closes a connection when the source address changes. Migration is the replacement for that rule, and it is the smallest extension that makes a moving client work.

**Independent Test**: Complete a handshake, change the source address, complete the path check, send one retrieval, and confirm the handler body. Repeat the address change without a valid proof and confirm the handler does not run for that peer.

**Acceptance Scenarios**:

1. **Given** a finished handshake, **When** the client moves to a new address and completes the path check, **Then** a retrieval on the new address returns the handler body and the connection stays up.
2. **Given** a new address that does not complete the path check, **When** a request arrives from it, **Then** the handler does not run for that address and the original path still answers.
3. **Given** bytes sent toward the new address before the path check completes, **When** they are counted, **Then** they stay within three times the bytes received from that address.
4. **Given** HTTP/3 left off, **When** this feature is compiled in, **Then** no UDP socket is bound and the HTTP/1.1 listener is unchanged.

---

### User Story 2 - Deliver early data once (Priority: P2)

A client repeats a previous connection and includes a request in the first flight. After the handshake succeeds, the handler runs once and the client receives the response. A replay of that same first flight does not run the handler again.

**Why this priority**: The HTTP/3 wave discards early data. Delivering it is useful only after the server can recognize a replay. That is a separate conformance set from migration.

**Independent Test**: Send one early-data retrieval and confirm a single handler call and the response. Replay the same flight and confirm the handler is not called a second time.

**Acceptance Scenarios**:

1. **Given** a resumed connection with a well-formed early retrieval, **When** the handshake succeeds, **Then** the handler runs once and the response body equals the handler body.
2. **Given** the same early flight replayed, **When** the server sees it again, **Then** the handler does not run for the replay.
3. **Given** early data that is not a well-formed request, **When** the handshake succeeds, **Then** the handler does not run and the connection follows the HTTP/3 refusal rules.
4. **Given** early data on a connection the server has never completed, **When** it arrives, **Then** it is not delivered to the handler.

---

### User Story 3 - Open one WebTransport session (Priority: P3)

An operator turns WebTransport on beside HTTP/3. A client that has finished the handshake opens one session, sends one stream of bytes, and sends one datagram. The session callback receives both. With the feature off, the same client is refused and ordinary HTTP/3 retrievals still work.

**Why this priority**: WebTransport is a different kind of session from an HTTP request. It waits until migration and early data have their own tests, and the first slice is one session, one stream, and one datagram.

**Independent Test**: With the feature on, open one session, exchange one stream payload and one datagram, and confirm both arrive. With the feature off, confirm the session is refused and a normal HTTP/3 retrieval still returns the handler body.

**Acceptance Scenarios**:

1. **Given** WebTransport enabled, **When** a client opens one session and sends a stream payload and a datagram, **Then** the session callback receives that payload and that datagram once each.
2. **Given** WebTransport left off, **When** a client attempts a session, **Then** the session is refused and the HTTP/3 handler still serves a normal retrieval on that connection.
3. **Given** a second session above the published maximum of one for this wave, **When** it is opened, **Then** it is refused and the first session still receives its data.
4. **Given** a datagram larger than the published cap, **When** it arrives, **Then** it is refused and the session stream still delivers its payload.

---

### Edge Cases

- The client migrates twice. Each new address must pass its own path check. An older address is not required to keep working after a newer one is verified.
- The path check is unanswered until the idle limit. The new address is discarded. The verified address still serves.
- Early data arrives, then the handshake fails. The handler does not run.
- Early data and a normal request on the same resumed connection both well-formed. The handler runs once for the early request and once for the later request. The replay rule applies only to the early flight.
- WebTransport is on, but the peer speaks ordinary HTTP/3. Retrievals still use the HTTP/3 handler. The session callback is not invoked.
- The session stream resets before the callback reads it. The callback is not invoked for that stream, and the datagram path for that session closes.
- HTTP/3 is off. None of these stories bind UDP or accept a datagram.
- A path change, an early-data replay, and a refused session do not change bytes on the TCP listener.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-701**: This feature MUST require a finished HTTP/3 server. With HTTP/3 left off, it MUST NOT bind UDP and MUST NOT change the TCP listener.
- **FR-702**: After a finished handshake, a peer that changes source address MUST be able to continue the connection once it completes the path check. Until the check completes, the new address MUST NOT receive request data into the handler.
- **FR-703**: Bytes sent to an unverified new address MUST stay within three times the bytes received from that address.
- **FR-704**: A new address that fails or abandons the path check MUST NOT replace the verified path. The verified path MUST keep serving.
- **FR-705**: Early data MUST be delivered to the HTTP/3 handler only after the handshake succeeds, and only when it is a well-formed request.
- **FR-706**: A replay of an early flight that already delivered a request MUST NOT call the handler again.
- **FR-707**: Early data on a connection the server has not completed before MUST NOT be delivered.
- **FR-708**: WebTransport MUST be off unless the operator turns it on. Off MUST refuse a session and MUST still serve ordinary HTTP/3 retrievals.
- **FR-709**: With WebTransport on, one session MUST be able to deliver one stream payload and one datagram to a session callback, each once.
- **FR-710**: A second simultaneous session, and a datagram over the published cap, MUST be refused without dropping the accepted session's stream payload.
- **FR-711**: Each of path migration, early data, and WebTransport MUST have its own conformance set. A failure in one set MUST be identifiable without reading the others.
- **FR-712**: With HTTP/3 left off, the published HTTP/1.1 acceptance scenarios and ranking rules MUST still pass.
- **FR-713**: The same acceptance scenarios MUST pass on the ranking platform and on the secondary desktop platform.

### Key Entities

- **Verified path**: The source address that has passed the handshake or a later path check. One verified path serves the connection.
- **Path check**: The exchange that proves a new source address holds the connection before the server treats it as verified.
- **Early flight**: Request bytes that arrive before the resumed handshake finishes. Delivered at most once, and only after success.
- **WebTransport session**: One accepted session on an HTTP/3 connection. This wave allows one at a time.
- **Session callback**: The function the operator registers for session bytes. It is not the HTTP request handler.
- **Datagram cap**: The largest datagram this wave accepts for a session. Excess is refused.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-701**: After a handshake and a verified address change, one retrieval on the new address returns the handler body. An unverified address change produces zero handler calls.
- **SC-702**: During an unverified address change, measured reply bytes stay at or below three times the bytes received from that address.
- **SC-703**: One early-data retrieval produces one handler call and the handler body. One replay of that flight produces zero further handler calls.
- **SC-704**: With WebTransport on, one session delivers one stream payload and one datagram exactly once. With it off, the session attempt is refused and one ordinary HTTP/3 retrieval still returns the handler body.
- **SC-705**: With HTTP/3 off, every HTTP/1.1 acceptance scenario passes, and a re-run of the HTTP/1.1 ranking still meets that specification's lead and 99th-percentile rules.
- **SC-706**: The three conformance sets can be run separately. Each set's pass or failure is visible on its own.

## Assumptions

- HTTP/3 ([spec](../004-http3-quic/spec.md)) is implemented before this wave. Where that spec says a path change closes the connection, this wave replaces that rule with the path check. Where it says early data is not delivered, this wave replaces that rule with one-time delivery after a successful handshake.
- The path check is the standard QUIC path challenge and response. Retry packets and connection-identifier rotation beyond what migration needs are out of scope.
- Early data uses the resumption ticket from a connection this server completed. Tickets are held only as long as needed to recognize a replay. A ticket store that survives process restart is out of scope.
- WebTransport means one session opened with the HTTP/3 extended connect mechanism, one bidirectional stream, and one datagram. Pooling, unidirectional streams, and more than one simultaneous session are out of scope. The datagram cap is 1,200 bytes, matching a single QUIC datagram that still fits a typical packet.
- The session callback is separate from the HTTP handler. Ordinary retrievals do not invoke it.
- No new HTTP/1.1 or cleartext HTTP/2 behavior is in this wave.
- IPv4 only, matching the HTTP/3 listener.
- This wave does not add a speed claim. HTTP/3 measurements stay on the HTTP/3 procedure.

### Waves around this one

- TCP TLS ([spec](../005-tcp-tls/spec.md)) and the client ([spec](../006-client-api/spec.md)) are independent. This wave does not wait for them and they do not wait for this wave.
- A public HTTP/3 client is not part of this wave.
