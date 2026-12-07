# Quickstart: Server-Streaming gRPC

No speed claim. `zig build rank` stays the four HTTP/1.1 workloads and does not turn gRPC on.

Do not start this code until waves 005, 006, and 007 are implemented. This page is the check for that later work.

## 1. Conformance

```bash
zig build test
```

The streaming tests cover a three-message HTTP/2 call, the same call on HTTP/3, an empty list, an unset list still matching unary, a 32-message list at the body limit, a list one byte over that limit, a 33-message list, and a second request message. The rows are in [contracts/stream.md](./contracts/stream.md).

- [ ] Three HTTP/2 messages arrive in order, then one trailer, with the handler called once
- [ ] An unset list still matches unary, including one empty message
- [ ] An empty list sends no response message
- [ ] The oversized rows return trailer 8 and no messages
- [ ] A second request message returns trailer 13 and skips the handler
- [ ] HTTP/1.1 still passes with gRPC left off
- [ ] The HTTP/3 three-message call matches HTTP/2

## 2. What this does not check

Client streaming, bidirectional streaming, compression, a public gRPC client, and a ranking row are out of scope. TCP TLS, the public client, and QUIC extensions are earlier waves. Do not describe a local sample as a lead.
