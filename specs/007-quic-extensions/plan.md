# Implementation Plan: QUIC Extensions

**Branch**: `007-quic-extensions` | **Date**: 2026-12-05 | **Spec**: [spec.md](./spec.md)

**Input**: Feature specification from `/specs/007-quic-extensions/spec.md`

## Summary

After HTTP/3 exists, replace "close on path change" with a path challenge, deliver early data once after a successful handshake, and add an opt-in WebTransport session of one stream and one datagram. HTTP/3 left off still binds no UDP socket. Decisions are in [research.md](./research.md).

## Technical Context

**Language/Version**: Zig 0.16.0, pinned in `build.zig.zon`.

**Primary Dependencies**: The HTTP/3 modules from wave 004 (`quic.zig`, `quic_tls.zig`, `h3.zig`). No new C library.

**Storage**: N/A. One spare connection id, one path-challenge token, and a fixed replay window live on the connection slot. Warm HTTP/3 packets do not allocate. The replay window is process memory and is wiped on exit.

**Testing**: `zig build test` with three named sets: path, early data, WebTransport. The private HTTP/3 test client grows those flows and stays unexported. See [quickstart.md](./quickstart.md).

**Target Platform**: Linux for the HTTP/1.1 non-regression claim. macOS must pass the same three sets. UDP socket creation stays on the Darwin rule from wave 004.

**Project Type**: Library. Extensions on the opt-in UDP listener.

**Performance Goals**: No new speed claim. With HTTP/3 off, the four HTTP/1.1 workloads still meet their lead and p99 rules. The default ranking path submits no UDP operation.

**Constraints**: HTTP/3 must already be implemented. WebTransport defaults off. One session. Datagram cap 1,200 bytes. Anti-amplification factor 3 on an unverified path. Early data is not delivered before the handshake succeeds and is not delivered twice. IPv4 only.

**Scale/Scope**: PATH_CHALLENGE and PATH_RESPONSE. One spare connection id. 0-RTT delivery with an in-memory replay window. Extended CONNECT for one WebTransport session.

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

Gates are taken from `.specify/memory/constitution.md` v1.0.0.

| Gate | Plan condition | Result |
|------|----------------|--------|
| I. Speed is a measured claim | No measurement in this wave claims a lead. HTTP/1.1 claims stay on `zig build rank` with HTTP/3 off. HTTP/3 numbers stay on the HTTP/3 measurement contract. | Pass |
| II. Protocol correctness | [contracts/extensions.md](./contracts/extensions.md) covers an unverified path, a replayed early flight, and a refused session. Unknown datagrams still drop. | Pass |
| III. Hot path does no extra work | `http3 = false` does not create a UDP socket. WebTransport off does not advertise the setting. The TCP path is unchanged. | Pass |
| IV. Conformance and benchmarks gate changes | Three named test sets land in `zig build test`. The HTTP/1.1 ranking is re-run with HTTP/3 off. | Pass |
| V. Complexity must win a benchmark | One spare connection id, not a pool. One session, not a multiplexer. No durable ticket store. | Pass |
| Performance standards | Core code is Zig, on the wave 004 modules. No C QUIC library. Linux ranks the existing claim. macOS must pass acceptance. | Pass |
| Development workflow | Spec, then this plan. Tasks and implementation follow, and only after wave 004 is implemented. | Pass |

**Post-design re-check**: Passed. Two HTTP/3 rules change, and both changes are in the contract. The HTTP handler signature does not change. The session callback is new and optional. No public client is exported.

## Project Structure

### Documentation (this feature)

```text
specs/007-quic-extensions/
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
├── contracts/
│   └── extensions.md
└── tasks.md             # later, /speckit-tasks
```

### Source Code (repository root)

```text
src/
├── quic.zig             # path challenge, spare connection id
├── quic_tls.zig         # 0-RTT keys and replay window
├── h3.zig               # early-data request delivery; WebTransport session
└── conn.zig             # Limits.webtransport, optional session callback
```

**Structure Decision**: No new protocol module. The private test client from wave 004 gains three flows and stays out of `src/root.zig`.

## Public API

`Limits` gains:

```zig
webtransport: bool = false,
```

`http3` remains the master switch. `webtransport = true` with `http3 = false` fails in `listen`. The session callback is optional and is invoked only for an accepted session:

```zig
pub const SessionHandler = *const fn (stream_bytes: []const u8, datagram: []const u8) void;
```

The exact callback shape can grow a context pointer during tasks. Ordinary HTTP requests still use the existing handler. This wave's callback is the session, not a second HTTP handler.

## Path check

When the verified source address changes:

1. Queue a PATH_CHALLENGE on the new path. Do not deliver request payload from that path.
2. Bytes sent to that path stay ≤ 3 × bytes received from it.
3. A matching PATH_RESPONSE marks the new path verified and retires the previous path.
4. No match before the idle limit discards the new path. The old path stays verified.
5. One spare connection id is issued after the handshake for the client to use on the new path.

## Early data

0-RTT payload is held until the handshake succeeds. A well-formed request is then delivered once. The ticket id is recorded in a fixed window. A second flight with the same id does not call the handler. A failed handshake drops the held bytes without a handler call. Tickets are not written to disk.

## WebTransport

Off: do not advertise the setting. An extended CONNECT for `webtransport` is refused. HTTP/3 retrievals still run the HTTP handler.

On: accept one session. Read one bidirectional stream and one datagram up to 1,200 bytes. Invoke the session callback once with those bytes. A second simultaneous session is refused. A larger datagram is refused. The accepted stream payload is still delivered.

## Waves around this one

This plan is blocked on [HTTP/3](../004-http3-quic/plan.md) being implemented. It is not blocked on [TCP TLS](../005-tcp-tls/plan.md) or the [client](../006-client-api/plan.md).

## Complexity

No new dependency. No second UDP socket. No durable session store.
