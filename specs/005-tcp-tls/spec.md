# Feature Specification: TCP TLS

**Feature Branch**: `005-tcp-tls`

**Created**: 2026-12-05

**Status**: Draft

**Input**: User description: "Plan the wave after HTTP/3: HTTPS on the TCP listener, and HTTP/2 negotiated with ALPN, so a browser can reach cleartext HTTP/2 without prior knowledge."

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Serve HTTPS with the existing handler (Priority: P1)

A service author turns TLS on and supplies a certificate and private key. A client completes a TLS handshake on the TCP port and sends one HTTP/1.1 retrieval. The handler they already use runs once. The client receives the status and body the handler chose.

**Why this priority**: Encrypted HTTP/1.1 is the smallest useful TLS server. Browsers and curl can reach it without a second callback.

**Independent Test**: Enable TLS with a test certificate, complete one handshake, send one retrieval, and confirm the handler body comes back.

**Acceptance Scenarios**:

1. **Given** TLS enabled with a certificate and key, **When** a client completes the handshake and sends one well-formed HTTP/1.1 retrieval, **Then** the client receives the handler's status and exact body.
2. **Given** a handler written for cleartext HTTP/1.1, **When** the same handler serves this request, **Then** it sees the method, target, headers, and body, and the author does not register a second callback.
3. **Given** TLS left at its default of off, **When** a client sends today's cleartext HTTP/1.1 request, **Then** the response matches the behavior from before this feature, including refusal of a TLS client hello.

---

### User Story 2 - Negotiate HTTP/2 on the same handshake (Priority: P1)

A client that offers HTTP/2 during the handshake receives HTTP/2, then sends one retrieval. A client that offers only HTTP/1.1, or offers nothing, receives HTTP/1.1. The handler is still the same callback.

**Why this priority**: The reason for this wave is that a browser can use the HTTP/2 server without sending the cleartext preface first.

**Independent Test**: Complete two handshakes against one TLS listener. One offers HTTP/2 and receives an HTTP/2 response. One does not, and receives an HTTP/1.1 response. Both bodies match the handler.

**Acceptance Scenarios**:

1. **Given** a client that offers HTTP/2 and HTTP/1.1, **When** the handshake completes, **Then** the selected protocol is HTTP/2 and one well-formed retrieval returns the handler body.
2. **Given** a client that offers only HTTP/1.1, **When** the handshake completes, **Then** the selected protocol is HTTP/1.1 and the response is an HTTP/1.1 response.
3. **Given** a client that offers no protocol name, **When** the handshake completes, **Then** the selected protocol is HTTP/1.1.
4. **Given** HTTP/2 selected, **When** the client sends the cleartext HTTP/2 preface inside the encrypted stream, **Then** the server treats that as a protocol error and does not run the handler for it.

---

### User Story 3 - Refuse bad handshakes (Priority: P1)

A client that fails the handshake does not reach the handler. Other connections keep their responses. A listener asked to use a missing or unreadable certificate does not start.

**Why this priority**: A TLS listener that accepts ambiguous handshakes, or that starts without a key, is not a TLS server.

**Independent Test**: Replay a failed handshake, a protocol older than the one this feature accepts, and a missing certificate. Confirm the handler does not run and startup fails closed.

**Acceptance Scenarios**:

1. **Given** a handshake that does not authenticate, **When** the server processes it, **Then** no request is delivered to the handler.
2. **Given** a client hello for a protocol version this feature does not accept, **When** the server processes it, **Then** the handshake fails and the handler does not run.
3. **Given** TLS turned on without a readable certificate or without a matching key, **When** the server is asked to listen, **Then** startup fails and no connection is accepted.
4. **Given** a second, well-formed connection beside a refused handshake, **When** both proceed, **Then** the well-formed connection still receives its response.

---

### User Story 4 - Keep cleartext ranking unchanged (Priority: P1)

With TLS support present and left off, the published HTTP/1.1 behavior and the cleartext HTTP/2 behavior still hold. Turning TLS on switches that listener to TLS. It does not create a second, cleartext interpretation of the same bytes.

