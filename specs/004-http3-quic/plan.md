# Implementation Plan: HTTP/3 over QUIC

**Branch**: `004-http3-quic` | **Date**: 2026-12-04 | **Spec**: [spec.md](./spec.md)

**Input**: Feature specification from `/specs/004-http3-quic/spec.md`

## Summary

Serve HTTP/3 (RFC 9114) on UDP for operators who opt in and provide an ECDSA P-256 certificate. QUIC version 1 (RFC 9000), the QUIC TLS handshake (RFC 9001), and QPACK with a zero dynamic table (RFC 9204) are in this wave. The existing handler is the only callback. The TCP listener and the HTTP/1.1 claim stay on their current path when HTTP/3 is left off, which is the default. Decisions are in [research.md](./research.md).

## Technical Context

**Language/Version**: Zig 0.16.0, pinned in `build.zig.zon`.

**Primary Dependencies**: Zig standard library crypto (`x25519`, `aes_gcm`, `chacha20`, `poly1305`, `sha2`, `hkdf`, `ecdsa`, `p256`, `Certificate`). No C TLS or QUIC library. `std.crypto.tls.Client` is a TCP client and is not used here.

**Storage**: N/A. Each QUIC connection slot is reserved up front: keys, packet-number spaces, a stream table, and a receive scratch. Warm requests do not allocate.

**Testing**: `zig build test` covers RFC 9001 initial-packet vectors, a lossy in-process packet pipe, and one HTTP/3 retrieval through a test-only client. `curl --http3` is a manual check. See [quickstart.md](./quickstart.md).

**Target Platform**: Linux for the HTTP/1.1 non-regression claim. macOS must pass the same HTTP/3 acceptance scenarios. UDP sockets follow the Zig 0.16 rule already used for TCP: on Darwin, create the socket without `SOCK.CLOEXEC` and set `FD_CLOEXEC` and `O_NONBLOCK` with `fcntl`.

**Project Type**: Library, opt-in UDP listener beside the TCP server.

**Performance Goals**: No HTTP/3 speed claim. SC-405: with HTTP/3 off, the four HTTP/1.1 workloads still meet their lead and p99 rules. The default ranking path submits no UDP operation.

**Constraints**: Off by default. Header limit 8,192. Body limit 1,048,576. Idle limit 60 seconds. Concurrent streams default 128. Anti-amplification factor 3 until the handshake completes. Early data is not delivered. One path per connection. IPv4 only.

**Scale/Scope**: QUIC v1 and ALPN `h3` only. NewReno recovery (RFC 9002). ECDSA P-256 certificates. X25519. Two cipher suites: `TLS_AES_128_GCM_SHA256` and `TLS_CHACHA20_POLY1305_SHA256`.

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

Gates are taken from `.specify/memory/constitution.md` v1.0.0.

| Gate | Plan condition | Result |
|------|----------------|--------|
| I. Speed is a measured claim | [contracts/measurement.md](./contracts/measurement.md) is a measurement without a comparison set. HTTP/1.1 claims stay on `zig build rank` with HTTP/3 off. | Pass |
| II. Protocol correctness | [contracts/quic-http3.md](./contracts/quic-http3.md) covers handshake failure, amplification, framing, and exactly-once delivery on the lossy double. Unknown versions and unknown connection ids fail closed. | Pass |
| III. Hot path does no extra work | `http3 = false` does not create a UDP socket and does not submit a UDP operation. TCP classification and `processBuffer` are unchanged. Warm HTTP/3 packets use the slot's buffers. | Pass |
| IV. Conformance and benchmarks gate changes | Vectors and the lossy pipe land as `zig build test`. The HTTP/1.1 ranking is re-run with the flag off. | Pass |
| V. Complexity must win a benchmark | NewReno, not CUBIC. QPACK dynamic table capacity 0. One `recvfrom` per wake, no `recvmmsg` and no second `io_uring`. Those stay out until a measurement names them. | Pass |
| Performance standards | Core code is Zig. Crypto primitives come from `std.crypto`. A C QUIC stack is not introduced. Linux ranks the existing claim. macOS must pass acceptance. | Pass |
| Development workflow | Spec, then this plan. Tasks and implementation follow. Wave 003 is not a runtime dependency. | Pass |

**Post-design re-check**: Passed. The UDP socket exists only when the operator turns the feature on. The public handler does not change. No client API is exported. TCP TLS is not bundled into this design.

## Project Structure

### Documentation (this feature)

```text
specs/004-http3-quic/
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
├── contracts/
│   ├── handler-mapping.md
│   ├── quic-http3.md
│   └── measurement.md
└── tasks.md             # later, /speckit-tasks
```

### Source Code (repository root)

