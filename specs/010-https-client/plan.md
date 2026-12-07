# Implementation Plan: HTTPS Client

**Branch**: `010-https-client` | **Date**: 2026-12-06 | **Spec**: [spec.md](./spec.md)

**Input**: Feature specification from `/specs/010-https-client/spec.md`

## Summary

The public client gains one TLS 1.3 request. The caller names the server certificate and chooses HTTP/1.1 or HTTP/2. The handshake offers only that protocol. A call that does not name a certificate still fails before connect. Decisions are in [research.md](./research.md).

## Technical Context

**Language/Version**: Zig 0.16.0, pinned in `build.zig.zon`.

**Primary Dependencies**: Wave 006's `client.zig` for the request and the cleartext paths. Wave 005's `tls.zig` for the handshake and records, extended with a client role. No C TLS library. No `std.http.Client`. `quic_tls.zig` is not used.

**Storage**: N/A. The peer certificate is compared and dropped. No session ticket is stored. Response bytes go to the caller-owned buffer from wave 006.

**Testing**: `zig build test` against the wave 005 server for the rows in [contracts/https-client.md](./contracts/https-client.md). See [quickstart.md](./quickstart.md).

**Target Platform**: Linux for the HTTP/1.1 non-regression claim. macOS must pass the same client checks. IPv4 only.

**Project Type**: Library. One more protocol on the public client. No new server listener.

**Performance Goals**: No client speed claim. No new `zig build rank` row. The HTTP/1.1 server path does not call this code.

**Constraints**: TLS 1.3 only. X25519. AES-128-GCM and ChaCha20-Poly1305. Exact certificate match. One ALPN value. No tickets, no early data, no client certificate. One request at a time. No redirects. No HTTP/3.

**Scale/Scope**: One connection, one request, and a sequential second request when the response allows reuse.

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

Gates are taken from `.specify/memory/constitution.md` v1.0.0.

| Gate | Plan condition | Result |
|------|----------------|--------|
| I. Speed is a measured claim | This wave does not call the client fastest and does not add a rank row. | Pass |
| II. Protocol correctness | [contracts/https-client.md](./contracts/https-client.md) fails a missing certificate, a mismatched certificate, TLS 1.2, and a surprising ALPN before any HTTP request. | Pass |
| III. Hot path does no extra work | The server HTTP/1.1 loop does not call the client. Cleartext `request` does not parse a certificate. | Pass |
| IV. Conformance and benchmarks gate changes | HTTPS rows land in `zig build test`. The HTTP/1.1 server suite is the non-regression check. | Pass |
| V. Complexity must win a benchmark | A client role beside the server handshake that wave 005 already requires. No trust store, no ticket cache, no pool. | Pass |
| Performance standards | Core code is Zig, in `tls.zig` and `client.zig`. No C TLS stack. Linux ranks the existing server claim. macOS must pass acceptance. | Pass |
| Development workflow | Spec, then this plan. Tasks wait until waves 005 and 006 are implemented. | Pass |

**Post-design re-check**: Passed. `Protocol.https` without a certificate still returns `ProtocolUnavailable` before connect. The server API does not change. `quic_tls.zig` is not edited. No new listener.

## Project Structure

### Documentation (this feature)

```text
specs/010-https-client/
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
├── contracts/
│   └── https-client.md
└── tasks.md             # later, after waves 005 and 006
```

### Source Code (repository root)

```text
src/
├── client.zig           # https branch on the wave 006 request
├── tls.zig              # client handshake and records, same suites as the server
└── root.zig             # the public client remains the export wave 006 already names
```

**Structure Decision**: `tls.zig` owns both roles so the record layer and the suite list exist once. `client.zig` writes HTTP only after ALPN matches what the caller asked for. The wave 005 test client stays unexported. `h2load` stays private.

## Public API

Wave 006's `Protocol` enum is unchanged: `http1`, `h2c`, `https`, `http3`.

The request gains an optional TLS view. Names can move a word during tasks. The contract is the behavior:

```zig
pub const Tls = struct {
    cert_pem: []const u8,
    http2: bool = false,
};
```

`protocol = .https` and `tls = null` returns `error.ProtocolUnavailable` before `socket`. `protocol = .https` and a certificate runs the handshake. `http2 = false` offers ALPN `http/1.1` only. `http2 = true` offers ALPN `h2` only. `protocol = .http3` still returns `error.ProtocolUnavailable`.

Cleartext calls ignore `Tls`. A mismatched peer certificate, TLS 1.2, or an ALPN other than the one offered returns an error and no `Response`.

`connect`, `requestOn`, and `close` from wave 006 cover reuse. The second request on an open TLS connection does not handshake again.

## Handshake

1. TCP connect to the caller's IPv4 address. The deadline covers this and every later read.
2. Client hello: TLS 1.3, X25519, both suites, one ALPN value, no early data, no ticket.
3. Read the server certificate. It must equal the certificate in `cert_pem`. Then finish, and check the server Finished.
4. Decrypted bytes for `http/1.1` use the wave 006 HTTP/1.1 writer and reader. Decrypted bytes for `h2` use the wave 006 HTTP/2 writer. The HTTP/2 connection preface is the first application data inside the tunnel. ALPN `http/1.1` sends the HTTP/1.1 request as the first application data.

Record buffering uses the connection. A record larger than the TLS maximum is a failure, not a response.

## Waves around this one

[TCP TLS](../005-tcp-tls/plan.md) is the server. [Client API](../006-client-api/plan.md) is the cleartext call this plan fills in. Do not start this code, and do not write `tasks.md`, until both are implemented. Do not start them in order to finish this plan.

[HTTP/3 client](../011-http3-client/plan.md) fills `http3`. This plan leaves that error in place.

[QUIC extensions](../007-quic-extensions/plan.md) are server behavior. This plan does not send early data and does not migrate.

## Complexity

No new dependency. No trust store. No ticket cache. No pool. The client role is the other side of the handshake wave 005 already has to build.