**Why this priority**: HTTPS is a new workload. It is not allowed to slow or reinterpret the workloads the project already claims.

**Independent Test**: Run the HTTP/1.1 acceptance scenarios and a cleartext HTTP/2 retrieval with TLS compiled in and left off. Confirm both match the previous behavior.

**Acceptance Scenarios**:

1. **Given** TLS support present and left off, **When** the HTTP/1.1 acceptance scenarios run, **Then** they pass with the same responses as before this feature.
2. **Given** TLS support present and left off, **When** a client sends a cleartext HTTP/2 preface, **Then** the response matches the cleartext HTTP/2 wave.
3. **Given** TLS enabled, **When** a client sends a cleartext HTTP/1.1 request or a cleartext HTTP/2 preface on that listener, **Then** the handshake fails and the handler does not run.
4. **Given** the published HTTP/1.1 ranking, **When** it is re-run with this feature included and TLS left off, **Then** the four workloads still meet their lead and 99th-percentile rules.

---

### User Story 5 - Publish an HTTPS measurement (Priority: P3)

An operator runs a published HTTPS measurement for one-request keep-alive and, separately, the HTTP/2 measurement through the negotiated protocol. Each report names the workload, the machine class, and the command. Neither is a speed claim until it names a comparison set. The HTTP/1.1 ranking is unchanged.

**Why this priority**: Encrypted HTTP needs its own numbers, and those numbers are not a speed claim by default.

**Independent Test**: Run the documented commands and read both reports. Confirm the workload name, the machine class, and the command are present.

**Acceptance Scenarios**:

1. **Given** the published HTTPS measurement procedure, **When** an operator runs it once, **Then** the report lists requests per second and the 50th and 99th percentile latency for a reused connection and a short plaintext retrieval.
2. **Given** the published negotiated-HTTP/2 measurement procedure, **When** an operator runs it once, **Then** the report lists the same figures for one-stream and multi-stream short plaintext.
3. **Given** a report with no comparison set, **When** a reader checks it, **Then** it is not presented as a speed claim.

---

### Edge Cases

- The certificate or key is present but is not the algorithm this feature accepts. Startup fails before accept.
- The key does not match the certificate. Startup fails before accept.
- The handshake exceeds the idle limit. The connection is discarded and no later bytes are parsed as a request.
- The client sends application data before the handshake finishes. It is not delivered to the handler.
- The client requests a client certificate. This feature does not ask for one and does not fail a client that offers none.
- The selected protocol is HTTP/2, and the first decrypted request violates the cleartext HTTP/2 rules. The refusal matches that wave.
- The selected protocol is HTTP/1.1, and the request is smuggled or ambiguous. The refusal matches the HTTP/1.1 rules.
- Shutdown finishes a request already in the handler and then closes. New handshakes after shutdown are refused.
- Two certificates are not configured. One certificate serves every name. A name mismatch is the client's decision; this feature does not terminate the handshake for the name alone.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-501**: TLS on the TCP listener MUST be off unless the operator turns it on. The default MUST keep today's cleartext listener, including refusal of a TLS client hello.
- **FR-502**: Turning TLS on MUST require a certificate and private key. If either cannot be read, does not match, or uses an algorithm this feature does not accept, startup MUST fail before serving.
- **FR-503**: When TLS is on, the listener MUST accept only TLS on that TCP port. A cleartext HTTP/1.1 request or a cleartext HTTP/2 preface MUST fail the handshake and MUST NOT call the handler.
- **FR-504**: A completed handshake followed by a well-formed HTTP/1.1 retrieval or submission MUST run the same handler as cleartext HTTP/1.1, with method, target, headers, and the decoded body.
- **FR-505**: When the client offers HTTP/2, the server MUST select HTTP/2. When the client offers only HTTP/1.1, or offers no protocol name, the server MUST select HTTP/1.1.
- **FR-506**: HTTP/2 selected by the handshake MUST follow the cleartext HTTP/2 wave for framing, limits, and the single handler call. The client MUST NOT also send the cleartext connection preface.
- **FR-507**: A failed handshake, or a protocol version this feature does not accept, MUST NOT call the handler.
- **FR-508**: Application data before the handshake finishes MUST NOT be delivered to the handler.
- **FR-509**: The method policy, header limit, body limit, and idle limit MUST match the published cleartext limits.
- **FR-510**: With TLS left off, the published HTTP/1.1 acceptance scenarios, the cleartext HTTP/2 acceptance scenarios, and the HTTP/1.1 ranking rules MUST still pass.
- **FR-511**: The project MUST publish an HTTPS measurement and a negotiated-HTTP/2 measurement, each naming the workload, the machine class, and the command, with requests per second and the 50th and 99th percentile latency. Without a comparison set a report MUST NOT be presented as a speed claim.
- **FR-512**: The same acceptance scenarios MUST pass on the ranking platform and on the secondary desktop platform.

