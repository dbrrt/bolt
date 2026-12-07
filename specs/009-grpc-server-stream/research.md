# Research: Server-Streaming gRPC

## Decision: One request message, many response messages, handler returns once

**Rationale**: The unary wave already runs the handler once and writes one response message. Server streaming is that same call with an ordered list in place of the single body. The handler does not yield and does not read a later request message. Client streaming and bidirectional streaming need a handler that stays on the call. Those stay the unary refusal: a second request message is trailer 13 and the handler does not run.

**Alternatives considered**: A callback per response message. Rejected. It is a second handler shape, and the constitution keeps one callback. Accepting a second request message as the start of client streaming. Rejected. The unary contract refuses it, and this wave does not widen that hole.

## Decision: The list is additive. An unset list stays unary

**Rationale**: Existing handlers write a body and return. If supplying no list changed that body into zero messages, every unary call would break. The list replaces the body only when the handler supplies one. A list of one message is one response message. A list of zero messages is a trailer and no response message, which is the one case unary cannot express.

**Alternatives considered**: A new handler type for streaming. Rejected. Call sites that do not stream would have to change. Treating an empty body as zero messages. Rejected. Unary already sends one empty message for an empty body.

## Decision: Cap the list at 32 messages and the existing body limit

**Rationale**: Response headers already stop at 32. Reusing that bound avoids a new operator knob. The sum of the payloads uses `max_body_len`. The five-byte prefix on each message does not count, matching unary, where the prefix is outside the limit. One byte over, or a 33rd message, sends nothing and uses trailer 8. The handler has already returned, so this refusal is not "handler skipped". The client still must not see a partial list.

**Alternatives considered**: A new `Limits` field for the message count. Rejected. Two caps for one list is a knob nobody asked to tune. Sending the messages that fit and then status 8. Rejected. A client cannot tell a short success from a truncated stream.

## Decision: Same flag, same codec, no rank row

**Rationale**: `Limits.grpc` already gates unary. A second flag would make "gRPC on" mean two different servers. The codec writes one prefix per message and the same trailer names. `grpc = false` still does not touch the HTTP/1.1 loop and does not bind UDP. There is no streaming speed claim, so there is no ranking row.

**Alternatives considered**: Always parsing a sequence of prefixes when the content type matches. Rejected. That reads gRPC framing on the path principle III keeps free of extra work. Compression. Rejected. Unary refuses a non-zero flag, and this wave does not add a compressor.

## Decision: Write this plan now, implement after waves 005–007

**Rationale**: The behavior does not depend on TCP TLS, the public client, or QUIC extensions. Unary HTTP/2 and HTTP/3 already send a trailer. The implementation queue is still wave 005, then 006, then 007. Starting this code first would jump that queue. Tasks stay unwritten until that order is done.

**Alternatives considered**: Task this wave immediately because unary is done. Rejected for the queue. Blocking the design on a public gRPC client. Rejected. The server contract can be tested from the private test client, the same way unary was.
