# Implementation Plan: HTTP/3 Client

**Branch**: `011-http3-client` | **Date**: 2026-12-06 | **Spec**: [spec.md](./spec.md)

**Input**: Feature specification from `/specs/011-http3-client/spec.md`

## Summary

The public client gains one HTTP/3 request. The caller names the server certificate. The handshake finishes, then one request is sent, then the response is copied into the caller's buffer. The private test client stays private. Decisions are in [research.md](./research.md).

## Technical Context

**Language/Version**: Zig 0.16.0, pinned in `build.zig.zon`.

**Primary Dependencies**: Wave 006's `client.zig` for the public function. Wave 004's `quic.zig`, `quic_tls.zig`, and `h3.zig` for the handshake and the request. No C QUIC library. `tls.zig` is not used.

**Storage**: N/A. The peer certificate is compared and dropped. No 0-RTT ticket. Response bytes go to the caller-owned buffer from wave 006.

**Testing**: `zig build test` against the wave 004 server for the rows in [contracts/http3-client.md](./contracts/http3-client.md). `h3_test_client.zig` is not the subject of those tests. See [quickstart.md](./quickstart.md).

**Target Platform**: Linux for the HTTP/1.1 non-regression claim. macOS must pass the same client checks, on the Darwin UDP rule from wave 004. IPv4 only.

**Project Type**: Library. One more protocol on the public client. No new server socket.

**Performance Goals**: No client speed claim. No new `zig build rank` row. `zig build rank -- --protocol h3` stays the private measurement and is not a speed claim.

**Constraints**: QUIC v1. ALPN `h3`. X25519. AES-128-GCM and ChaCha20-Poly1305. Exact certificate match. No 0-RTT send. No path migration. One request at a time. No redirects. No DNS.

**Scale/Scope**: One connection, one request stream, and a sequential second request when the connection stays up.

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

Gates are taken from `.specify/memory/constitution.md` v1.0.0.

| Gate | Plan condition | Result |
|------|----------------|--------|
| I. Speed is a measured claim | This wave does not call the client fastest and does not add a rank row. The existing HTTP/3 measurement stays a measurement. | Pass |
| II. Protocol correctness | [contracts/http3-client.md](./contracts/http3-client.md) requires a finished handshake before the request, an exact certificate, and ALPN `h3`. A miss returns no status. | Pass |
| III. Hot path does no extra work | The server HTTP/1.1 loop does not call the client. Cleartext `request` does not open a UDP socket. | Pass |
| IV. Conformance and benchmarks gate changes | HTTP/3 client rows land in `zig build test`. The HTTP/1.1 server suite is the non-regression check. | Pass |
| V. Complexity must win a benchmark | One public function over the handshake and request writer that already exist. No second QUIC stack, no migration state. | Pass |
| Performance standards | Core code is Zig, in `client.zig` calling `quic.zig` and `h3.zig`. No C QUIC stack. Linux ranks the existing server claim. macOS must pass acceptance. | Pass |
| Development workflow | Spec, then this plan. Tasks wait until waves 005, 006, and 007 are implemented. The code dependency is wave 006. | Pass |

**Post-design re-check**: Passed. `h3_test_client.zig` stays unexported. `Protocol.http3` without a certificate still returns `ProtocolUnavailable`. The server does not gain a path. 0-RTT keys are not installed for sending.

## Project Structure

### Documentation (this feature)

```text
specs/011-http3-client/
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
├── contracts/
│   └── http3-client.md
└── tasks.md             # later, after waves 005–007
```

### Source Code (repository root)

```text
src/
├── client.zig           # http3 branch on the wave 006 request
├── quic.zig             # client handshake already used by the test client
├── quic_tls.zig         # client role, certificate check against caller PEM
├── h3.zig               # one request and one response on one bidi stream
└── h3_test_client.zig   # unchanged, still not exported
```

**Structure Decision**: `client.zig` owns the public call, the deadline, and the caller's buffer. It asks `quic` for one connection and `h3` for one request. It does not import the ranking harness. `root.zig` exports the client wave's API and does not export `h3_test_client`.

## Public API

Wave 006's `Protocol.http3` stops returning `ProtocolUnavailable` when the caller passes the TLS view from the [HTTPS plan](../010-https-client/plan.md):

```zig
pub const Tls = struct {
    cert_pem: []const u8,
    http2: bool = false,
};
```

For `http3`, `cert_pem` is required and `http2` is ignored. `protocol = .http3` and `tls = null` still returns `error.ProtocolUnavailable` before a socket. A mismatched certificate returns an error and no `Response`.

`connect`, `requestOn`, and `close` cover a sequential second request. An overlapping `requestOn` returns `error.Busy`.

The response version the caller can observe is HTTP/3. Status, headers, and body use the wave 006 `Response`.

## Behavior

1. Open one IPv4 UDP socket to the caller's address. The deadline covers the handshake and the response.
2. Run the QUIC v1 client handshake. ALPN `h3`. Suites `TLS_AES_128_GCM_SHA256` and `TLS_CHACHA20_POLY1305_SHA256`. X25519. Do not install 0-RTT send keys. Do not send the HTTP request in early data.
3. Compare the peer certificate to `cert_pem`. On mismatch, close and return an error.
4. Open one bidirectional stream. Write `:method`, `:path`, `:scheme` (`https`), and `:authority` from the caller's host. Write the body if present.
5. Read one response into the caller buffer. A body that does not fit is `error.TooLarge`. Headers over the existing 8,192 decoded bytes fail the call.
6. Leave the connection up when the response finished cleanly, so a second request can run. Do not change the source address. Do not answer a path challenge by migrating. A peer that requires migration fails the call.

Redirect status is returned. No second request is written. `Set-Cookie` is not stored.

## Waves around this one

[HTTP/3](../004-http3-quic/plan.md) is implemented. This plan does not reopen it and does not change `zig build rank -- --protocol h3`.

[Client API](../006-client-api/plan.md) is the function this plan fills in. Do not start this code, and do not write `tasks.md`, until waves 005, 006, and 007 are implemented. The code that must exist first is wave 006. Wave 005 is not a technical dependency.

[HTTPS client](../010-https-client/plan.md) defines the `Tls` view. If that wave lands first, reuse the struct. If this wave's tasks are written later, the struct still has `cert_pem` and an ignored `http2` on the HTTP/3 path. Do not invent a second trust type.

[QUIC extensions](../007-quic-extensions/plan.md) own migration, early data, and WebTransport on the server. This client does not send them.

## Complexity

No new dependency. No second handshake. No DNS. No pool. The public function is a thin caller of the QUIC client that the test suite already drives.
