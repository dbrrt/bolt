# Contract: HTTPS client

Parent: [spec.md](../spec.md). The cleartext rows stay in the [client contract](../../006-client-api/contracts/client.md). This contract is the `https` rows that contract left closed.

## When HTTPS connects

| Setup | Result |
| --- | --- |
| `https`, certificate named, HTTP/1.1, `GET /plaintext` | status 200, body `Hello, World!` |
| `https`, certificate named, HTTP/2 asked, server selects `h2` | status 200, body `Hello, World!` |
| Two sequential requests, first response allows reuse | one handshake, each body matches its target |
| Status 302 with a location | that status and location, zero follow-up requests |
| Second call while the first is running | `Busy` |
| Reuse after `connection: close` | `Closed` |

The certificate is the server's ECDSA P-256 certificate. The handshake is TLS 1.3. The client offers X25519 and both `TLS_AES_128_GCM_SHA256` and `TLS_CHACHA20_POLY1305_SHA256`. ALPN is `http/1.1` or `h2`, never both.

## When HTTPS fails

| Setup | Result |
| --- | --- |
| `https` with no certificate | `ProtocolUnavailable`, no connect. Same as the client wave |
| `http3` | `ProtocolUnavailable`, no connect |
| Peer certificate differs from the named one | error, no status, no HTTP request written |
| Peer offers only TLS 1.2 | error, no status |
| Caller asked for HTTP/2 and the server selected `http/1.1` | error, no HTTP request written |
| Body buffer one byte short | `TooLarge` |
| Peer stalls past the deadline | `Timeout`, socket closed |

No session ticket is written. No early data is sent. No client certificate is sent.

## Cleartext

`http1` and `h2c` do not consult the certificate. Their client-wave rows still pass.

## Server non-regression

Server acceptance tests do not import this client to pass. `zig build rank` is still the four HTTP/1.1 server workloads. The private TLS test client from the TCP TLS wave is not this API.
