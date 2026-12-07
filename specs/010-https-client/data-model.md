# Data Model: HTTPS Client

Parent: [spec.md](./spec.md). One TCP connection. No pool. No session cache.

## Call

Extends the client wave's request. New fields are optional so a cleartext call stays valid.

| Field | Rule |
| --- | --- |
| Protocol | `https` for this wave. `http1` and `h2c` stay cleartext. `http3` still fails before connect |
| Certificate | PEM bytes the caller accepts. Empty or absent with `https` fails before connect |
| HTTP/2 | When set, ALPN is `h2` only. When unset, ALPN is `http/1.1` only |
| Request | Method, target, headers, optional body. Caller-owned for the call |
| Body buffer | Caller-owned. A response larger than it fails. No short success |
| Deadline | The client wave's deadline, covering the handshake and the response |

## Handshake result

Held on the client connection until `close`. Not shared across connections.

| Field | Rule |
| --- | --- |
| Peer certificate | Must equal the certificate parsed from the caller's PEM. One certificate. No chain |
| Suite | `TLS_AES_128_GCM_SHA256` or `TLS_CHACHA20_POLY1305_SHA256`. X25519. TLS 1.3 only |
| ALPN | The one value offered. Anything else fails before HTTP bytes are written |
| Tickets | None sent, none stored |
| Early data | Not offered |
| Client certificate | Not sent |

A mismatch closes the socket. The caller receives an error and no status, headers, or body.

## Connection

| Field | Rule |
| --- | --- |
| In flight | At most one request. A second overlapping call fails |
| Reuse | Allowed when the HTTP response would allow it on the cleartext client. The next request does not handshake again |
| Closed | The next request fails until the caller connects again |

Redirect status is returned. No second target is stored. `Set-Cookie` is a response header and is not stored.

## What is not stored

No trust anchors beyond the certificate on this call. No session ticket. No cookie jar. No DNS result. The handshake keys die with the connection.
