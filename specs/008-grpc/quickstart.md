# Quickstart: gRPC Unary Calls

No speed claim. `zig build rank` stays the four HTTP/1.1 workloads and does not turn gRPC on.

## 1. Conformance

```bash
zig build test
```

The gRPC tests cover one HTTP/2 unary call, the refusal rows in [contracts/grpc.md](./contracts/grpc.md), and the rule that gRPC off does not change HTTP/1.1. The HTTP/3 unary call is part of this run only after wave 004 can send trailers. Until then the HTTP/3 test is not expected to pass, and this step is not ticked for HTTP/3.

- [ ] HTTP/2 unary and the refusal rows pass
- [ ] HTTP/1.1 suite still passes with gRPC left off
- [ ] HTTP/3 unary passes after wave 004 trailers exist

## 2. What this does not check

A public client, streaming, compression, gRPC-Web, and `grpc-timeout` cancellation are out of scope. QUIC path migration and WebTransport stay in wave 007. Do not describe a local sample as a lead.
