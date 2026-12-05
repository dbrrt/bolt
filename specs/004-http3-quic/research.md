# Research: HTTP/3 over QUIC

Phase 0 for [plan.md](./plan.md). Compiler inspected: Zig 0.16.0 at the pin in `build.zig.zon`. Crypto inventory below is from that standard library, not from a newer Zig.

## Decision: Opt-in UDP, default off

**Rationale**: The constitution says a new protocol must not slow the claimed HTTP/1.1 workloads. A UDP socket in the wait set changes every worker's poll even if no datagram arrives. Default `http3 = false` means `listen` does not open UDP and the ranking path never submits a UDP operation. Operators who want HTTP/3 set the flag and pass PEM bytes.

**Alternatives considered**: Always bind UDP. Rejected because it changes the ranked event loop. A second process for QUIC. Rejected; this is an in-process library and the handler would stop being a direct call.

## Decision: Implement QUIC in Zig, on `std.crypto`

**Rationale**: Zig 0.16 `std.crypto` provides X25519, AES-GCM, ChaCha20-Poly1305, SHA-256, HKDF, ECDSA P-256, and a certificate parser. That is enough for QUIC v1 with an ECDSA P-256 certificate. `std.crypto.tls.Client` is a TCP TLS client over `std.Io` readers and writers. It is the wrong record layer, the wrong role, and a vtable. RFC 9001 initial protection has published test vectors; those vectors are the conformance seed.

There is no RSA signer in the inspected `std.crypto` tree. This wave accepts ECDSA P-256 keys only. A different key fails at `listen`.

**Alternatives considered**: ngtcp2, quiche, or openssl. Rejected. They are C dependencies, and no claimed workload has shown Zig crypto short. Wrapping `tls.Client` as the QUIC handshake. Rejected; the record layer and the handshake messages differ from RFC 9001.

## Decision: X25519 and two AEAD suites

**Rationale**: Current browsers and curl offer X25519. AES-128-GCM and ChaCha20-Poly1305 are the two suites QUIC stacks actually negotiate. Both primitives exist in `std.crypto`. P-256 key agreement is a second group we do not need for those clients.

**Alternatives considered**: secp256r1 in addition to X25519. Deferred until a real client fails the handshake without it. AES-256-GCM. Deferred; it is optional and adds a second AES path with no measurement.

## Decision: QPACK dynamic table off

**Rationale**: RFC 9204 allows `SETTINGS_QPACK_MAX_TABLE_CAPACITY = 0`. Peers then send the static table and literals only. The HTTP/3 measurement workloads are short plaintext with small headers, so a dynamic table has nothing to win yet. Huffman and the static table are still required. A dynamic-table index is a connection error at capacity 0, which keeps a buggy peer from desynchronizing us.

**Alternatives considered**: Full QPACK with blocked streams. Rejected until a header-heavy measurement shows the static table losing. Sharing the HTTP/2 HPACK dynamic table. Rejected; the encodings differ.

## Decision: NewReno, one recvfrom, no migration, no 0-RTT delivery

**Rationale**: RFC 9002 loss recovery is required by SC-404 (lossy double, exactly-once, in order). NewReno is the controller the RFC specifies as the baseline. CUBIC, `recvmmsg`, and UDP GRO are speed work and need a measurement this wave does not have. Path migration and 0-RTT delivery are named later waves in the spec. Dropping unknown connection ids, discarding 0-RTT datagrams, and closing on a source-address change are the small behaviors that satisfy the refusal stories.

**Alternatives considered**: Ignore loss recovery and only test on a reliable pipe. Rejected; QUIC without recovery is not QUIC, and the spec requires the lossy double. Sending Retry packets. Deferred; the 3× amplification cap covers the abuse case the spec names.

## Decision: Test client stays private

**Rationale**: `zig build test` cannot depend on `curl --http3`, which is often built without QUIC. A test-only client that speaks the same `quic.zig` and `h3.zig` drives the handshake and one retrieval. Exporting it would start the client-API workload the constitution keeps separate. `src/root.zig` does not export it.

**Alternatives considered**: Require curl in CI. Rejected; the HTTP/3-enabled curl build is not pinned. Make the test client the public client. Rejected; that is the later client wave, and this client will be only as complete as the tests.

## Decision: Wave 003 is not a runtime dependency

**Rationale**: Both waves call the same HTTP/1.1 handler. HTTP/3 does not send the HTTP/2 preface and does not share HPACK state. Implementation can proceed after 003 or before it. If 003 has not landed, this wave adds `Version.http_3`. If 003 has landed, it adds `http_3` next to `http_2`. The TCP dispatch from 003 is untouched either way.

**Alternatives considered**: Require 003 to merge first so `version` changes once. Rejected as a process constraint the spec does not need. One shared "HTTP/2 and HTTP/3" module. Rejected; a bug in QPACK or QUIC would sit on the TCP worker's source for cleartext HTTP/2.

## Decision: Certificate bytes, not paths

**Rationale**: The library does not open files on the request path. The caller reads PEM and passes slices that outlive the server. `listen` parses them once and shares the immutable result with workers. No lock on a warm packet. Tests pass a fixture PEM checked into the repo.

**Alternatives considered**: `http3_cert_path` opened inside `listen`. Rejected because the rest of the public API does not do I/O behind the caller's back, and a path complicates the in-memory conformance fixture.
