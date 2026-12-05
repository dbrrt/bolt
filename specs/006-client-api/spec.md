# Feature Specification: Client API

**Feature Branch**: `006-client-api`

**Created**: 2026-12-05

**Status**: Draft

**Input**: User description: "Plan the client wave: a public way to open a connection and send a request. HTTP/1.1 and cleartext HTTP/2 first. HTTPS and HTTP/3 stay out until their servers are the target."

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Send one HTTP/1.1 request (Priority: P1)

A caller opens a connection to an HTTP/1.1 server, sends one retrieval, and reads the status, headers, and body. The body is written into storage the caller provides. The call ends with the connection closed, or with the connection reusable when the response allows it.

**Why this priority**: HTTP/1.1 is the protocol the library already serves. A client that cannot complete one retrieval is not a client.

**Independent Test**: Point the client at the library's own HTTP/1.1 server, request the short plaintext target, and confirm status 200 and the exact body.

**Acceptance Scenarios**:

1. **Given** a running HTTP/1.1 server, **When** the caller requests a short plaintext target, **Then** the status, the body, and the content length match what the server handler sent.
2. **Given** a caller-provided body buffer smaller than the response body, **When** the response arrives, **Then** the call fails and does not report a truncated body as success.
3. **Given** a server that does not accept the connection, **When** the caller sends the request, **Then** the call fails with a connection error and no status.

---

### User Story 2 - Send one cleartext HTTP/2 request (Priority: P1)

A caller names cleartext HTTP/2, sends the connection preface, and receives one response on a single stream. The status and body match the server. The caller does not register a server handler to do this.

**Why this priority**: Cleartext HTTP/2 is the other protocol the server already speaks. The bench client is not a public API, and this story replaces that gap for one request.

**Independent Test**: Point the client at the library's cleartext HTTP/2 server, request the short plaintext target, and confirm status 200 and the exact body.

**Acceptance Scenarios**:

1. **Given** a running cleartext HTTP/2 server, **When** the caller requests a short plaintext target with HTTP/2 selected, **Then** the status is 200 and the body equals the handler body.
2. **Given** HTTP/2 selected, **When** the server closes the connection before a response, **Then** the call fails and does not invent a status.
3. **Given** the default protocol, **When** the caller does not name HTTP/2, **Then** the request is HTTP/1.1.

---

### User Story 3 - Reuse a connection for a second request (Priority: P2)

After a successful response that allows reuse, the caller sends a second request on the same connection and reads a second response. If the first response closed the connection, the second request opens a new one or fails explicitly. The caller chooses. Silent mixing of two connections' bytes does not happen.

**Why this priority**: Keep-alive is how the server's own workloads are measured. A client that can send only one request per process start is too small for those workloads, but it is not required to prove the first story.

**Independent Test**: Send two different targets on one HTTP/1.1 connection and match each body to its target. Repeat on one cleartext HTTP/2 connection with two streams in series.

**Acceptance Scenarios**:

1. **Given** a keep-alive HTTP/1.1 response, **When** the caller sends a second request on the same connection, **Then** the second body matches the second target.
2. **Given** a response that closed the connection, **When** the caller asks to reuse it, **Then** the call fails and does not send the second request on a new connection unless the caller asked to reconnect.
3. **Given** two sequential HTTP/2 requests on one connection, **When** both complete, **Then** each body matches its target.

---

### User Story 4 - Stay inside explicit limits (Priority: P2)

The caller sets a header limit, a body limit, and a deadline. A response over the body limit fails. A peer that stalls past the deadline fails. A redirect is returned as a response, not followed. Cookies are not stored.

**Why this priority**: An unbounded client is a different product. These limits match the server's published limits and keep the API small.

**Independent Test**: Set the body limit one byte under a known response and confirm failure. Set a deadline shorter than a stalled peer and confirm failure. Request a target that returns a redirect and confirm the status is the redirect, with no second request.

**Acceptance Scenarios**:

1. **Given** a body limit one byte under the response, **When** the body arrives, **Then** the call fails.
2. **Given** a deadline that expires before any response byte, **When** the peer stays silent, **Then** the call fails and the connection is not left running.
3. **Given** a response status that asks the client to look elsewhere, **When** the caller reads it, **Then** the status and location are visible and no follow-up request is sent.
4. **Given** a response that sets a cookie, **When** the caller sends another request, **Then** the cookie is not attached unless the caller set that header.

---

### Edge Cases

