# Contract: HTTP/3 client

Parent: [spec.md](../spec.md). Cleartext rows stay in the [client contract](../../006-client-api/contracts/client.md). HTTPS rows stay in the [HTTPS contract](../../010-https-client/contracts/https-client.md).

## One request

| Setup | Result |
| --- | --- |
| `http3`, certificate named, `GET /plaintext` | status 200, body `Hello, World!` |
| The same call, bytes ordered on the wire | handshake Finished, then the request. No 0-RTT request |
| Two sequential requests on one connection | one handshake, each body matches its target |
| Status 302 with a location | that status and location, zero follow-up requests |
| Second call while the first is running | `Busy` |
| Body buffer one byte short | `TooLarge` |
| Peer stalls past the deadline | `Timeout`, socket closed |

`:scheme` is `https`. ALPN is `h3`. The suites are `TLS_AES_128_GCM_SHA256` and `TLS_CHACHA20_POLY1305_SHA256`, with X25519. The certificate is the HTTP/3 server's ECDSA P-256 certificate.

## Failures

| Setup | Result |
| --- | --- |
| `http3` with no certificate | `ProtocolUnavailable`, no connect |
| `https` with no certificate | `ProtocolUnavailable`, no connect. Unchanged |
| Peer certificate differs | error, no status, no request written |
| Peer does not select `h3` | error, no request written |
| Source address would have to change | this client does not send that request |

## Privacy

`h3_test_client` is not this API. `zig build rank -- --protocol h3` still drives that private client. This wave does not add a ranking row and does not change that measurement's text.

## Server non-regression

Server acceptance tests do not import this client to pass. Default `zig build rank` is still the four HTTP/1.1 server workloads.
