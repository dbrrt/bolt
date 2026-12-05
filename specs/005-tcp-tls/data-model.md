# Data Model: TCP TLS

## Limits

| Field | Default | Rule |
|-------|---------|------|
| `tls` | false | When false, the listener is today's cleartext listener |
| `tls_cert_pem` | empty | Required when `tls` is true. ECDSA P-256. Parsed in `listen` |
| `tls_key_pem` | empty | Required when `tls` is true. Must match the certificate |

These fields are not the HTTP/3 certificate fields. Setting one pair does not set the other.

## Connection slot

One TCP connection in TLS mode has:

| State | Holds | Lifetime |
|-------|--------|----------|
| `handshake` | transcript hash, key shares, handshake keys | until finished or the slot is freed; then wiped |
| `application` | client and server traffic keys, sequence numbers | until the connection closes; then wiped |
| `alpn` | `http/1.1` or `h2` | chosen once, at the end of the handshake |
| `plain` | decrypted bytes not yet parsed | drained into the HTTP/1.1 buffer or the HTTP/2 connection |

The certificate and parsed public key are read-only and shared across workers after `listen`. Warm application records do not look up a certificate and do not allocate.

## Record

A TLS record is type, version, length, and payload. Ciphertext records carry the explicit nonce and the authentication tag. A length above 2^14 + 256 closes the connection. A decrypted handshake message that violates the transcript closes the connection.

## Selected protocol

| Client offer | Result |
|--------------|--------|
| includes `h2` | HTTP/2, no connection preface |
| includes `http/1.1` and not `h2` | HTTP/1.1 |
| absent or only unknown names | HTTP/1.1 |
| cleartext preface after `h2` | connection error, handler not called |

## What this wave does not store

Session tickets, early-data keys, client certificates, and a certificate list. SNI is read and discarded.
