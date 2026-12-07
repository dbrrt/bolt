# Quickstart: HTTPS Client

No speed claim. `zig build rank` stays the four HTTP/1.1 server workloads.

Do not start this code until the TCP TLS server (wave 005) and the cleartext client (wave 006) are implemented.

## 1. Conformance

```bash
zig build test
```

The tests use the library's TLS server and the certificate from that wave. Rows are in [contracts/https-client.md](./contracts/https-client.md).

- [ ] One HTTPS HTTP/1.1 retrieval returns status 200 and `Hello, World!`
- [ ] One HTTPS HTTP/2 retrieval returns the same body
- [ ] A missing certificate fails before connect
- [ ] A different certificate and a TLS 1.2 peer fail with no status
- [ ] Two sequential requests reuse one handshake
- [ ] A redirect sends no follow-up request
- [ ] `http3` still fails before connect
- [ ] Cleartext client rows and the HTTP/1.1 server suite still pass

## 2. What this does not check

Session resumption, early data, client certificates, HTTP/3, redirect following, and a trust store are out of scope. QUIC extensions stay in wave 007. Do not describe a local sample as a lead.
