# Feature Specification: Fast HTTP Library

**Feature Branch**: `001-fast-http-library`

**Created**: 2026-12-02

**Status**: Draft

**Input**: User description: "Build the fastest HTTP library, judged by measured throughput on the workloads the project claims."

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Serve repeated plaintext requests (Priority: P1)

A service author stands up a service that answers each request with a status, headers, and a short fixed text body they chose. Clients reuse the same connection for many requests. Each request is answered on its own, in the order received, and the body the client reads is exactly the body the author chose.

**Why this priority**: This is the smallest service that is useful, and it is the first workload on which a speed claim can be judged. Without it there is no library to compare.

**Independent Test**: Point a client at the service, send many requests on one reused connection, and confirm every response carries the chosen status, headers, and text body in order.

**Acceptance Scenarios**:

1. **Given** a service authored to answer with a fixed short text body, **When** a client sends one well-formed request, **Then** the client receives that status, those headers, and that exact body.
2. **Given** an open connection that has already completed one request, **When** the client sends another well-formed request on that same connection, **Then** the second response matches the second request and does not include leftover bytes from the first.
3. **Given** a client that asks the connection to close after the response, **When** the service finishes that response, **Then** the connection accepts no further request.
4. **Given** a request that asks for headers only, **When** the service answers, **Then** the client receives the same headers it would for the text body, and no body bytes.

---

### User Story 2 - Reject malformed requests without mixing them up (Priority: P1)

A client sends a request that is incomplete, contradictory, or framed so that a following request could be hidden inside it. The service refuses that request with an explicit error or by closing the connection. Bytes that belonged to the bad request are never read as the next request.

**Why this priority**: A speed claim that accepts ambiguous requests is not a usable library. Correct refusal is part of the first release, not a later hardening pass.

**Independent Test**: Send each malformed case below, including a well-formed request after the bad bytes where the case allows it, and confirm the well-formed request is not parsed from the rejected bytes.

**Acceptance Scenarios**:

1. **Given** a request whose declared body lengths disagree, **When** the service reads it, **Then** the request is rejected and the connection is not left mid-message.
2. **Given** a request that declares a body length and a chunked body together, **When** the service reads it, **Then** the request is rejected and the connection is not left mid-message.
3. **Given** a chunked body whose chunk framing is invalid, **When** the service reads it, **Then** the request is rejected and leftover bytes are not treated as a new request.
4. **Given** a header block larger than the published header limit, **When** the service reads it, **Then** the request is rejected or the connection is closed, and no partial success is returned.
5. **Given** an HTTP/1.1 request with no host, **When** the service reads it, **Then** the request is rejected.
6. **Given** a request that stays incomplete past the published idle limit, **When** the limit expires, **Then** the connection is closed and no response treats the partial bytes as a later request.
7. **Given** a well-formed request followed on the same connection by a rejected request, **When** both have been read, **Then** the first response is still correct, and the rejection does not rewrite it.

---

### User Story 3 - Serve a short structured document per request (Priority: P2)

A service author answers each request with a short structured document body (a JSON document) that may differ per request. Clients reuse connections, as in the plaintext workload. The author can also read a request body of a declared length before committing the response.

**Why this priority**: Plaintext shows the ceiling for a fixed body. A generated document per request is the next workload a service author actually ships, and it is a separate speed claim.

**Independent Test**: Send repeated requests on a reused connection, each requiring its own document body, and confirm every response body is exactly the document produced for that request.

**Acceptance Scenarios**:

1. **Given** a service that builds a short document body per request, **When** a client sends many requests on one connection, **Then** each response body is the document for that request and not a previous one.
2. **Given** a request with a declared body at or under the published body limit, **When** the service accepts it, **Then** the service author sees those exact body bytes before the response is sent.
3. **Given** a request body larger than the published body limit, **When** the service reads it, **Then** the request is rejected and the connection is not left mid-message.

---

### User Story 4 - Answer pipelined requests in order (Priority: P2)

A client sends several well-formed requests on one connection before reading any response. The service returns one response per request, in the same order, each matching its own request.

**Why this priority**: Pipelined traffic is a claimed workload of its own. Ordered matching responses are the behavior a client relies on when it does not wait between requests.

**Independent Test**: Write three different well-formed requests to one connection without reading, then read the responses and match each one to its request.

**Acceptance Scenarios**:

