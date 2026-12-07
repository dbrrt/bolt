# Feature Specification: HTTPS Client

**Feature Branch**: `010-https-client`

**Created**: 2026-12-06

**Status**: Draft

**Input**: User description: "Plan the client wave that fills the HTTPS hole: one request over TLS 1.3, HTTP/1.1 or HTTP/2 by the caller's choice, the same suites as the TCP TLS server. No resumption, early data, HTTP/3, or redirects."

## User Scenarios & Testing *(mandatory)*

### User Story 1 - One encrypted HTTP/1.1 request (Priority: P1)

A caller who already uses the library's client asks for one HTTPS request and names the server certificate they accept. The call finishes the TLS 1.3 handshake, sends one HTTP/1.1 request, and returns that response's status and body. A call that does not name a certificate still fails before a socket connects.

**Why this priority**: The client wave refuses every HTTPS URL. Operators who serve TLS have no supported way to call their own server.

**Independent Test**: Against the library's TLS server, request `GET /plaintext` with the server's certificate. Confirm status 200 and the handler body. Repeat without a certificate and confirm the call fails before connect.

**Acceptance Scenarios**:

1. **Given** a TLS 1.3 server and the certificate the caller named, **When** the caller asks for one HTTP/1.1 retrieval, **Then** the status is 200 and the body is the handler body.
2. **Given** the same server, **When** the caller does not name a certificate, **Then** the call fails before a socket connects and returns no status.
3. **Given** a certificate other than the server's, **When** the handshake presents the server certificate, **Then** the call fails with no status and no body, and no HTTP request is sent.
4. **Given** a peer that offers only TLS 1.2, **When** the caller connects, **Then** the call fails with no status.

---

### User Story 2 - One encrypted HTTP/2 request (Priority: P1)

The same caller asks for HTTP/2 on that TLS connection. The handshake offers only HTTP/2. The response is the handler body. If the server does not select HTTP/2, the call fails before an HTTP request is sent.

**Why this priority**: The TCP TLS server selects HTTP/2 when the client offers it. A client that can only speak HTTP/1.1 after TLS cannot reach that path.

**Independent Test**: Ask for HTTP/2 with the matching certificate. Confirm status 200 and the handler body. Point the same call at a server that selects only HTTP/1.1 and confirm failure with no status.

**Acceptance Scenarios**:

1. **Given** a TLS server that selects HTTP/2, **When** the caller asks for HTTP/2 and names the certificate, **Then** the status is 200 and the body is the handler body.
2. **Given** a TLS server that selects HTTP/1.1, **When** the caller asked for HTTP/2, **Then** the call fails before an HTTP request is sent.
3. **Given** the caller asked for HTTP/1.1, **When** the handshake completes, **Then** the only protocol offered is HTTP/1.1, and the response is HTTP/1.1.

---

### User Story 3 - Cleartext, reuse, and refusals stay put (Priority: P2)

Cleartext HTTP/1.1 and cleartext HTTP/2 keep the client wave's results. A second request may reuse the TLS connection when the first response allowed it. Redirects are returned and not followed. HTTP/3 still fails before connect. Session resumption and early data are not used.

**Why this priority**: Filling HTTPS must not change the calls the client wave already specified, and must not quietly add a second protocol.

**Independent Test**: Run one cleartext HTTP/1.1 retrieval and one cleartext HTTP/2 retrieval. Confirm both still match. Send two sequential HTTPS requests on one connection and confirm both bodies. Confirm a 302 returns that status and causes zero follow-up requests.

**Acceptance Scenarios**:

1. **Given** the cleartext client, **When** this feature is present, **Then** one HTTP/1.1 retrieval and one cleartext HTTP/2 retrieval still return the handler body.
2. **Given** a TLS response that allows reuse, **When** the caller sends a second request on that connection, **Then** the second body matches its target and the handshake is not repeated.
3. **Given** a response that closed the connection, **When** the caller sends another request without reconnecting, **Then** the call fails.
4. **Given** status 302 and a location, **When** the call returns, **Then** the caller sees that status and the client sent no second request.
5. **Given** the caller asks for HTTP/3, **When** the call starts, **Then** it fails before a socket connects.

---

### Edge Cases

