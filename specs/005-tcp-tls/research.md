# Research: TCP TLS

Phase 0 for [plan.md](./plan.md). Compiler inspected: Zig 0.16.0 at the pin in `build.zig.zon`. Crypto inventory matches [HTTP/3 research](../004-http3-quic/research.md): X25519, AES-GCM, ChaCha20-Poly1305, SHA-256, HKDF, ECDSA P-256, certificate parser. No RSA signer.

## Decision: TLS is a mode of the existing TCP listener, default off

**Rationale**: The constitution says HTTPS stays out of the claim until it has its own suite, and it must not slow the claimed workloads. A listener that peeks at every cleartext connection to decide "maybe TLS" adds a branch to the ranked path. Default off leaves today's classification untouched: HTTP/1.1, cleartext HTTP/2 preface, TLS client hello refused. When the operator sets the flag, that listener is TLS-only. Cleartext bytes fail the handshake.

**Alternatives considered**: Accept both cleartext and TLS on one socket by inspecting the first byte. Rejected; it puts a new branch on the ranked accept path and makes a confused client look like two protocols. A second port inside `listen`. Rejected; the public API is one address and one port.

## Decision: TLS 1.3 server in Zig, not `std.crypto.tls.Client`

**Rationale**: `std.crypto.tls.Client` is a TCP client over `std.Io` readers and writers. This wave is a server. The record layer is TLS 1.3 (RFC 8446): client hello, server hello, encrypted extensions, certificate, certificate verify, finished. The same AEAD suites as HTTP/3 (`TLS_AES_128_GCM_SHA256`, `TLS_CHACHA20_POLY1305_SHA256`) and X25519 match what curl and browsers offer. ECDSA P-256 matches the key `std.crypto` can sign. RFC 8446 has known answer tests; those vectors are the conformance seed.

**Alternatives considered**: OpenSSL or rustls via C. Rejected; no claimed workload has shown Zig crypto short. TLS 1.2. Rejected; it needs RSA or extra cipher suites this tree cannot sign, and it reintroduces renegotiation. Wrapping the future `quic_tls.zig` handshake. Rejected; QUIC's handshake messages are not TLS records. Sharing helper functions for certificate parse, ECDSA verify, HKDF, and AEAD is allowed. Sharing the record state machine is not.

## Decision: Separate certificate fields from HTTP/3

**Rationale**: TCP TLS and HTTP/3 turn on independently. Overloading `http3_cert_pem` would make "set a certificate" imply a UDP socket, or make HTTPS fail because HTTP/3 is off. `tls_cert_pem` and `tls_key_pem` follow the same rules: caller-owned PEM bytes, ECDSA P-256, key must match, empty or wrong fails in `listen` before accept.

**Alternatives considered**: One shared `cert_pem` used by whichever feature is on. Rejected; an operator serving HTTPS only should not set an HTTP/3 field. A filesystem path. Rejected for the same reason as HTTP/3: the rest of the API does not open files inside `listen`.

## Decision: ALPN selects h2 or http/1.1, preface is not repeated

**Rationale**: RFC 7301. The server offers `h2` and `http/1.1`. If the client offers `h2`, select it and hand decrypted bytes to the existing HTTP/2 connection. The client must not send the cleartext preface after ALPN (RFC 9113). If the client offers only `http/1.1`, or sends no ALPN, select HTTP/1.1 and hand decrypted bytes to `processBuffer`. Unknown ALPN values are ignored. If the client offers neither, HTTP/1.1 is the result, which matches a TLS client that never heard of ALPN.

**Alternatives considered**: Require ALPN and fail the handshake when it is absent. Rejected; ordinary HTTPS clients still work with HTTP/1.1 when they send no ALPN. Prior-knowledge HTTP/2 inside TLS in addition to ALPN. Rejected; the spec says that preface is a protocol error once HTTP/2 was selected, and on HTTP/1.1 it is a bad request.

## Decision: No resumption, no early data, no client certificates

**Rationale**: Session tickets and 0-RTT are a second handshake state machine. The spec leaves them out and forbids delivering early data. Client certificates and virtual-host certificate selection need operator policy this wave does not have. One certificate is presented for every name. SNI is parsed and ignored for selection.

**Alternatives considered**: Tickets now, because HTTPS benchmarks often resume. Rejected until an HTTPS measurement shows full handshakes dominating, and that measurement is not a claim in this wave.

## Decision: Private test client, curl for the manual check

**Rationale**: `zig build test` must not depend on a curl built with a particular TLS backend. A test-only client that speaks `tls.zig` drives the handshake, one HTTP/1.1 retrieval, and one ALPN `h2` retrieval. It is not exported. `curl --http1.1` and `curl --http2` against the example server are the manual check in the quickstart.
