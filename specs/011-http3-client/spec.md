# Feature Specification: HTTP/3 Client

**Feature Branch**: `011-http3-client`

**Created**: 2026-12-06

**Status**: Draft

**Input**: User description: "Plan the public one-request HTTP/3 client. Same shape as the cleartext client. The private HTTP/3 test client stays private. No 0-RTT and no path migration."

## User Scenarios & Testing *(mandatory)*

### User Story 1 - One HTTP/3 request (Priority: P1)

A caller who already uses the library's client asks for one HTTP/3 request and names the server certificate they accept. The handshake finishes, one request is sent, and the caller receives the status and the handler body. The request is not sent before the handshake finishes.

**Why this priority**: The client wave refuses every HTTP/3 choice. The server already speaks HTTP/3. Operators have no supported public call for it.

**Independent Test**: Against the library's HTTP/3 server, request one short retrieval with the server's certificate. Confirm status 200 and the handler body. Confirm the request was not sent as early data.

**Acceptance Scenarios**:

1. **Given** an HTTP/3 server and the certificate the caller named, **When** the caller asks for one retrieval, **Then** the status is 200 and the body is the handler body.
2. **Given** that call, **When** the bytes on the wire are ordered, **Then** the request follows a finished handshake. No request bytes are sent as early data.
3. **Given** a response that leaves the connection up, **When** the caller sends a second request on it, **Then** the second body matches its target and the handshake is not repeated.

---

### User Story 2 - Bad peers fail closed (Priority: P1)

A missing certificate fails before a socket connects. A different certificate fails with no status and no request. A peer that stalls past the deadline fails with no status. A body that does not fit the caller's buffer fails rather than returning a short success.

**Why this priority**: The cleartext client already fails these ways. HTTP/3 must not return a body from an unchecked peer.

**Independent Test**: Omit the certificate and confirm failure before connect. Present a different certificate and confirm no status. Stall the peer past the deadline and confirm no status.

**Acceptance Scenarios**:

1. **Given** no certificate, **When** the caller asks for HTTP/3, **Then** the call fails before a socket connects.
2. **Given** a certificate other than the server's, **When** the handshake presents the server certificate, **Then** the call fails with no status and no request is sent.
3. **Given** a peer that sends nothing until the deadline, **When** the deadline passes, **Then** the call fails, the socket is closed, and no status is returned.
4. **Given** a response one byte larger than the caller's buffer, **When** it arrives, **Then** the call fails and does not report a truncated body as success.

---

### User Story 3 - Other clients and the server stay put (Priority: P2)

Cleartext calls keep their results. HTTPS stays the HTTPS wave's concern: without a certificate it still fails before connect, and this wave does not implement it. The private HTTP/3 test client remains private. The server's HTTP/1.1 listener is unchanged. This client does not change its source address and does not accept a move to a new path.

**Why this priority**: A public HTTP/3 call that replaces the test client, or that starts path migration, would widen into two waves that already have their own plans.

**Independent Test**: Run one cleartext retrieval. Confirm the body. Confirm the server HTTP/1.1 suite still passes. Confirm a source-address change is not part of this client's behavior.

**Acceptance Scenarios**:

1. **Given** the cleartext client, **When** this feature is present, **Then** one HTTP/1.1 retrieval and one cleartext HTTP/2 retrieval still return the handler body.
2. **Given** the caller asks for HTTPS and does not name a certificate, **When** the call starts, **Then** it fails before a socket connects.
3. **Given** the private HTTP/3 test client, **When** this feature is present, **Then** it stays private and is not the documented public call.
4. **Given** the server left as it is, **When** the HTTP/1.1 suite runs, **Then** every acceptance scenario still passes.
5. **Given** a finished handshake, **When** this client is used, **Then** it does not send the request from a new source address.

---

### Edge Cases

