# Contract: HTTP/3 Measurement

No speed claim is defined for HTTP/3. The default ranking path does not turn the feature on.

## Non-regression

```bash
zig build rank
```

HTTP/3 stays off. The report must still satisfy the four HTTP/1.1 lead and p99 rules in [`specs/001-fast-http-library/spec.md`](../../001-fast-http-library/spec.md). A loss beyond this library's run-to-run spread blocks the change. The report contains no HTTP/3 rows.

## Measurement

```bash
zig build rank -- --protocol h3
```

This mode turns HTTP/3 on with the in-tree test certificate. It is not the default server configuration.

| Workload | Meaning |
| --- | --- |
| `h3-plaintext-keepalive` | One stream at a time, reused QUIC connection, body `Hello, World!` |
| `h3-plaintext-multiplex` | 8 streams in flight, same body |

Load, unless overridden: 64 connections, 1 second warmup, 3 seconds measured. The report prints workload, requests per second, p50, p99, machine class, and the command. A response counts when `:status` is 200 and the body is `Hello, World!`.

The report has no comparison set and must not say "fastest" or "lead".
