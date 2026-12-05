# Quickstart: QUIC Extensions

Validates [spec.md](./spec.md). Requires the HTTP/3 server from [004](../004-http3-quic/quickstart.md) to exist. The contract is [contracts/extensions.md](./contracts/extensions.md).

## Prerequisites

Zig 0.16.0 on `PATH`. HTTP/3 tests already pass. No extra services. The private test client drives all three sets.

## 1. Conformance

```bash
zig build test
```

Expected: the path set, the early-data set, and the WebTransport set pass, and existing HTTP/3 and HTTP/1.1 tests still pass. A failure in one set is named for that set.

## 2. What a manual client would see

There is no public client in this wave. The manual check is the test names:

- Path: a verified address change returns `Hello, World!`. An unverified change does not.
- Early data: one delivery, and a replay does not call the handler again.
- WebTransport off: a session is refused and a normal retrieval still returns `Hello, World!`.
- WebTransport on: one stream payload and one datagram arrive once.

## 3. Ranking

On Linux, `zig build rank` with HTTP/3 left off still meets the HTTP/1.1 contract. This step is the operator's. A macOS run is a correctness check, not the claim.

## Done when

- [ ] `zig build test` passes, including the three new sets.
- [ ] HTTP/3 left off still serves no UDP socket, and HTTP/1.1 tests still pass.
- [ ] Linux `zig build rank` with HTTP/3 off still meets the HTTP/1.1 contract.