- The named certificate matches the server exactly. There is no system trust store and no chain walk.
- One connection runs one request at a time. An overlapping call fails.
- A redirect status is returned. No follow-up request is sent.
- The suites are the HTTP/3 server's suites: TLS 1.3, X25519, AES-128-GCM, and ChaCha20-Poly1305. A peer that offers none of those fails the handshake.
- This client does not send early data, does not migrate, and does not speak WebTransport.
- IPv4 only. A hostname is not resolved by this call. The caller passes an IPv4 address.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-1101**: A caller who names a certificate and asks for HTTP/3 MUST finish the handshake, send one request, and return that response's status and body.
- **FR-1102**: The request MUST be sent only after the handshake finishes. The call MUST NOT send early data.
- **FR-1103**: An HTTP/3 call that does not name a certificate MUST fail before a socket connects.
- **FR-1104**: A peer certificate other than the one named MUST fail the call with no status and MUST NOT send the request. The comparison is exact.
- **FR-1105**: A peer that offers neither accepted suite, or a key exchange other than X25519, MUST fail the handshake with no status.
- **FR-1106**: After a response that leaves the connection up, a second request on that connection MUST succeed without a new handshake. One connection MUST run one request at a time.
- **FR-1107**: A response larger than the caller's buffer, and a peer that stalls past the deadline, MUST fail the call with no successful body.
- **FR-1108**: A redirect status MUST be returned as that status. The client MUST NOT send a follow-up request.
- **FR-1109**: This client MUST NOT change its source address and MUST NOT perform path migration.
- **FR-1110**: Cleartext HTTP/1.1 and cleartext HTTP/2 calls MUST keep the results from the client wave. HTTPS without a certificate MUST still fail before connect.
- **FR-1111**: The private HTTP/3 test client MUST remain private. The public call is the client API's HTTP/3 choice.
- **FR-1112**: Adding this client MUST NOT change the published HTTP/1.1 server acceptance scenarios. The default ranking MUST stay the four HTTP/1.1 workloads.

### Key Entities

- **Certificate**: The exact server certificate the caller accepts. Absent means the call does not connect.
- **Connection**: One QUIC connection to one IPv4 address. At most one request in flight. The source address stays the one the call opened.
- **Request**: Method, target, headers, and optional body. Sent after the handshake.
- **Response**: Status, headers, and body in caller storage. Absent when the call fails before a complete response.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-1101**: Against the library's HTTP/3 server, one short retrieval returns status 200 and the exact handler body.
- **SC-1102**: Across 100 such calls, no request bytes are sent before the handshake finishes.
- **SC-1103**: A missing certificate fails before connect. A different certificate fails with no status and no request. A stalled peer and a short buffer each fail with no successful body.
- **SC-1104**: Two sequential requests on one connection match their targets across 100 pairs, with one handshake for the pair.
- **SC-1105**: Cleartext retrievals still return the handler body. A redirect returns its status with zero follow-up requests. With the server otherwise unchanged, every HTTP/1.1 acceptance scenario passes, and the default ranking still meets that specification's lead and 99th-percentile rules.

## Assumptions

- The HTTP/3 server is implemented. The public client from the client wave is specified and not yet implemented. This wave's code waits until that client exists.
- The certificate check matches the HTTPS client wave: exact bytes, no system trust store. The two waves do not share a TCP stack. HTTP/3 keeps the QUIC handshake.
- No 0-RTT, no path migration, and no WebTransport. Those are the QUIC extensions wave, on the server. This client does not implement them.
- No connection pool, no retries, no redirect following, no cookie jar, no proxy, no DNS.
- IPv4 only. The caller owns request bytes and response storage for the duration of the call.
- The private HTTP/3 test client stays the tool behind `zig build rank -- --protocol h3`. That command remains a measurement, not a speed claim, and this wave does not change it.

### Waves around this one

- Implementation waits on the cleartext client. It does not wait on the TCP TLS server. The HTTPS client is a separate wave and is not required here.
- Implementation order still finishes TCP TLS, the cleartext client, and QUIC extensions before this code starts.
- This wave does not replace the private test client and does not add a ranking row.
