# Quickstart: gRPC Unary Calls

No speed claim. `zig build rank` stays the four HTTP/1.1 workloads and does not turn gRPC on.

## 1. Conformance

```bash
zig build test
```

The gRPC tests cover one HTTP/2 unary call, the same call on HTTP/3, the refusal rows in [contracts/grpc.md](./contracts/grpc.md), and the rule that gRPC off does not change HTTP/1.1. The HTTP/3 response for an accepted call is HEADERS, DATA, then trailer HEADERS. Ordinary HTTP/3 responses are unchanged.

- [x] HTTP/2 unary and the refusal rows pass
- [x] HTTP/1.1 suite still passes with gRPC left off
- [x] HTTP/3 unary passes

## 2. What this does not check

A public client, streaming, compression, gRPC-Web, and `grpc-timeout` cancellation are out of scope. QUIC path migration and WebTransport stay in wave 007. Do not describe a local sample as a lead.
