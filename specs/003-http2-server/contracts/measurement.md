# Contract: HTTP/2 Measurement

This wave does not add a speed claim. It adds a measurement and a non-regression gate.

## Non-regression

Before the wave is accepted, run the published HTTP/1.1 ranking on Linux:

```bash
zig build rank
```

The report must still satisfy SC-001 through SC-005 of [`specs/001-fast-http-library/spec.md`](../../001-fast-http-library/spec.md). Record the previous report and the new one in the change. A loss larger than this library's own run-to-run spread on any of the four workloads blocks the change.

The default ranking command does not open HTTP/2 connections and does not include HTTP/2 rows. HTTP/3 stays off.

## HTTP/2 measurement

Not a claim. No comparison set is defined here. The report must not use the words "fastest" or "lead".

```bash
zig build rank -- --protocol h2
```

| Workload | Meaning |
| --- | --- |
| `h2-plaintext-keepalive` | Cleartext HTTP/2, one stream at a time, reused connection, body `Hello, World!` |
| `h2-plaintext-multiplex` | Cleartext HTTP/2, 8 streams in flight per connection, same body |

Client load matches the local bench shape unless the operator overrides it: 64 connections, 1 second warmup, 3 seconds measured. The ranking-platform note may raise that to the HTTP/1.1 ranking's published load later. The report prints, for this library only:

- workload name
- requests per second
- 50th and 99th percentile latency
- machine class (CPU, core count, OS)
- the command line

A response counts only when `:status` is 200 and the body is `Hello, World!`.

## What is not in the report

- C, C++, Rust, Fastify, or any other HTTP/2 server
- A pass/fail lead line
- The four HTTP/1.1 workloads (those stay on `zig build rank` with no `--protocol`)
