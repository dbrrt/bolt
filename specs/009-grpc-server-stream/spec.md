# Feature Specification: Server-Streaming gRPC

**Feature Branch**: `009-grpc-server-stream`

**Created**: 2026-12-06

**Status**: Draft

**Input**: User description: "Plan the gRPC wave after unary calls: one request message, many response messages, one trailer. The handler still returns once. Client streaming and bidirectional streaming stay refused."

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Return several messages from one call (Priority: P1)

An operator who already turned unary gRPC on has a handler that answers one request with an ordered list of response messages. The client receives those messages in that order, then one trailer. The handler runs once and returns. A call that does not supply a list stays the unary call from the previous wave.

**Why this priority**: Unary gRPC is already served. Server streaming is the next call shape that still fits a handler which returns once.

**Independent Test**: Turn gRPC on. Send one well-formed request message. Have the handler supply three response messages. Confirm the client reads those three payloads in order and then one success trailer. Repeat with the handler leaving the list unset and confirm one unary message, as today.

**Acceptance Scenarios**:

1. **Given** gRPC on and one accepted request message, **When** the handler supplies three response messages, **Then** the client receives those three payloads in order and then one trailer, and the handler ran once.
2. **Given** the handler supplies no list, **When** the call completes, **Then** the response is one message whose payload is the handler body, including a zero-length body as one empty message.
3. **Given** the handler supplies a list of one message, **When** the call completes, **Then** the client receives that one message and one trailer.
4. **Given** the handler supplies an empty list, **When** the call completes, **Then** the client receives no response message and one trailer. That outcome is distinct from one empty message.

---

### User Story 2 - Same stream on HTTP/3 (Priority: P2)

With HTTP/3 and gRPC both on, the same list is delivered on HTTP/3. The handler sees the same path, the decoded request payload, and the HTTP/3 version.

**Why this priority**: Unary gRPC already matches on both transports. A list that works on only one transport would split the feature.

**Independent Test**: Repeat the three-message call on HTTP/3 and confirm the same payloads and the same trailer status as HTTP/2.

**Acceptance Scenarios**:

1. **Given** HTTP/3 and gRPC both on, **When** the handler supplies three messages, **Then** the HTTP/3 client receives those payloads in order and then one trailer.
2. **Given** HTTP/3 off, **When** gRPC is on, **Then** no UDP socket is bound and the HTTP/2 stream still works.

---

### User Story 3 - Oversized lists and client streaming stay refused (Priority: P1)

A list whose payloads exceed the configured body limit, or a list of more than 32 messages, is not delivered. The trailer is the oversized status and the client receives none of those messages. A request that contains a second message is still refused before the handler runs. This wave does not accept client streaming or bidirectional streaming.

**Why this priority**: The unary wave already refuses a second request message and an oversized payload. Streaming must not turn those refusals into a silent accept.

**Independent Test**: Supply a list one byte over the body limit and confirm trailer status 8 with no response messages. Send a request that contains two messages and confirm the handler does not run and the trailer status is 13.

**Acceptance Scenarios**:

1. **Given** response payloads whose total is one byte over the body limit, **When** the handler returns, **Then** no response message is sent and the trailer status is 8.
2. **Given** response payloads whose total equals the body limit, **When** the handler returns, **Then** every message in the list is sent and the trailer is the handler's status, or success when the handler set none.
3. **Given** a list of 32 messages inside the body limit, **When** the handler returns, **Then** all 32 are sent.
4. **Given** a list of 33 messages, **When** the handler returns, **Then** no response message is sent and the trailer status is 8.
5. **Given** a request that contains a second message, **When** it is read, **Then** the handler does not run and the trailer status is 13.
6. **Given** gRPC left off, **When** the same bytes arrive, **Then** they are not treated as a gRPC stream, and the HTTP/1.1 listener is unchanged.

---

### Edge Cases