- The named certificate matches the server exactly. A different certificate, an empty certificate, or a certificate the caller did not name fails the call. There is no system trust store and no chain walk.
- The body buffer is one byte short of the response. The call fails. It does not return a truncated body as success.
- The peer stalls past the caller's deadline. The call fails and the socket is closed. No status is returned.
- A second call that overlaps the first on the same connection fails.
- The suites are TLS 1.3 with X25519, AES-128-GCM, and ChaCha20-Poly1305. A peer that offers none of those fails the handshake.
- This feature does not resume a session, does not send early data, and does not present a client certificate.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-1001**: A caller who names a certificate and asks for HTTPS MUST complete one TLS 1.3 handshake and one HTTP/1.1 request, and MUST return that response's status and body.
- **FR-1002**: A caller who names a certificate and asks for HTTP/2 MUST offer only HTTP/2 during the handshake. On success the response MUST be that HTTP/2 response. If the server does not select HTTP/2, the call MUST fail before an HTTP request is sent.
- **FR-1003**: An HTTPS call that does not name a certificate MUST fail before a socket connects and MUST return no status.
- **FR-1004**: A peer certificate other than the one named MUST fail the call with no status and no body, and MUST NOT send an HTTP request. The comparison is exact. No system trust store is consulted.
- **FR-1005**: TLS 1.2, a suite other than the two TLS 1.3 suites above, and a key exchange other than X25519 MUST fail the handshake with no status.
- **FR-1006**: The call MUST NOT resume a session, MUST NOT send early data, and MUST NOT send a client certificate.
- **FR-1007**: After a response that allows reuse, a second request on that connection MUST succeed without a new handshake. After a response that closed it, reuse MUST fail unless the caller reconnects.
- **FR-1008**: One connection MUST run one request at a time. An overlapping call MUST fail.
- **FR-1009**: A redirect status MUST be returned as that status. The client MUST NOT send a follow-up request.
- **FR-1010**: Choosing HTTP/3 MUST still fail before a socket connects.
- **FR-1011**: Cleartext HTTP/1.1 and cleartext HTTP/2 calls MUST keep the results from the client wave.
- **FR-1012**: Adding this client MUST NOT change the published HTTP/1.1 server acceptance scenarios. The default ranking MUST stay the four HTTP/1.1 workloads.

### Key Entities

- **Certificate**: The exact server certificate the caller accepts for this call. Absent means the call does not connect.
- **Protocol choice**: HTTP/1.1 or HTTP/2 after TLS. The handshake offers only the one the caller asked for.
- **Connection**: One TLS session over TCP. At most one request in flight. Reusable only when the previous response allowed it.
- **Response**: Status, headers, and body written into caller storage. Absent when the call fails before a complete response.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-1001**: Against the library's TLS server, one short HTTPS retrieval returns status 200 and the exact handler body on HTTP/1.1 and, when requested, on HTTP/2.
- **SC-1002**: A missing certificate fails before connect, in every trial. A different certificate, TLS 1.2, and a refused HTTP/2 selection each fail with no status, and no HTTP request is sent.
- **SC-1003**: Two sequential requests on one reused TLS connection match their targets across 100 pairs, with one handshake for the pair.
- **SC-1004**: A redirect returns its status with zero follow-up requests. An HTTP/3 choice fails before connect.
- **SC-1005**: Cleartext HTTP/1.1 and cleartext HTTP/2 retrievals still return the handler body. With the server otherwise unchanged, every HTTP/1.1 acceptance scenario passes, and the default ranking still meets that specification's lead and 99th-percentile rules.

## Assumptions

- The public client from the client wave is the API this wave extends. That wave is specified and not yet implemented. This wave's code waits until the client wave and the TCP TLS server are both implemented.
- The certificate is the one the operator already uses for the TLS server. Matching is byte-for-byte against that certificate. Building a trust-store client is a later decision.
- The suites match the TCP TLS server: TLS 1.3, X25519, AES-128-GCM, and ChaCha20-Poly1305. The server may select either suite.
- No connection pool, no automatic retries, no redirect following, no cookie jar, no proxy, no session tickets, no early data, no client certificates.
- HTTP/3 on this API is the next client wave. This wave rejects that choice.
- IPv4 only. The caller owns request bytes and response storage for the duration of the call.
- Deadlines stay the client wave's wall-clock limit on the call.

### Waves around this one

- Implementation waits on the TCP TLS server and the cleartext client. It does not wait on QUIC extensions.
- The private TLS test client from the TCP TLS wave stays private. This wave is the public call.
- QUIC extensions are a server feature and are not required here.
