# Quickstart: HTTP/3 over QUIC

Validation for [spec.md](./spec.md). The test client is part of `zig build test`. It is not the public API.

## Prerequisites

- Zig 0.16.0
- This checkout
- Optional: `curl` built with HTTP/3, for the manual check

The default server does not speak HTTP/3. Conformance uses a P-256 fixture under the test binary.

## 1. Conformance

```bash
zig build test
```

Expected:

- Existing HTTP/1.1 tests pass
- RFC 9001 initial-packet vectors pass
- The lossy pipe delivers one body once, in order
- A bad handshake, an oversize header, and an oversize body do not call the handler
- With the feature left off, no UDP socket is required for the HTTP/1.1 tests

## 2. Manual retrieval

Run a server that sets `http3 = true` and passes a P-256 certificate and key, on `127.0.0.1:8080`.

```bash
curl --http3 -sS --insecure https://127.0.0.1:8080/plaintext
```

Expected body: `Hello, World!`

On the same process, HTTP/1.1 still answers:

```bash
curl --http1.1 -sS http://127.0.0.1:8080/plaintext
```

If curl is built without HTTP/3, skip this step. Step 1 is the gate.

## 3. HTTP/1.1 ranking

On Linux, with HTTP/3 left off:

```bash
zig build rank
```

Expected: the four HTTP/1.1 workloads still meet their lead and p99 rules.

## 4. HTTP/3 measurement

```bash
zig build rank -- --protocol h3
```

Expected: two workloads, rates, percentiles, machine class, and the command. No comparison and no lead line.

## Done when

- Step 1 passes on Linux and macOS
- Step 3 shows no HTTP/1.1 regression
- Step 4 prints a measurement without a speed claim
- A default `Server.init` still binds TCP only
