---
title: Limits
description: Header size, body size, idle time, workers, and extended methods.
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

| Field | Default | Purpose |
| --- | --- | --- |
| `max_head_len` | 8,192 | Reject a header block larger than this |
| `max_body_len` | 1,048,576 | Reject a body larger than this, after chunked decoding |
| `idle_timeout_ms` | 60,000 | Close a connection idle for this many milliseconds |
| `workers` | `null` | One worker per CPU, from 1 to 128 |
| `allow_extended_methods` | `false` | Also accept `PUT`, `DELETE`, `OPTIONS`, and `PATCH` |

The included binary listens on `127.0.0.1:8080`. Pass `--address` and `--port` to change that.
