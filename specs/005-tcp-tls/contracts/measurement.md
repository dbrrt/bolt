# Contract: HTTPS and negotiated HTTP/2 measurement

This is a measurement, not a speed claim. It does not say "fastest" and it does not report a lead. The HTTP/1.1 ranking command is unchanged and runs with TLS off.

## Workloads

| Name | What is measured |
|------|------------------|
| `https-plaintext-keepalive` | one TLS 1.3 session, HTTP/1.1, one request at a time, body `Hello, World!` |
| `h2-tls-plaintext-keepalive` | one TLS 1.3 session, ALPN `h2`, one stream at a time, body `Hello, World!` |
| `h2-tls-plaintext-multiplex` | one TLS 1.3 session, ALPN `h2`, 8 streams at a time, body `Hello, World!` |

A sample counts only when the handshake succeeded, the status is 200, and the body is `Hello, World!`.

## Report

Each report names the machine, the command, the workload, requests per second, p50, and p99. The command includes the TLS flag and the certificate fixture. A report with no comparison set is not presented as a speed claim.

Default load matches the local bench shape when someone runs it by hand: 64 connections, 1 second warmup, 3 seconds measured. That local run is not the Linux ranking procedure.

## Non-regression

`zig build rank` does not open a TLS listener. Re-running it with this feature compiled in and TLS left off is the gate for the four HTTP/1.1 workloads.