1. **Given** three well-formed pipelined requests with distinct targets, **When** the client reads the connection, **Then** three responses arrive in the same order and each body matches its request.
2. **Given** a pipelined batch whose second request is malformed, **When** the service reads the batch, **Then** the first response is correct, the second is rejected, and no later request is parsed from the rejected bytes.
3. **Given** pipelined plaintext requests and pipelined document requests as separate published workloads, **When** each workload is run, **Then** response order and body match hold for the whole run, not only for a single sample.

---

### User Story 5 - Prove the speed claim (Priority: P3)

An operator runs the published ranking procedure on the ranking platform and gets a report. The report names the workload, the machine class, every rival in the comparison set, and the command that reproduces the run. On each claimed workload, this library completes more requests per second than every rival, and its slow-tail latency is no worse than the best rival.

**Why this priority**: "Fastest" is the reason the library exists, but the number is meaningless until the serving and rejection stories are true. The report is how a service author chooses this library over another.

**Independent Test**: Run the published procedure on the ranking platform and read the report. Confirm the four workloads, the comparison set, and the lead rules in Success Criteria without inspecting how the library is built.

**Acceptance Scenarios**:

1. **Given** the published ranking procedure and a fixed comparison set, **When** an operator runs it once as documented, **Then** the report lists requests per second and the 50th and 99th percentile latency for each claimed workload, for this library and for every comparison member.
2. **Given** five repeated runs of the same procedure, **When** the operator takes the median of each metric, **Then** a lead is counted only when this library's median requests per second exceed the next best member by more than the spread of this library's five runs.
3. **Given** a report that omits a rival the published comparison set includes, **When** a reader checks the set, **Then** that report does not count as a speed claim.

---

### Edge Cases

- A client disconnects while the service is still reading a request or still writing a response. The service drops that connection and does not answer a different client with the unfinished message.
- A request uses a method other than retrieval, header-only retrieval, or submission. The service answers with an explicit "not allowed" or "not supported" response and leaves the connection usable for a later well-formed request when the message boundaries are intact.
- A request uses HTTP/1.0. The service either answers that one request and closes, or rejects it explicitly. It does not keep the connection open for a second request.
- A client asks the service to wait before sending a request body. The service either grants that pause and then reads the body, or rejects the request. It does not treat the body as a separate request.
- Chunked framing includes trailing header fields. Those bytes are consumed with the request. The service author does not have to read them. They are not the start of the next request.
- The header block is exactly the published limit, and exactly one byte over the limit. The exact limit is accepted if the request is otherwise well-formed. One byte over is rejected.
- The request body is exactly the published limit, and exactly one byte over. The exact limit is delivered to the service author. One byte over is rejected.
- Two clients interleave requests on different connections. Each connection sees only its own requests and responses.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: A service author MUST be able to accept a well-formed request and return a status, headers, and body they chose.
- **FR-002**: The service MUST answer retrieval, header-only retrieval, and submission requests. Header-only retrieval MUST send no body.
- **FR-003**: A connection that both sides keep open MUST carry more than one request, answered in order, each matched to its own request.
- **FR-004**: When the client asks the connection to close, the service MUST finish the current response and MUST NOT read another request on that connection.
- **FR-005**: Several well-formed requests written before any response is read MUST produce the same number of responses, in the same order, each matched to its request.
- **FR-006**: The service author MUST be able to read a request body at or under the published body limit before the response is sent, and the bytes MUST match what the client sent.
- **FR-007**: The service MUST reject a request whose declared body lengths disagree, and MUST NOT leave the connection mid-message.
- **FR-008**: The service MUST reject a request that declares both a body length and chunked framing, and MUST NOT leave the connection mid-message.
- **FR-009**: The service MUST reject invalid chunk framing, and MUST NOT treat leftover bytes as a new request.
- **FR-010**: The service MUST consume trailing header fields that follow a chunked body so they cannot be read as the next request.
- **FR-011**: The service MUST reject an HTTP/1.1 request that omits the host.
- **FR-012**: The service MUST enforce a published header-block limit. A block over the limit MUST be rejected or closed with no successful response.
- **FR-013**: The service MUST enforce a published request-body limit. A body over the limit MUST be rejected with the connection not left mid-message.
- **FR-014**: The service MUST abandon a request that stays incomplete past the published idle limit, and MUST close that connection.
- **FR-015**: A method outside retrieval, header-only retrieval, and submission MUST receive an explicit not-allowed or not-supported response when the message boundary is intact.
- **FR-016**: HTTP/1.0 MUST be either answered as a single request followed by a close, or rejected explicitly. It MUST NOT be treated as a reusable connection.
- **FR-017**: A client pause before the request body MUST be either granted and then read, or rejected. The body MUST NOT be parsed as a separate request.
- **FR-018**: After a rejected request that shares a connection with an earlier well-formed request, the earlier response MUST still be correct.
- **FR-019**: A client disconnect mid-request or mid-response MUST affect only that connection.
- **FR-020**: Unsupported protocol versions and unclaimed features MUST fail with an explicit error response or a connection close. They MUST NOT succeed by guesswork.
- **FR-021**: The project MUST publish a ranking procedure a third party can run, naming the workload, the machine class, every comparison member, and the command that reproduces the run.
- **FR-022**: The ranking report MUST include, for this library and every comparison member, requests completed per second and the 50th and 99th percentile latency, for each claimed workload.
- **FR-023**: A ranking report that omits a member of the published comparison set MUST NOT be used as a speed claim.
- **FR-024**: The same acceptance scenarios MUST pass on the published ranking platform and on the published secondary desktop platform.

