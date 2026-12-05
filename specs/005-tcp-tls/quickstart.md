# Quickstart: TCP TLS

Validates [spec.md](./spec.md). Does not replace the contracts.

## Prerequisites

Zig 0.16.0 on `PATH`. A local ECDSA P-256 certificate and key fixture, created for tests and not committed as a real secret. `curl` with HTTP/2 support for the manual check.

## 1. Conformance

```bash
zig build test
```

Expected: the TLS vector tests, the HTTP/1.1 retrieval over TLS, the ALPN `h2` retrieval, and the refusal cases pass. Existing HTTP/1.1 and cleartext HTTP/2 tests still pass.

## 2. Manual server

Run a server that sets `tls = true` and passes the fixture PEM bytes, on `127.0.0.1:8443`.

```bash
curl --http1.1 -fsS https://127.0.0.1:8443/plaintext --insecure
curl --http2 -fsS https://127.0.0.1:8443/plaintext --insecure
```

Expected: both print `Hello, World!`. `--insecure` is required because the fixture is not a public trust anchor.

A cleartext request to that port fails and does not print a body:

```bash
curl --http1.1 -fsS http://127.0.0.1:8443/plaintext
```

## 3. Cleartext non-regression

With TLS left off, `curl --http1.1` and `curl --http2-prior-knowledge` against the cleartext port both print `Hello, World!`. A TLS client hello on that port receives no HTTP response.

## 4. Ranking

On Linux, `zig build rank` with TLS left off still meets the HTTP/1.1 ranking contract. This step is the operator's. A macOS run is a correctness check, not the claim.

## Done when

- [ ] `zig build test` passes, including the new TLS cases.
- [ ] HTTPS HTTP/1.1 and ALPN HTTP/2 both return `Hello, World!`.
- [ ] Cleartext on a TLS listener fails. TLS left off still serves cleartext HTTP/1.1 and prior-knowledge HTTP/2.
- [ ] Linux `zig build rank` with TLS off still meets the HTTP/1.1 contract.
