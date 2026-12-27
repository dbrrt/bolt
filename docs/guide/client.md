---
title: Client
description: One request. You own the response buffers.
icon: send
order: 35
---

`Client.fetch` sends one request and writes the status, headers, and body into buffers you pass in. The default protocol is cleartext HTTP/1.1. `.protocol = .h2c` uses cleartext HTTP/2. `.protocol = .https` needs `tls.cert_pem` and offers either `http/1.1` or `h2`. `.protocol = .http3` needs the same certificate and sends one request after the handshake. A second call on the same `Client` reuses the open connection when the host, port, and protocol match. `timeout_ms` closes the socket and returns `error.Timeout` when the deadline passes. `0` waits until the response completes. Call `deinit` when you are done.

```zig
const bolt = @import("bolt");

var wire: [2048]u8 = undefined;
var headers: [16]bolt.Header = undefined;
var body: [64]u8 = undefined;
var client: bolt.Client = .{};
defer client.deinit();
const got = try client.fetch(.{
    .host = "127.0.0.1",
    .port = 8080,
    .target = "/plaintext",
}, .{
    .wire = &wire,
    .headers = &headers,
    .body = &body,
});
```

`got.status` is 200 and `got.body` is `Hello, World!`. A body that does not fit `body` is `error.BodyTooLarge`. HTTPS or HTTP/3 without a certificate fails before a socket is opened.

```zig
const secure = try client.fetch(.{
    .protocol = .https,
    .host = "127.0.0.1",
    .port = 8443,
    .target = "/plaintext",
    .tls = .{ .cert_pem = cert_pem },
}, .{
    .wire = &wire,
    .headers = &headers,
    .body = &body,
});
```

The certificate must match the server. `.alpn = .h2` asks for HTTP/2 on that TLS connection.

The same call can send a method, headers, and a body:

```zig
const posted = try client.fetch(.{
    .host = "127.0.0.1",
    .port = 8080,
    .method = .POST,
    .target = "/echo",
    .body = "ping",
}, .{
    .wire = &wire,
    .headers = &headers,
    .body = &body,
});
```
