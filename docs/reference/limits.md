---
title: Limits
description: Defaults for headers, bodies, streams, HTTP/3, TLS, and gRPC.
icon: gauge
order: 150
---

| Field | Default | Purpose |
| --- | --- | --- |
| `max_head_len` | 8,192 | Reject a header block larger than this |
| `max_body_len` | 1,048,576 | Reject a body larger than this, after chunked decoding |
| `idle_timeout_ms` | 60,000 | Close a TCP connection whose request stays incomplete for this many milliseconds. A TCP connection with no request in progress stays open. HTTP/3 connections use it as their idle timeout |
| `workers` | `null` | One worker per CPU, from 1 to 128 |
| `allow_extended_methods` | `false` | Also accept `PUT`, `DELETE`, `OPTIONS`, and `PATCH` |
| `max_concurrent_streams` | 128 | Cap HTTP/2 and HTTP/3 streams. A higher value becomes 128 |
| `http3` | `false` | Also answer HTTP/3. HTTP/1.1 and HTTP/2 stay on |
| `http3_cert_pem` | `""` | Certificate PEM. Required when `http3` is on |
| `http3_key_pem` | `""` | Key PEM that matches that certificate |
| `http3_retry` | `false` | Answer an empty-token Initial with Retry |
| `tls` | `false` | TLS 1.3 on the TCP listener |
| `tls_cert_pem` | `""` | Certificate PEM. Required when `tls` is on |
| `tls_key_pem` | `""` | Key PEM that matches that certificate |
| `grpc` | `false` | Decode gRPC on HTTP/2, and on HTTP/3 when that listener is on |
| `grpc_gzip` | `false` | Accept `grpc-encoding: gzip` on one message |
| `dual_stack` | `false` | On a `::` bind, also accept IPv4-mapped connections |
| `websocket_h2` | `false` | Not implemented. `true` keeps the server from starting |
| `tls_resumption` | `false` | Not implemented. `true` keeps the server from starting |
| `qpack_capacity` | `0` | Not implemented. Any other value keeps the server from starting |

`Backend` is `auto`, `poll`, `kqueue`, or `io_uring`. `auto` picks `kqueue` on macOS, `io_uring` on Linux, and `poll` elsewhere.

A missing or mismatched certificate keeps the server from starting. TLS uses `tls_cert_pem` and `tls_key_pem`. HTTP/3 uses `http3_cert_pem` and `http3_key_pem`.
