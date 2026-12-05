# Implementation Plan: gRPC Unary Calls

**Branch**: `008-grpc` | **Date**: 2026-12-05 | **Spec**: [spec.md](./spec.md)

**Input**: Feature specification from `/specs/008-grpc/spec.md`

## Summary

Serve one uncompressed unary gRPC call on the cleartext HTTP/2 listener, and the same call on HTTP/3 once that server can send trailers. The existing handler stays the only callback. gRPC defaults off and does not bind a socket. Decisions are in [research.md](./research.md).

## Technical Context

**Language/Version**: Zig 0.16.0, pinned in `build.zig.zon`.

**Primary Dependencies**: Wave 003 HTTP/2 (`h2.zig`, HPACK) for the first half. Wave 004 HTTP/3 (`h3.zig`, `quic.zig`, QPACK) for the QUIC half. No protobuf compiler. No C gRPC library.

**Storage**: N/A. The five-byte prefix is parsed in the existing body buffer. Trailers are a fixed pair of header entries written into the existing header scratch. Nothing is kept after the handler returns.

**Testing**: `zig build test` for the HTTP/2 unary call and the refusal rows in [contracts/grpc.md](./contracts/grpc.md). The HTTP/3 call joins that suite after wave 004 writes a trailer. The private test client is not exported. See [quickstart.md](./quickstart.md).

**Target Platform**: Linux for the HTTP/1.1 non-regression claim. macOS must pass the same gRPC checks. HTTP/3 sockets stay on the Darwin rule from wave 004.

**Project Type**: Library. An opt-in codec on the listeners that already exist.

**Performance Goals**: No gRPC speed claim. No new `zig build rank` row. With `grpc = false`, the four HTTP/1.1 workloads still meet their lead and p99 rules, and the HTTP/1.1 parse loop does not call the codec.

**Constraints**: Unary only. Flag `0` only. Content types `application/grpc` and `application/grpc+proto`. Path `/Service/Method`. POST. HTTP/2 requires `te: trailers`. Message cap is `max_body_len`. `grpc-timeout` is not armed. IPv4 only. No second handler.

**Scale/Scope**: One request message and one response message per accepted call. HTTP/2 first. HTTP/3 when wave 004 can send HEADERS after DATA on the request stream.

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

Gates are taken from `.specify/memory/constitution.md` v1.0.0.

| Gate | Plan condition | Result |
|------|----------------|--------|
| I. Speed is a measured claim | This wave does not call gRPC fastest and does not add a rank row. HTTP/1.1 claims stay on `zig build rank` with gRPC off. | Pass |
| II. Protocol correctness | [contracts/grpc.md](./contracts/grpc.md) refuses a compressed flag, a second message, a bad length, and an oversized payload before the handler. Other content types never enter the codec. | Pass |
| III. Hot path does no extra work | `grpc = false` does not read `content-type` on HTTP/1.1 and does not allocate. The prefix parse runs only after HTTP/2 or HTTP/3 has already classified the request and the flag is on. | Pass |
| IV. Conformance and benchmarks gate changes | Unary and refusal tests land in `zig build test` and fail before the codec. The HTTP/1.1 suite is the non-regression check. | Pass |
| V. Complexity must win a benchmark | A five-byte prefix and two trailer names. No schema compiler, no compressor, no stream state machine. | Pass |
| Performance standards | Core code is Zig, on the HTTP/2 and HTTP/3 modules. No C gRPC stack. Linux ranks the existing claim. macOS must pass acceptance. | Pass |
| Development workflow | Spec, then this plan. Tasks and implementation follow. The HTTP/3 half waits until wave 004 is implemented. | Pass |

**Post-design re-check**: Passed. The handler signature does not change. `Response` does not gain a field. Trailers are two headers the handler can already set, moved to the trailer block. No public client. No UDP socket of its own.

## Project Structure

### Documentation (this feature)

```text
specs/008-grpc/
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
├── contracts/
│   └── grpc.md
└── tasks.md             # later, /speckit-tasks
```

### Source Code (repository root)

```text
src/
├── grpc.zig             # prefix, content type, path, trailer names
├── h2.zig               # unary call when Limits.grpc is true
├── h3.zig               # same call once HTTP/3 trailers exist
├── conn.zig             # Limits.grpc = false
└── root.zig             # reference grpc from the test block; do not export a client
```

**Structure Decision**: One codec module. HTTP/2 and HTTP/3 call it. The HTTP/1.1 loop does not. The test client that builds one HTTP/2 call, and later one HTTP/3 call, stays out of the public export list.

## Public API

`Limits` gains:

```zig
grpc: bool = false,
```

Existing `Limits` literals stay valid. `Server.init` without the field does not decode gRPC.

No new handler type. A gRPC call uses the handler HTTP/2 and HTTP/3 already use. The handler body is the raw message. To set a non-zero status the handler sets the header `grpc-status`. That name is not sent as a normal response header.

## Codec

`grpc.zig` is pure functions over caller buffers:

1. Recognize the two content types.
2. Split `/Service/Method`.
3. Read one prefix. Flag must be 0. Length must match the rest and fit `max_body_len`.
4. Write one prefix in front of the handler body.
5. Name the trailer fields. Do not allocate.

A second prefix, a bad length, or a non-zero flag returns an error. The caller writes status 13 or 8 and does not call the handler.

## HTTP/2

After a stream's headers are complete and `grpc` is true, apply the contract. `te` must list `trailers`. On success, decode the body, call the handler once, write HEADERS, one DATA of prefix plus body, then HEADERS with END_STREAM carrying `grpc-status` and, when set, `grpc-message`. On a framing error, skip the handler and send the trailer status from the contract. Paths and content types that are not gRPC stay on today's HTTP/2 path.

## HTTP/3 and QUIC

Same codec and the same handler view, with `version = http_3`. No `te` check. The response is HEADERS, DATA, HEADERS on the request stream. This half is not implemented until wave 004 sends that second HEADERS frame and still passes its own suite. QUIC connection ids, loss recovery, and the UDP socket stay in wave 004. This wave does not parse QUIC packets.

`grpc = true` and `http3 = false` does not bind UDP. `http3 = true` and `grpc = false` leaves HTTP/3 retrievals on the HTTP/3 handler and does not run the codec.

## Waves around this one

HTTP/2 unary is not blocked on [HTTP/3](../004-http3-quic/plan.md). HTTP/3 unary is blocked on that wave being able to write trailers. This plan is not blocked on [TCP TLS](../005-tcp-tls/plan.md), the [client](../006-client-api/plan.md), or [QUIC extensions](../007-quic-extensions/plan.md). Do not start the HTTP/3 half while 004's tasks are open. Do not start 005–007 in order to finish gRPC.

## Complexity

No new dependency. No schema. No extra socket. No gRPC state on `ConnMeta`.