- A zero-length message in the middle of a list is one empty message. The next message follows it. It still counts toward the 32-message cap.
- The handler sets a trailer status and a legal list. The messages are sent, then that status.
- The list is over the cap and the handler also set a status. The client observes status 8 and no messages.
- A compressed request message is still refused. The handler does not run.
- A compressed response is not produced. Every response message is uncompressed.
- One connection's refusal does not drop a well-formed stream already accepted on another connection.
- An ordinary HTTP/2 or HTTP/3 retrieval, including one whose content type is not gRPC, stays on that protocol's existing path.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-901**: With gRPC on, a handler that supplies an ordered list MUST cause one response message per entry, in that order, then one trailer. The handler MUST run once.
- **FR-902**: A handler that does not supply a list MUST produce the unary response from the previous wave. An empty handler body MUST remain one empty message.
- **FR-903**: A list of zero messages MUST produce no response message and one trailer. That MUST be distinct from one empty message.
- **FR-904**: With HTTP/3 and gRPC both on, the same list MUST produce the same payloads and the same trailer status as HTTP/2. The handler MUST see the HTTP/3 version.
- **FR-905**: With HTTP/3 off, this feature MUST NOT bind a UDP socket.
- **FR-906**: The total of response payloads MUST be at most the configured body limit. One byte over MUST send no response message and MUST use trailer status 8. A total equal to the limit MUST be sent.
- **FR-907**: A list of more than 32 messages MUST send no response message and MUST use trailer status 8. A list of 32 messages inside the body limit MUST be sent.
- **FR-908**: The length prefix of each response message MUST NOT count toward the body limit. Each message MUST be uncompressed.
- **FR-909**: A request that contains a second message, a compressed flag, or a length that does not match MUST NOT run the handler. The trailer status MUST be 13. This feature MUST NOT accept client streaming or bidirectional streaming.
- **FR-910**: gRPC left off MUST leave HTTP/1.1 framing unchanged and MUST NOT decode these bytes as a gRPC stream.
- **FR-911**: This feature MUST NOT add a speed claim or a ranking row. The default ranking command stays the four HTTP/1.1 workloads.

### Key Entities

- **Request message**: The single uncompressed payload the unary wave already accepts. A second request message is a refusal.
- **Response message**: One uncompressed payload in the handler's list. Order is the order the handler supplied.
- **Message list**: Zero to 32 payloads whose total length is at most the body limit. Absent means the unary body.
- **Trailer**: One status after the last response message. Success unless the handler set one, or 8 when the list is over the cap.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-901**: Across 100 three-message calls on HTTP/2, every call returns the three payloads in order and then one success trailer, with the handler counted once per call.
- **SC-902**: A handler that supplies no list still matches the unary acceptance set: one message, including a zero-length message, then one trailer.
- **SC-903**: An empty list returns zero response messages and one trailer, in every trial of that row.
- **SC-904**: With HTTP/3 and gRPC both on, the three-message call matches the HTTP/2 payloads and trailer across 100 calls.
- **SC-905**: A list one byte over the body limit, and a list of 33 messages, each return trailer status 8 and zero response messages. A second request message returns trailer status 13 and does not run the handler.
- **SC-906**: With gRPC left off, every HTTP/1.1 acceptance scenario passes, and the default ranking still meets that specification's lead and 99th-percentile rules.

## Assumptions

- Unary gRPC is already implemented. This wave does not change request framing, content types, the `/Service/Method` path, the POST method, or the HTTP/2 requirement for a trailer request.
- The handler returns once. It does not pause, yield, or receive a later request message. Client streaming and bidirectional streaming stay refused.
- Thirty-two messages is the cap. It matches the existing response-header cap and is not a new operator setting. The body limit remains the existing body limit. Prefixes do not count toward it.
- An oversized list still runs the handler, because the size is known only after the handler returns. The client does not receive the messages. An oversized request still does not run the handler.
- No compression, no gRPC-Web, no `grpc-timeout` cancellation, no public gRPC client, and no ranking row.
- No protobuf codegen. The handler supplies raw message bytes.
- IPv4 only, matching the server.

### Waves around this one

- This wave is not required to finish TCP TLS, the client API, or QUIC extensions.
- Implementation order still finishes those three waves before this code starts.
- It does not change unary gRPC for a handler that supplies no list.