```text
src/
├── quic.zig             # packets, frames, recovery, connection ids
├── quic_tls.zig         # RFC 9001 handshake using std.crypto
├── qpack.zig            # static table and literals, dynamic table capacity 0
├── h3.zig               # HTTP/3 streams over a quic connection
├── io_linux.zig         # UDP fd only when http3 is on
├── io_macos.zig         # same
├── io_poll.zig          # same
├── server.zig           # bind UDP from listen() when Limits.http3 is true
├── conn.zig             # Limits fields only
└── h3_test_client.zig   # test-only client, not exported from root.zig
```

**Structure Decision**: QUIC and HTTP/3 are new modules. The TCP modules gain a UDP socket only behind `Limits.http3`. The test client is compiled into `zig build test` and is not part of the public export list in `src/root.zig`.

## Complexity Tracking

No constitution violation needs an exception. A QUIC stack is large, and the simpler alternative (a C library, or `std.crypto.tls.Client`) does not implement RFC 9000 or a server handshake. The reductions that keep it reviewable are listed in research: capacity-0 QPACK, NewReno, no migration, no 0-RTT delivery, one CID, drop unknown packets.

## Public API

`Limits` gains:

```zig
http3: bool = false,
http3_cert_pem: []const u8 = "",
http3_key_pem: []const u8 = "",
```

`http3 = false` is the default and binds nothing new. `http3 = true` with an empty certificate or key fails in `listen` before accept starts. The PEM bytes are caller-owned and must outlive the server. Paths on disk are the caller's job: read them, then pass the bytes.

`Server.init` is unchanged. `Request.version` does not grow a tag in this wave unless wave 003 has already added `http_2`. This wave adds `http_3` beside whatever tags exist at implementation time. The migration note is in [contracts/handler-mapping.md](./contracts/handler-mapping.md).

No new public client type.

## UDP and the worker

When `http3` is false, worker setup is the setup that exists today.

When `http3` is true, `listen` binds one non-blocking IPv4 UDP socket per worker, `SO_REUSEPORT`, same address and port as TCP. Darwin uses `fcntl` for close-on-exec and non-blocking, same as the TCP sockets. Each worker adds that fd to its existing `poll`, `kqueue`, or `io_uring` wait. A readable UDP fd calls `recvfrom` once and demuxes on the destination connection id. Completions for TCP are unchanged. No UDP submission is queued when the flag is off.

`recvmmsg`, GRO, and a dedicated UDP ring are not in this wave.

## Handshake and limits

- Accept QUIC version `0x00000001` only. Other versions get a Version Negotiation packet, still subject to the 3× amplification cap.
- ALPN must be `h3`.
- Certificate and key: ECDSA P-256. Other key types fail at `listen`.
- Groups: X25519. Cipher suites: AES-128-GCM-SHA256 and ChaCha20-Poly1305-SHA256.
- Do not send a Retry packet. Do not install 0-RTT keys for application data. 0-RTT datagrams are discarded.
- Do not send `NEW_CONNECTION_ID`. One server-chosen 8-byte connection id.
- A datagram whose destination connection id matches nothing is dropped, with no reply.
- Until the handshake completes, bytes sent to that remote address stay ≤ 3 × bytes received from it.
- Path change (source address differs from the verified handshake address) closes the connection. No `PATH_CHALLENGE` migration.
- Recovery is NewReno with the RFC 9002 initial window and probe timeout. The lossy test double must still deliver each accepted body once, in order.

## HTTP/3

Control stream, QPACK encoder stream, and QPACK decoder stream are the three unidirectional streams each side opens. A second control stream is a connection error. Request streams are client-initiated bidirectional. Push is not offered.

QPACK settings: `MAX_TABLE_CAPACITY = 0`, `BLOCKED_STREAMS = 0`, `MAX_FIELD_SECTION_SIZE = max_head_len`. The decoder accepts the static table, string literals, and Huffman. A dynamic-table reference is a connection error because the capacity is 0.

Handler mapping matches wave 003: one call at a time, body window granted to the selected stream, headers for parked streams in a 64 KiB arena, worker body buffer for the selected body. `:scheme` must be `https`.

## Waves after this one

Specified, not tasked, and not part of this implementation:

1. [TCP TLS](../005-tcp-tls/plan.md) — HTTPS and HTTP/2 via ALPN. Own certificate fields. Does not replace `quic_tls.zig`.
2. [Client role](../006-client-api/plan.md) — public request API for HTTP/1.1 and cleartext HTTP/2. The test client in this wave stays private.
3. [QUIC extensions](../007-quic-extensions/plan.md) — path migration, early data delivered to the handler, and a narrow WebTransport session. None of them run on the HTTP/1.1 hot path.
