# Contract: TLS handshake and protocol choice

Parent: [spec.md](../spec.md). Decisions: [research.md](../research.md).

## Startup

`listen` with `tls = true` fails before accept when `tls_cert_pem` or `tls_key_pem` is empty, not PEM, not ECDSA P-256, or the key does not match the certificate. `tls = false` does not read those fields.

## Handshake

| Input | Result | Handler |
|-------|--------|---------|
| TLS 1.3 client hello, matching key exchange, finished verifies | handshake completes | not yet |
| TLS 1.2 or earlier client hello | handshake fails, connection closes | not called |
| certificate verify or finished fails | handshake closes | not called |
| application data before finished | discarded | not called |
| idle timeout during handshake | connection closes | not called |
| cleartext HTTP/1.1 bytes or the HTTP/2 preface as the first flight | handshake fails | not called |

No client-certificate request is sent. No session ticket is sent. Early data is not accepted.

## ALPN

The server's list is `h2`, then `http/1.1`.

| Client list | Selected |
|-------------|----------|
| contains `h2` | HTTP/2 |
| contains `http/1.1` and not `h2` | HTTP/1.1 |
| empty or only other names | HTTP/1.1 |

After HTTP/2 is selected, decrypted bytes are HTTP/2 frames. The 24-byte connection preface is a connection error. After HTTP/1.1 is selected, decrypted bytes follow the HTTP/1.1 framing contract, including smuggling refusal.

## Limits

Header limit 8,192. Body limit 1,048,576. Idle limit 60 seconds. The exact header or body limit is accepted. One byte over is refused. Method policy matches HTTP/1.1, including the extended-method switch.

## Non-regression

With `tls = false`, HTTP/1.1 acceptance scenarios pass, a cleartext HTTP/2 retrieval returns the handler body, and a TLS client hello is still refused.
