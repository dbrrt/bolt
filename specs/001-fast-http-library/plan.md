# Implementation Plan: Fast HTTP Library

**Branch**: `001-fast-http-library` | **Date**: 2026-12-02 | **Spec**: [spec.md](./spec.md)

**Input**: Feature specification from `/specs/001-fast-http-library/spec.md`

**Note**: This template is filled in by the `/speckit-plan` command; its definition describes the execution workflow.

## Summary

Bolt is an in-process HTTP/1.1 server library. A service author supplies one synchronous handler. The library accepts connections, parses requests in place, rejects ambiguous framing, and writes the handler's response. On a warm connection the steady path is one receive into a reused buffer and one send of the response bytes, with no per-request allocation.

Linux, the ranking platform, drives that path with `io_uring`. macOS, the secondary platform, drives it with `kqueue`. A `poll` backend is the measured baseline and the test double. The published claim is a median-of-five lead over http.zig, zap, a fair `std.http.Server`, and the in-tree C, C++, Rust, and Fastify equivalents on four workloads: reused-connection plaintext, reused-connection short document, pipelined plaintext, and pipelined short document. Decisions and rejected alternatives are in [research.md](./research.md).

## Technical Context

**Language/Version**: Zig 0.16.0, pinned as `minimum_zig_version` in `build.zig.zon`. This is the compiler whose standard library was inspected for this plan (`std.os.linux.IoUring`, `std.posix`, `std.http.Server`).

**Primary Dependencies**: Zig standard library only. No C parser, no bundled event-loop library. Comparison members are built by the ranking harness from pinned revisions; they are not linked into Bolt.

**Storage**: N/A. A connection retains only the message being read or written.

**Testing**: `zig build test` for parser tables and loopback acceptance scenarios. `zig build rank` for the published four-workload report. Both are defined in [quickstart.md](./quickstart.md).

**Target Platform**: Linux x86_64 or aarch64 for the speed claim. macOS for the same acceptance scenarios, not for the claim. Other operating systems use the `poll` backend and are not ranked.

**Project Type**: Library, plus an in-tree ranking harness.

**Performance Goals**: On the published Linux ranking, the median of five runs beats every comparison member on requests per second by more than this library's own run-to-run spread, for each of the four workloads (SC-001 through SC-004). Median 99th percentile latency on each workload is less than or equal to the best other member (SC-005). Engineering target that makes those leads possible: after the connection is warm, a plaintext request that already sits in the receive buffer costs no further receive, and the response is one send of a prebuilt byte string.

**Constraints**: Header block limit 8,192 bytes. Request body limit 1,048,576 bytes. Incomplete-request idle limit 60 seconds. Hot path does not allocate, lock, or copy a byte the workload does not require. Ambiguous framing is rejected and the connection is closed. Unsupported protocol surface fails explicitly. Encrypted HTTP, HTTP/2, HTTP/3, and a client API are out of scope.

**Scale/Scope**: One handler. Three methods answered (GET, HEAD, POST). Other methods refused. One event loop per core. Connection objects come from a per-worker freelist. The 1 MiB body buffer is one per worker, used only when a body does not fit in the receive buffer. Ranking client load is 256 reused connections, 30 measured seconds after 5 seconds of warmup, pipeline depth 1 or 8 as the workload specifies.

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

Gates are taken from `.specify/memory/constitution.md` v1.0.0.

| Gate | Plan condition | Result |
|------|----------------|--------|
| I. Speed is a measured claim | No numeric "fastest" claim appears in this plan. [contracts/ranking.md](./contracts/ranking.md) names the workloads, the machine fields, the comparison set, and `zig build rank`. A report that omits a member is not a claim. | Pass |
| II. Protocol correctness | [contracts/framing.md](./contracts/framing.md) maps every rejection rule to a requirement. Parser tests cover those rules before any ranking run. Throughput work cannot weaken them. | Pass |
| III. Hot path does no extra work | The handler runs on the worker thread. Request bytes are slices into the receive buffer. Plaintext responses are a prebuilt slice. `std.Io`'s vtable is not on this path. | Pass |
| IV. Conformance and benchmarks gate changes | `zig build test` is mandatory. Any change to parsing, I/O, buffering, or the connection loop also runs the affected ranking workloads and records before and after. | Pass |
| V. Complexity must win a benchmark | The first parser is scalar. SIMD, `SQPOLL`, and provided buffers are not in this design. `io_uring` and `kqueue` are the platform paths; each must beat the `poll` baseline on its platform or it is removed. The public surface is one `listen` and one handler. | Pass |
| Performance standards | Core code is Zig 0.16.0. No C dependency. Linux ranks. macOS must pass acceptance tests. Later protocols are out of scope and must not be required to pass. | Pass |
| Development workflow | This plan follows the spec. Tasks and implementation are separate commands. | Pass |

**Post-design re-check**: Passed. Phase 1 artifacts introduce no vtable on the serve path, no C dependency, no second public handler shape, and no speed number. The three I/O backends are internal. The public contract stays one server and one handler.

## Project Structure

### Documentation (this feature)

```text
specs/001-fast-http-library/
├── plan.md              # This file
├── research.md          # Phase 0 decisions
├── data-model.md        # Phase 1 entities and connection states
├── quickstart.md        # Phase 1 validation guide
├── contracts/
│   ├── public-api.md    # Library surface
│   ├── framing.md       # Accept and reject rules
│   └── ranking.md       # Workloads, comparison set, report
└── tasks.md             # Created later by /speckit-tasks
```

### Source Code (repository root)

```text
build.zig                 # test, run, and rank steps
build.zig.zon             # minimum_zig_version = 0.16.0
src/
├── root.zig              # public exports
├── server.zig            # listen, workers, freelist
├── conn.zig              # per-connection state machine
├── parse.zig             # head scan, header scan, chunked bodies
├── response.zig          # status line, headers, body bytes
├── io_poll.zig           # baseline backend and test double
├── io_linux.zig          # io_uring backend
├── io_macos.zig          # kqueue backend
├── conformance.zig       # acceptance tests, built only for zig build test
└── rank.zig              # harness entry, built only for zig build rank
```

**Structure Decision**: One Zig library at the repository root. Tests live in `src/conformance.zig` and in `test` blocks next to the parser, which is the ordinary Zig layout. Platform I/O is three files behind one internal driver interface selected at compile time. The ranking harness is a build step, not a dependency of the library.

## Complexity Tracking

No constitution violation needs an exception. `io_uring` and `kqueue` stay only while they beat `io_poll.zig` on the workloads that platform is allowed to measure. That comparison is a gate in [research.md](./research.md), not a standing waiver.
