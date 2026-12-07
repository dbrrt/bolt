# Quickstart: HTTP/3 Client

No speed claim. `zig build rank` stays the four HTTP/1.1 server workloads. `zig build rank -- --protocol h3` stays the private test client and stays a measurement.

Do not start this code until waves 005, 006, and 007 are implemented. The technical dependency is the cleartext client (wave 006). Wave 004 is already implemented.

## 1. Conformance

```bash
zig build test
```

The tests use the library's HTTP/3 server and its certificate. Rows are in [contracts/http3-client.md](./contracts/http3-client.md).

- [ ] One HTTP/3 retrieval returns status 200 and `Hello, World!`
- [ ] The request is sent only after the handshake finishes
- [ ] A missing certificate fails before connect
- [ ] A different certificate fails with no status
- [ ] Two sequential requests reuse one handshake
- [ ] A redirect sends no follow-up request
- [ ] A short buffer and a stalled peer fail with no successful body
- [ ] Cleartext client rows and the HTTP/1.1 server suite still pass
- [ ] The private test client is still unexported

## 2. What this does not check

0-RTT, path migration, and WebTransport stay in wave 007. HTTPS over TCP stays in wave 010. Do not describe a local sample as a lead.