### Key Entities

- **TLS listener**: The existing TCP listener with encryption turned on. One mode per listener: cleartext or TLS, never both.
- **Handshake**: The exchange that authenticates the server before any request bytes reach the handler.
- **Selected protocol**: HTTP/1.1 or HTTP/2, chosen during the handshake from the client's offer.
- **Certificate material**: The certificate and private key the operator supplies. Required to start when TLS is on. Independent of the HTTP/3 certificate fields.
- **Handler call**: One invocation of the existing handler. Request slices last until that call returns.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-501**: With a test certificate, a client completes a handshake and one HTTP/1.1 retrieval, and the response body equals the handler body.
- **SC-502**: Of two handshakes, the one that offers HTTP/2 receives an HTTP/2 response and the one that does not receives an HTTP/1.1 response. Both bodies equal the handler body.
- **SC-503**: In the published refusal set (bad handshake, unsupported version, missing certificate, cleartext bytes on a TLS listener), zero cases call the handler.
- **SC-504**: With TLS off, every HTTP/1.1 acceptance scenario passes, a cleartext HTTP/2 retrieval still returns the handler body, and a re-run of the HTTP/1.1 ranking still meets that specification's lead and 99th-percentile rules.
- **SC-505**: Both measurement reports name workload, machine class, and command. A report without a comparison set is not presented as a speed claim.
- **SC-506**: An author with a working HTTP/1.1 handler turns TLS on, provides a certificate and key, and serves one HTTPS retrieval without a second callback.

## Assumptions

- Cleartext HTTP/2 is already specified and implemented. This wave depends on it for the HTTP/2 application protocol. It does not depend on HTTP/3.
- HTTP/3 over QUIC remains a separate listener feature with its own handshake. This wave does not implement that handshake and does not replace it.
- The accepted handshake is TLS 1.3. TLS 1.2 and earlier fail. Session resumption and early data are out of scope. Early data is not delivered.
- The certificate is provided by the operator as bytes, not as a filesystem path the server opens. Issuing or renewing certificates is out of scope. Tests ship a local fixture. The accepted key algorithm matches the HTTP/3 wave: ECDSA P-256. RSA is out of scope.
- Certificate fields are separate from the HTTP/3 certificate fields. Enabling one feature does not enable the other.
- One certificate. No virtual-host certificate selection. No client-certificate request. No renegotiation.
- Default header limit 8,192 bytes. Body limit 1,048,576 bytes. Idle limit 60 seconds. Same published limits as cleartext HTTP.
- IPv4 only, matching the current listener.
- HTTP/3's private test client is not this wave's client. A browser or curl is the manual check. Automated tests use a test-only client that is not a public API.

### Waves around this one

- HTTP/3 ([spec](../004-http3-quic/spec.md)) is the next server wave to implement. This wave can be implemented after cleartext HTTP/2 without waiting for HTTP/3.
- The client role ([spec](../006-client-api/spec.md)) is a later wave. This wave does not export a client.
- QUIC extensions ([spec](../007-quic-extensions/spec.md)) do not apply to this TCP listener.
