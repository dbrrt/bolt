---
title: Limits
description: Header size, body size, idle time, workers, TLS, HTTP/3, and gRPC.
icon: gauge
order: 60
---

With default limits the handler sees `GET`, `HEAD`, and `POST`. `allow_extended_methods` also admits `PUT`, `DELETE`, `OPTIONS`, and `PATCH`.

```zig
var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{
    .max_body_len = 65_536,
    .allow_extended_methods = true,
});
```

Pass a certificate and a key to turn TLS on:

```zig
var server = bolt.Server.init("127.0.0.1", 8443, &handler, .{
    .tls = true,
    .tls_cert_pem = cert_pem,
    .tls_key_pem = key_pem,
});
```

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

The included binary listens on `127.0.0.1:8080`. Pass `--address` and `--port` to change that.