- The caller asks for HTTPS or HTTP/3. This wave rejects that choice before connecting. It does not send a cleartext request to an encrypted port and call that success.
- The HTTP/2 server sends a refusal before headers. The call fails with no status.
- The response headers exceed the published header limit. The call fails.
- The server sends more body bytes than the caller buffer after the call already checked the limit. The call fails rather than writing past the buffer.
- Two calls on one connection overlap. This wave runs one request at a time per connection. An overlapping call fails.
- The idle connection sits unused past the deadline. The next request does not reuse it.
- A response body of length zero with status 200 succeeds and reports an empty body.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-601**: The library MUST offer a public way to send one request and read the status, headers, and body. The default protocol MUST be HTTP/1.1.
- **FR-602**: The caller MUST be able to select cleartext HTTP/2. That selection MUST send the connection preface and one request, and MUST read one response.
- **FR-603**: A request for HTTPS or HTTP/3 MUST fail before connecting. This wave MUST NOT pretend those protocols succeeded.
- **FR-604**: The response body MUST be written only into storage the caller provides. A body that does not fit MUST fail the call. A short body MUST NOT be reported as the full body when the length says otherwise.
- **FR-605**: Connection failure, a stall past the deadline, and a peer close before the response MUST fail the call with no invented status.
- **FR-606**: Header and body limits MUST default to the published server limits: 8,192 header bytes and 1,048,576 body bytes. The caller MUST be able to set a lower limit. A response over the limit MUST fail.
- **FR-607**: A redirect status MUST be returned to the caller. The client MUST NOT send a follow-up request for it.
- **FR-608**: The client MUST NOT store cookies or attach a cookie the caller did not set on that request.
- **FR-609**: One connection MUST run one request at a time. A second call that overlaps the first MUST fail.
- **FR-610**: After a response that allows reuse, the caller MUST be able to send a second request on that connection. After a response that closed it, reuse MUST fail unless the caller asks to reconnect.
- **FR-611**: The bench and measurement clients MUST remain private. This wave's public client is the one named in the public API.
- **FR-612**: The same acceptance scenarios MUST pass on the ranking platform and on the secondary desktop platform.
- **FR-613**: Adding this client MUST NOT change the published HTTP/1.1 server acceptance scenarios. The HTTP/1.1 ranking, run with the server left as it is, MUST still meet that specification's lead and 99th-percentile rules.

### Key Entities

- **Request**: Method, target, headers, and optional body the caller supplies for one call.
- **Response**: Status, headers, and body written into caller storage. Absent when the call fails before a complete response.
- **Connection**: One TCP session. At most one request in flight. Reusable only when the previous response allowed it.
- **Protocol choice**: HTTP/1.1 by default, or cleartext HTTP/2 when the caller says so. HTTPS and HTTP/3 are rejected in this wave.
- **Deadline**: The time by which the call must finish. Past it, the call fails.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-601**: Against the library's HTTP/1.1 server, one short plaintext retrieval returns status 200 and the exact handler body.
- **SC-602**: Against the library's cleartext HTTP/2 server, one short plaintext retrieval returns status 200 and the exact handler body.
- **SC-603**: A body limit one byte too small, a stalled peer past the deadline, a refused connection, and a redirect each fail or return as specified, with zero follow-up requests on the redirect.
- **SC-604**: Two sequential requests on one keep-alive HTTP/1.1 connection and two sequential requests on one HTTP/2 connection each match their targets across 100 pairs with zero mismatches.
- **SC-605**: Choosing HTTPS or HTTP/3 fails before a socket connects, in every trial of the published refusal set.
- **SC-606**: With the server otherwise unchanged, every HTTP/1.1 acceptance scenario passes, and a re-run of the HTTP/1.1 ranking still meets that specification's lead and 99th-percentile rules.

## Assumptions

- The server already speaks HTTP/1.1 and cleartext prior-knowledge HTTP/2. This wave's tests use that server. They do not require HTTP/3 or TCP TLS to be implemented.
- HTTPS and HTTP/3 clients are a later addition to this API, after [TCP TLS](../005-tcp-tls/spec.md) and [HTTP/3](../004-http3-quic/spec.md) exist. This wave rejects those choices instead of half-implementing them.
- No connection pool, no automatic retries, no redirect following, no cookie jar, no proxy, no HTTP/2 multiplexing of concurrent calls on one connection. Sequential reuse is in scope. Concurrent streams from one caller are out of scope.
- IPv4 only, matching the server.
- The caller owns request bytes and response storage for the duration of the call.
- Deadlines are wall-clock limits on the call, not a new server feature.

### Waves around this one

- This wave is not required to finish HTTP/3 or TCP TLS.
- It does not replace the private HTTP/2 bench client or the private HTTP/3 test client.
- QUIC extensions ([spec](../007-quic-extensions/spec.md)) are a server feature and are not required here.
