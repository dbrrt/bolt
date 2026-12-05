# Quickstart: Client API

Validates [spec.md](./spec.md). The contract is [contracts/client.md](./contracts/client.md).

## Prerequisites

Zig 0.16.0 on `PATH`. No extra services. Tests start the library server themselves.

## 1. Conformance

```bash
zig build test
```

Expected: HTTP/1.1 retrieval, cleartext HTTP/2 retrieval, sequential reuse, short buffer, timeout, redirect, cookie not replayed, and `https` / `http3` refused before connect. Existing server tests still pass.

## 2. Example call

A short example next to the server example requests `GET /plaintext` on `127.0.0.1` and the port of a running cleartext server, protocol HTTP/1.1, and prints the body.

Expected body: `Hello, World!`.

The same example with cleartext HTTP/2 selected prints the same body.

## 3. Ranking

On Linux, `zig build rank` still meets the HTTP/1.1 contract. The client is not a ranked workload. This step is the operator's.

## Done when

- [ ] `zig build test` passes, including the new client cases.
- [ ] The example prints `Hello, World!` for HTTP/1.1 and for cleartext HTTP/2.
- [ ] Asking for HTTPS or HTTP/3 fails before a connection.
- [ ] Linux `zig build rank` still meets the HTTP/1.1 contract.