### Key Entities

- **Connection**: One client session. It carries zero or more requests strictly in order, and the matching responses in that same order.
- **Request**: A method, a target, header fields, and an optional body. The body is either absent, a declared length, or chunked.
- **Response**: The status, header fields, and optional body the service author chose for one request.
- **Claimed workload**: One of four published loads: reused-connection plaintext, reused-connection short document, pipelined plaintext, and pipelined short document. Each load fixes the payload, the connection reuse pattern, and the client concurrency the ranking uses.
- **Comparison member**: Another in-process server library that can serve the same workload on the ranking platform. The published comparison set lists every member a claim must include.
- **Ranking report**: The median of five runs for requests per second, 50th percentile latency, and 99th percentile latency, per workload, per comparison member, plus the command and machine class used.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: On the published ranking, the median of five runs for reused-connection plaintext requests per second is ahead of every comparison member by more than the spread across those five runs.
- **SC-002**: The same lead holds for reused-connection short-document requests per second.
- **SC-003**: The same lead holds for pipelined plaintext requests per second.
- **SC-004**: The same lead holds for pipelined short-document requests per second.
- **SC-005**: On each of the four workloads, the median 99th percentile latency is less than or equal to the best other comparison member's median 99th percentile latency from the same procedure.
- **SC-006**: Every acceptance scenario in this specification passes on the ranking platform and on the secondary desktop platform.
- **SC-007**: In the rejection scenarios, zero cases finish with a later request parsed from bytes that belonged to a rejected request.
- **SC-008**: A reader of the ranking report can identify the workload, the machine class, the full comparison set, and the reproducing command without any other document. A report missing any of those does not count as a claim.
- **SC-009**: A service author following only the published quickstart receives the exact text body they configured on the first well-formed request, on the first attempt.

## Assumptions

- The audience is a service author who embeds an in-process server library, plus an operator who runs the published ranking. No hosted multi-tenant product is in scope.
- The language and compiler the library is written in are fixed by the project constitution. This specification does not choose them.
- The ranking platform and the secondary desktop platform are the ones named in the project constitution. Only the ranking platform is used to judge speed. The secondary platform must pass the same acceptance scenarios and is not a speed ranking.
- The four claimed workloads are reused-connection plaintext, reused-connection short document, pipelined plaintext, and pipelined short document. "Short" means a body small enough to stand in for a typical status or record payload, fixed in the published workload notes before a run.
- The comparison set is every widely used in-process HTTP server library that can serve those workloads on the ranking platform, plus the in-tree C, C++, Rust, and Fastify reference servers, all listed in the published ranking notes before the run. A library that cannot serve the workload is not a member.
- A lead inside run-to-run spread is a tie, not a win. Ties do not satisfy SC-001 through SC-004.
- The published header-block limit defaults to 8,192 bytes. The published request-body limit defaults to 1,048,576 bytes. The published idle limit for an incomplete request defaults to 60 seconds. Ranking notes may tighten these for a run; they may not loosen rejection behavior.
- Retrieval, header-only retrieval, and submission mean the methods commonly written as GET, HEAD, and POST. Other methods are explicitly refused in this feature.
- Encrypted HTTP, later HTTP versions, a client role, WebSocket, server-sent events, reverse proxying, static file hosting, authentication, and bundled routing or plugin layers are out of scope. They must not be required to meet this specification, and adding them later must not remove the leads in SC-001 through SC-005.
- Trailing header fields after a chunked body are consumed for framing only. Surfacing them to the service author is out of scope.
- No persistence, accounts, or long-term retention exist in this feature. A connection holds only the message currently being read or written.
