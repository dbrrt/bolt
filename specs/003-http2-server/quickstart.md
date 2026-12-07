# Quickstart: Cleartext HTTP/2

Validation for [spec.md](./spec.md). Implementation steps live in tasks, not here.

## Prerequisites

- Zig 0.16.0 on `PATH`
- A checkout of this repository
- Optional: `curl` built with HTTP/2, for the manual check

## 1. Conformance

```bash
zig build test
```

Expected: the existing HTTP/1.1 suite passes, and the HTTP/2 cases in [contracts/framing.md](./contracts/framing.md) pass on this machine (Linux or macOS).

## 2. One retrieval

Start the example server:

```bash
moon run dev
```

With HTTP/2-capable curl:

```bash
curl --http2-prior-knowledge -sS http://127.0.0.1:8080/plaintext
```

Expected body: `Hello, World!`

```bash
curl --http1.1 -sS http://127.0.0.1:8080/plaintext
```

Expected: the same body, and the status line is HTTP/1.1.

A TLS client to that port is refused. The HTTP/1.1 curl above still works afterward.

## 3. HTTP/1.1 ranking

On Linux, after the feature is implemented:

```bash
zig build rank
```

Expected: the four HTTP/1.1 workloads still meet the lead and p99 rules in the 001 specification. Compare against the report from the parent commit.

## 4. HTTP/2 measurement

```bash
zig build rank -- --protocol h2
```

Expected: two workloads, rates, p50, p99, machine class, and the command. The output is not a comparison and does not say this library leads another server.

## Done when

- [x] Step 1. `zig build test` passed on this macOS machine, including the HTTP/1.1 suite and the HTTP/2 cases.
- [x] Step 2. `curl --http2-prior-knowledge` and `curl --http1.1` against the example server both returned `Hello, World!`. The HTTP/1.1 status line was `HTTP/1.1 200 OK`. A TLS client hello received no bytes.
- [ ] Step 3. Linux `zig build rank` non-regression stays an operator step on the ranking platform.
- [x] Step 4. `zig build rank -- --protocol h2` prints `h2-plaintext-keepalive` and `h2-plaintext-multiplex`, requests per second, p50, p99, machine class, and the command. The text is a measurement and does not say this library leads another server. The check on this machine used `--connections 1 --warmup 0 --duration 1`. The default load remains 64 connections, 1 second warmup, and 3 seconds measured.
