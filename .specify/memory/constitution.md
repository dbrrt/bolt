<!--
Sync Impact Report
- Version change: (unratified template) → 1.0.0
- Modified principles:
  - [PRINCIPLE_1_NAME] → I. Speed Is a Measured Claim
  - [PRINCIPLE_2_NAME] → II. Protocol Correctness Is Non-Negotiable
  - [PRINCIPLE_3_NAME] → III. The Hot Path Does No Extra Work
  - [PRINCIPLE_4_NAME] → IV. Conformance and Benchmarks Gate Changes
  - [PRINCIPLE_5_NAME] → V. Complexity Must Win a Benchmark
- Added sections:
  - Performance Standards
  - Development Workflow
- Removed sections: none (template placeholders replaced)
- Follow-up TODOs: none
-->

# Bolt Constitution

## Core Principles

### I. Speed Is a Measured Claim

Bolt exists to be the fastest Zig HTTP library on the workloads it claims.
A speed claim MUST name the workload, the hardware, the competitor, and the
benchmark command that reproduces it. Unpublished intuition, a single local
run, or a microbenchmark that does not represent the claimed workload MUST NOT
be described as "fastest." Regressions on a published workload block the change
that caused them.

### II. Protocol Correctness Is Non-Negotiable

Implemented HTTP behavior MUST conform to the cited RFC (9110, 9112, and later
revisions the project adopts). Bolt MUST reject request smuggling, ambiguous
framing, and invalid header or transfer-encoding combinations rather than
guess. Throughput MUST NOT be purchased by skipping validation, mis-counting
bytes, or accepting requests a conforming peer would reject. Unsupported
protocol surface MUST fail explicitly; it MUST NOT be silently mishandled.

### III. The Hot Path Does No Extra Work

On the steady-state path for a claimed workload, Bolt MUST NOT allocate, lock,
copy a byte, or perform a syscall that the workload does not require. Memory
comes from caller-owned buffers or a reused arena. Parsing, routing, and
response writing MUST be allocation-free once the connection is warm. An
abstraction (interface, wrapper, generic indirection) MAY sit on that path only
when a benchmark shows it does not lose to the direct form.

### IV. Conformance and Benchmarks Gate Changes

Every protocol behavior MUST land with a conformance test that fails before the
implementation and passes after it. Every optimization of a claimed workload
MUST land with a benchmark that records the before and after result. A change
that touches parsing, I/O, buffering, or the connection loop MUST run the
conformance suite and the affected benchmarks before it is accepted. Tests
MUST be deterministic and runnable with `zig build test`.

### V. Complexity Must Win a Benchmark

SIMD parsers, platform I/O (io_uring, kqueue), custom allocators, and unsafe
or assembly blocks MUST each cite the benchmark they exist to win and the
simpler alternative they beat. If the simpler form is within measurement noise,
the simpler form stays. Public API surface stays small: one obvious way to
serve a request, one obvious way to read a request, no feature added for a
workload the project does not benchmark.

## Performance Standards

Bolt is a Zig library. The supported compiler is the version pinned in
`build.zig.zon`. Core protocol and I/O code MUST be Zig. A C dependency is
allowed only behind an isolated boundary, and only when a benchmark shows pure
Zig cannot match it on a claimed workload.

The first claimed workloads are HTTP/1.1 keep-alive and pipelined plaintext and
JSON, measured as requests per second and as latency percentiles (p50, p99).
Linux is the ranking platform. macOS MUST be correct and MUST have a native
I/O path; it is not the ranking platform. A change that wins on macOS by
losing on Linux is rejected.

New workloads (HTTPS, HTTP/2, HTTP/3, a client API) are out of the claim until
they have their own benchmark and conformance suite. They MUST NOT slow the
existing claimed workloads.

## Development Workflow

Work follows Spec Kit: constitution, specification, plan, tasks, then
implementation. Behavior and performance goals are written down before code.

A change is acceptable only when all of the following hold:

- It complies with Principles I–V.
- `zig build test` passes.
- Hot-path changes include benchmark output for every claimed workload they
  touch, compared against the previous result.
- Public API changes are called out and versioned. Breaking changes require a
  MAJOR bump and a migration note.

Reviewers reject changes that add an unbenchmarked fast path, weaken request
validation, or grow the API for an unclaimed workload.

## Governance

This constitution supersedes style preferences, contributor convenience, and
informal performance folklore. Specs, plans, and tasks MUST be checked against
it before implementation. If a proposal conflicts with a principle, the
principle wins unless this document is amended first.

Amendments are pull requests that change this file, state the version bump,
and list which principles changed. Versioning is semantic:

- MAJOR: a principle is removed or redefined so existing decisions no longer
  comply.
- MINOR: a new principle or a materially expanded rule.
- PATCH: wording that does not change what is required.

Ratification and amendment dates use ISO `YYYY-MM-DD`. Compliance is reviewed
on every change to parsing, I/O, the public API, or a claimed benchmark.
Guidance that restates these rules lives in `.specify/memory/constitution.md`
and is not copied into feature specs.

**Version**: 1.0.0 | **Ratified**: 2026-12-02 | **Last Amended**: 2026-12-02
