# Data Model: HTTP/3 Client

Parent: [spec.md](./spec.md). One QUIC connection. No pool. The private test client is a different object.

## Call

| Field | Rule |
| --- | --- |
| Protocol | `http3`. `http1` and `h2c` stay cleartext and ignore this model. `https` is the HTTPS client wave |
| Certificate | PEM bytes the caller accepts. Empty or absent fails before a UDP socket is opened |
| Address | IPv4 address and port. No DNS |
| Request | Method, target, headers, optional body. Caller-owned for the call |
| Body buffer | Caller-owned. A response larger than it fails |
| Deadline | Covers the handshake and the response |

The client writes `:scheme` as `https`, `:method` and `:path` from the request, and `:authority` from the caller's host header. The caller does not write those pseudo-headers.

## Connection

Owned by the public client connection. Not a `UdpSlot` on the server, and not the test client's connection.

| Field | Rule |
| --- | --- |
| Handshake | Finished before the request is written. 0-RTT keys are not installed for sending |
| Peer certificate | Must equal the certificate parsed from the caller's PEM |
| Suite | `TLS_AES_128_GCM_SHA256` or `TLS_CHACHA20_POLY1305_SHA256`. X25519. QUIC v1 |
| ALPN | `h3` only |
| Source address | The address the call bound. This wave does not change it |
| In flight | At most one request stream. An overlapping call fails |
| Reuse | A second request on the same connection after the first response, without a new handshake |

A certificate mismatch or a failed handshake closes the socket. The caller receives an error and no status.

## What is not stored

No trust anchors beyond this call's certificate. No 0-RTT ticket. No path validation state. No WebTransport session. Redirect targets and cookies are not stored. The test client's measurement counters are not on this object.
