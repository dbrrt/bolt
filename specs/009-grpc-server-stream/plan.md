# Implementation Plan: Server-Streaming gRPC

**Branch**: `009-grpc-server-stream` | **Date**: 2026-12-06 | **Spec**: [spec.md](./spec.md)

**Input**: Feature specification from `/specs/009-grpc-server-stream/spec.md`

## Summary

When gRPC is already on, a handler may supply an ordered list of response messages. The server writes one uncompressed message per entry, then the unary trailer. A handler that does not supply a list stays on the unary path. A second request message stays a refusal. Decisions are in [research.md](./research.md).

## Technical Context

**Language/Version**: Zig 0.16.0, pinned in `build.zig.zon`.

**Primary Dependencies**: Wave 008 codec (`src/grpc.zig`) and the HTTP/2 and HTTP/3 writers that already emit one message and a trailer. No protobuf compiler. No C gRPC library.

**Storage**: N/A. Up to 32 offset/length pairs point into the connection body buffer. Payloads are copied there before the handler returns. Nothing is kept after the response finishes.

**Testing**: `zig build test` for the rows in [contracts/stream.md](./contracts/stream.md). The private HTTP/2 and HTTP/3 test clients drive the calls. They are not exported. See [quickstart.md](./quickstart.md).

**Target Platform**: Linux for the HTTP/1.1 non-regression claim. macOS must pass the same streaming checks. HTTP/3 sockets stay on the Darwin rule from wave 004.

**Project Type**: Library. An addition to the opt-in gRPC path. No new listener.

**Performance Goals**: No streaming speed claim. No new `zig build rank` row. With `grpc = false`, the four HTTP/1.1 workloads still meet their lead and p99 rules, and the HTTP/1.1 parse loop does not call the codec.

**Constraints**: One request message. At most 32 response messages. Sum of payloads ≤ `max_body_len`. Flag 0 only. The handler returns once. IPv4 only. No second handler. No public client.

**Scale/Scope**: The unary call plus a response list on HTTP/2 and, when HTTP/3 is on, on HTTP/3. Client streaming and bidirectional streaming are refused.

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

Gates are taken from `.specify/memory/constitution.md` v1.0.0.

| Gate | Plan condition | Result |
|------|----------------|--------|
| I. Speed is a measured claim | This wave does not call streaming fastest and does not add a rank row. HTTP/1.1 claims stay on `zig build rank` with gRPC off. | Pass |
| II. Protocol correctness | [contracts/stream.md](./contracts/stream.md) keeps the unary request refusals and refuses an oversized or over-long list with trailer 8 and no partial body. | Pass |
| III. Hot path does no extra work | `grpc = false` does not read the list and does not allocate. The list is consulted only after an accepted gRPC call. | Pass |
| IV. Conformance and benchmarks gate changes | Streaming rows land in `zig build test`. The HTTP/1.1 suite is the non-regression check. | Pass |
| V. Complexity must win a benchmark | A fixed array of 32 slices in the existing body buffer. No stream scheduler, no compressor, no second callback. | Pass |
| Performance standards | Core code stays in the Zig HTTP/2 and HTTP/3 modules. No C gRPC stack. Linux ranks the existing claim. macOS must pass acceptance. | Pass |
| Development workflow | Spec, then this plan. Tasks wait until waves 005, 006, and 007 are implemented. | Pass |

**Post-design re-check**: Passed. `Limits` does not gain a field. `Response` gains one function that copies into the existing body buffer. The handler signature does not change. No UDP socket of its own. No public client.

## Project Structure

### Documentation (this feature)

```text
specs/009-grpc-server-stream/
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
├── contracts/
│   └── stream.md
└── tasks.md             # later, after waves 005–007
```

### Source Code (repository root)

```text
src/
├── grpc.zig             # prefix helper reused per message; no new framing
├── response.zig         # setGrpcMessages copies into the body buffer
├── h2.zig               # write one message per entry, then the unary trailer
└── h3.zig               # the same list on an accepted HTTP/3 gRPC call
```

**Structure Decision**: The unary codec stays the prefix and the trailer names. HTTP/2 and HTTP/3 call it once per list entry. The HTTP/1.1 loop does not. The test client that already builds one gRPC call learns to read several messages. It stays out of the public export list.

## Public API

No new `Limits` field. `grpc = false` is unchanged.

`Response` gains:

```zig
pub fn setGrpcMessages(self: *Response, messages: []const []const u8) void
```

The slices are copied into the connection body buffer before the function returns. After the handler returns they are not read. A call with more than 32 slices, or a total payload over `max_body_len`, records overflow and does not keep a partial list.

If the handler never calls it, `Response.body` is the one unary message, including an empty body as one empty message. If the handler calls it, the list is the response, including a call with a zero-length slice.

Existing `Response` literals stay valid.

## Write path

On an accepted call whose list is within both caps:

1. Response headers, as unary: transport 200, `content-type: application/grpc`, handler headers except `grpc-status` and `grpc-message`.
2. For each entry, one uncompressed prefix and that payload. HTTP/2 writes them under the existing stream window. HTTP/3 writes them on the request stream.
3. Trailer HEADERS. `grpc-status` is the handler value or `0`. `grpc-message` only when set.

On overflow: no message bytes, trailer `8`. The handler's status is not sent.

On a request-framing refusal: unchanged from unary. The handler does not run.

An ordinary HTTP/2 or HTTP/3 response does not look at the list. Ordinary HTTP/3 stays one HEADERS plus DATA.

## Waves around this one

[Unary gRPC](../008-grpc/plan.md) is implemented. This plan does not reopen it.

[TCP TLS](../005-tcp-tls/plan.md), the [client](../006-client-api/plan.md), and [QUIC extensions](../007-quic-extensions/plan.md) are specified and not implemented. They do not block this design. Do not start this code, and do not write `tasks.md`, until those three waves are implemented. Do not start those waves in order to finish this plan.

## Complexity

No new dependency. No schema. No extra socket. No gRPC state on `ConnMeta`. The list is 32 pairs of integers.
