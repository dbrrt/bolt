# Quickstart Validation: Fast HTTP Library

How to check the feature without reading the server implementation. Contracts live in [contracts/public-api.md](./contracts/public-api.md), [contracts/framing.md](./contracts/framing.md), and [contracts/ranking.md](./contracts/ranking.md). Entities live in [data-model.md](./data-model.md).

## Prerequisites

- Zig 0.16.0 on `PATH` (`zig version` prints `0.16.0`).
- A POSIX shell.
- Linux for any speed claim. macOS is enough for the acceptance checks below.
- No extra packages. The ranking client is built by `zig build rank`.

## 1. Conformance suite

```text
zig build test
```

Expected: the process exits 0. The suite covers the acceptance scenarios in the spec, including:

- one request, then a second request on the same connection, bodies exact
- `HEAD` carries the same headers and no body
- `Connection: close` refuses a following request
- disagreeing lengths, length mixed with chunked framing, and a bad chunk, each with no following request parsed from the leftover bytes
- header block of 8,192 accepted and 8,193 rejected
- missing `Host` rejected
- a stalled partial request closed without a response built from it
- a well-formed response that preceded a bad request still intact
- a short document body equal to what the handler formatted
- a body at the limit delivered, and one byte over rejected
- three pipelined requests answered in order
- a pipelined batch whose second request is bad
- HTTP/1.0 answered once and closed
- `Expect: 100-continue` granted for that exact token
- a method outside GET, HEAD, and POST answered with `405` when framing is intact
- two connections that do not see each other's bytes

A non-zero exit is a failed feature, including on macOS.

## 2. First request a service author sends

This is the SC-009 check. After `zig build run` serves the plaintext quickstart on `127.0.0.1:8080`:

```text
printf 'GET /plaintext HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n' | nc 127.0.0.1 8080
```

Expected bytes, status and body, ignoring the exact order of extra headers:

- status line `HTTP/1.1 200 OK`
- a `Content-Length` equal to 13
- body `Hello, World!`
- no bytes after the body

The first attempt must match. A handler change that returns a different body must be visible in this exchange without any other configuration.

## 3. Rejection spot check

Against the same listener, a missing host:

```text
printf 'GET /plaintext HTTP/1.1\r\nConnection: close\r\n\r\n' | nc 127.0.0.1 8080
```

Expected: a `400` response or a close with no `200`, and the connection does not stay open for another request.

## 4. Ranking

On Linux only:

```text
zig build rank
```

Expected report, as specified in [contracts/ranking.md](./contracts/ranking.md):

- header contains the machine, the core count, the Bolt backend, and the command `zig build rank`
- four workload sections: `plaintext-keepalive`, `document-keepalive`, `plaintext-pipeline`, `document-pipeline`
- each built member appears in each section with five runs and a median
- `lead:` or `tie:` and a `p99:` line per workload

Score SC-001 through SC-005 from those lines. A `platform: secondary` report, or a report missing a member that built, does not count.

## 5. Backend gate

The top of a Linux `zig build rank` report includes the plaintext comparison of the platform backend against `poll`. If the platform backend does not lead by more than its spread, the claim sections must name `poll` as the Bolt backend. A report that names `io_uring` or `kqueue` without that lead is invalid.
