# Implementation Plan: TCP TLS

**Branch**: `005-tcp-tls` | **Date**: 2026-12-05 | **Spec**: [spec.md](./spec.md)

**Input**: Feature specification from `/specs/005-tcp-tls/spec.md`

## Summary

Add an opt-in TLS 1.3 mode to the existing TCP listener. The operator passes an ECDSA P-256 certificate and key. After the handshake, ALPN `h2` continues in the cleartext HTTP/2 connection, and anything else continues in the HTTP/1.1 parser. Default off leaves the ranked cleartext path unchanged. Decisions are in [research.md](./research.md).

## Technical Context

**Language/Version**: Zig 0.16.0, pinned in `build.zig.zon`.

**Primary Dependencies**: Zig standard library crypto (`x25519`, `aes_gcm`, `chacha20`, `poly1305`, `sha2`, `hkdf`, `ecdsa`, `p256`, `Certificate`). No C TLS library. `std.crypto.tls.Client` is not used.

**Storage**: N/A. Handshake keys and the transcript hash live on the connection slot and are wiped when the handshake finishes or the slot is freed. The certificate is parsed once in `listen` and shared read-only. Warm application records do not allocate.

**Testing**: `zig build test` covers RFC 8446 record and handshake vectors, one HTTP/1.1 retrieval, one ALPN `h2` retrieval, and the refusal set. `curl` is a manual check. See [quickstart.md](./quickstart.md).

**Target Platform**: Linux for the HTTP/1.1 non-regression claim. macOS must pass the same TLS acceptance scenarios. Socket creation stays on the existing Darwin rule.

**Project Type**: Library. A mode of the TCP server, not a second server type.

**Performance Goals**: No HTTPS speed claim. With TLS off, the four HTTP/1.1 workloads still meet their lead and p99 rules. The default ranking path does not enter the TLS record parser.

**Constraints**: Off by default. TLS 1.3 only. Header limit 8,192. Body limit 1,048,576. Idle limit 60 seconds. No session resumption. No early data delivered. One certificate. IPv4 only.

**Scale/Scope**: Cipher suites `TLS_AES_128_GCM_SHA256` and `TLS_CHACHA20_POLY1305_SHA256`. Key exchange X25519. Certificate ECDSA P-256. ALPN `h2` and `http/1.1`.

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

Gates are taken from `.specify/memory/constitution.md` v1.0.0.

| Gate | Plan condition | Result |
|------|----------------|--------|
| I. Speed is a measured claim | [contracts/measurement.md](./contracts/measurement.md) is a measurement without a comparison set. HTTP/1.1 claims stay on `zig build rank` with TLS off. | Pass |
| II. Protocol correctness | [contracts/tls-handshake.md](./contracts/tls-handshake.md) covers version refusal, authentication failure, ALPN selection, and the ban on a second preface. Application data uses the existing HTTP/1.1 and HTTP/2 contracts. | Pass |
| III. Hot path does no extra work | `tls = false` does not parse records and does not change classification. Warm records use the slot's buffers. | Pass |
| IV. Conformance and benchmarks gate changes | Vectors and the two retrievals land as `zig build test`. The HTTP/1.1 ranking is re-run with the flag off. | Pass |
| V. Complexity must win a benchmark | No resumption, no extra cipher suite, no certificate callback. Those stay out until a measurement names them. | Pass |
| Performance standards | Core code is Zig. Crypto primitives come from `std.crypto`. A C TLS stack is not introduced. Linux ranks the existing claim. macOS must pass acceptance. | Pass |
| Development workflow | Spec, then this plan. Tasks and implementation follow. Depends on cleartext HTTP/2 for ALPN `h2`. Does not depend on HTTP/3. | Pass |

**Post-design re-check**: Passed. The record parser runs only when `tls` is true. The handler is unchanged. The test client is not exported. QUIC TLS is a different module.

## Project Structure

### Documentation (this feature)

```text
specs/005-tcp-tls/
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
├── contracts/
│   ├── tls-handshake.md
│   └── measurement.md
└── tasks.md             # later, /speckit-tasks
```

### Source Code (repository root)

```text
src/
├── tls.zig              # TLS 1.3 server records and handshake
├── server.zig           # when Limits.tls, read records before HTTP classification
├── conn.zig             # Limits fields only
└── h2.zig               # unchanged; fed decrypted bytes when ALPN is h2
```

**Structure Decision**: `tls.zig` owns the handshake and the record layer. After ALPN, decrypted bytes go to the existing HTTP/1.1 parser or the existing HTTP/2 connection. `quic_tls.zig`, when it exists, does not become this module. Shared crypto helpers may be called from both. The test client is compiled into `zig build test` and is not exported from `src/root.zig`.

## Public API

`Limits` gains:

```zig
tls: bool = false,
tls_cert_pem: []const u8 = "",
tls_key_pem: []const u8 = "",
```

`tls = false` is the default. `tls = true` with an empty, non-PEM, non-ECDSA-P-256, or mismatched key fails in `listen` before accept. The PEM bytes are caller-owned and must outlive the server.

`Request.version` is `.http_1_x` or `.http_2` after ALPN. No new version tag. The handler signature does not change.

## Handshake and the listener

Workers use the same poll, kqueue, or io_uring loop. When `tls` is false, accept and read are unchanged.

When `tls` is true:

1. The first read feeds `tls.zig`. A client hello that is not TLS 1.3 fails the handshake and closes. The HTTP classifier does not run.
2. The server sends one certificate, a certificate verify, and finished. No client-certificate request. No early data accepted. No session ticket.
3. ALPN: `h2` if the client offered it, otherwise `http/1.1`.
4. Decrypted application data for `http/1.1` calls `processBuffer`. Decrypted application data for `h2` calls the HTTP/2 connection. A cleartext preface after `h2` is a connection error.
5. Idle uses the existing `idle_timeout_ms`. A handshake that does not finish in time closes.

Record buffering uses the connection slot. A record larger than the TLS maximum (2^14 + 256) is a handshake or record failure, not a request.

## Waves around this one

[HTTP/3](../004-http3-quic/plan.md) is the next implementation. This plan does not task it and does not edit `quic_tls.zig`.

[Client API](../006-client-api/plan.md) is not exported here.

[QUIC extensions](../007-quic-extensions/plan.md) do not share this record layer.

## Complexity

No new dependency. No second event loop. No C TLS stack.
