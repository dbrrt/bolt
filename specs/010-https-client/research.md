# Research: HTTPS Client

## Decision: Fill `https` only when the caller names a certificate

**Rationale**: The client wave returns `ProtocolUnavailable` for `https` before connect, and its acceptance set depends on that. Changing every `https` call into a handshake would break that set. A call that passes the server certificate is the new behavior. A call that does not still fails before connect. Tests can tell the two apart.

**Alternatives considered**: A new protocol name beside `https`. Rejected. The client wave already reserved `https` for this hole. Always trusting the peer. Rejected. An unauthenticated client would report a body from anyone who answers the port.

## Decision: Exact certificate match, no system trust store

**Rationale**: The TCP TLS server uses one ECDSA P-256 certificate the operator supplies. The caller of a test, and the operator calling their own server, already has those bytes. Comparing the peer certificate to those bytes is a check a conformance test can pin. A system CA bundle differs per machine and would make the suite depend on the host trust store.

**Alternatives considered**: WebPKI validation. Rejected for this wave. It needs a bundle, a clock, and path building. Pinning a public key and ignoring the certificate bytes. Rejected. The operator's check is the certificate they configured, which is what the server sends.

## Decision: Offer one ALPN value, the one the caller asked for

**Rationale**: The TCP TLS server selects `h2` when the client offers it, otherwise `http/1.1`. If this client offered both, the server would always select HTTP/2 and the caller could not ask for HTTP/1.1. Offering only the requested protocol makes the failure obvious: the server selected something else, so the call fails before an HTTP request. `h2c` stays the cleartext HTTP/2 choice from the client wave. `https` with HTTP/2 asked for is TLS plus ALPN `h2`. `https` without that is TLS plus ALPN `http/1.1`.

**Alternatives considered**: A new enum value. Rejected. It would fork the client wave's protocol set. Offering both and reporting which one came back. Rejected. The caller asked for one protocol and should not have to branch on a surprise.

## Decision: Client role in the TCP TLS module, same suites

**Rationale**: Wave 005 already specifies TLS 1.3, X25519, `TLS_AES_128_GCM_SHA256`, and `TLS_CHACHA20_POLY1305_SHA256`, with no tickets and no early data. A second handshake in the HTTP client would drift from that server. The client role lives next to the server role. The QUIC handshake stays in its own module. The private test client from wave 005 is not the public API.

**Alternatives considered**: Calling the QUIC TLS stack for TCP. Rejected. That stack is record-less QUIC crypto. Linking a C TLS library. Rejected. The constitution keeps the core path in Zig, and wave 005 already refused a second TLS design.

## Decision: Write this plan now, implement after waves 005 and 006

**Rationale**: There is no TCP TLS listener and no public client in the tree yet. Coding HTTPS first would invent both. QUIC extensions are not required. Tasks stay unwritten until the TCP TLS server and the cleartext client exist. The implementation queue remains 005, then 006, then 007, before this code.

**Alternatives considered**: Stubbing the handshake inside the client wave. Rejected there, and rejected again here. The client wave's plan says it does not stub a handshake.
