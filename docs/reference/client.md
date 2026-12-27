---
title: Client
description: One request, caller-owned buffers.
icon: send
order: 95
---

`Client.fetch` takes a `Call` and `Buffers`. The default protocol is `http1`. `h2c` is cleartext HTTP/2. `https` needs `tls.cert_pem` and offers only the `alpn` you set. `http3` needs `tls.cert_pem` and opens UDP only after that certificate is present. A missing certificate returns `error.Crypto` before connect.

| Field | Default | Purpose |
| --- | --- | --- |
| `protocol` | `.http1` | Cleartext HTTP/1.1 |
| `host` | | IPv4 address |
| `port` | | TCP port |
| `method` | `.GET` | Request method |
| `target` | `"/"` | Path, starting with `/` |
| `headers` | empty | Extra request headers, at most 32 |
| `body` | empty | Request body |
| `tls.cert_pem` | `""` | Certificate PEM. Required for `https` |
| `alpn` | `.http1` | HTTPS only. `.h2` selects HTTP/2 |
| `timeout_ms` | `0` | Close the socket and return `error.Timeout` after this many milliseconds. `0` waits |

`Buffers.wire` holds the raw response. Header names and values alias that buffer. `Buffers.body` receives the decoded body. `Result.header(name)` is case-insensitive.

A second `fetch` on the same `Client` reuses the open connection when the host, port, and protocol match. Call `deinit` to close it.

A short `body` buffer is `error.BodyTooLarge`. A short `wire` buffer is `error.NoSpace`. A bad IPv4 address is `error.BadAddress`. A passed deadline is `error.Timeout`.
