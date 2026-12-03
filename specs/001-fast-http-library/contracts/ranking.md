# Contract: Ranking

The only procedure that may support a speed claim. Implements FR-021, FR-022, FR-023, and SC-001 through SC-005 and SC-008.

## Command

From a clean checkout, on the ranking platform:

```text
zig build rank
```

That command builds Bolt and each comparison member with Zig 0.16.0, binds `127.0.0.1` on an ephemeral port per member, runs the four workloads, repeats the set five times, and writes the report to standard output. No other document is required to identify the workload, the machine, the set, or the command (SC-008).

On macOS the same command may run, and the report's first line must be `platform: secondary`. That report is not evidence for SC-001 through SC-005.

## Machine line

The report includes, in the header:

- output of `uname -sm`
- CPU model
- core count
- the Bolt I/O backend that actually ran (`poll`, `io_uring`, or `kqueue`)
- the literal command `zig build rank`

## Comparison set

| Member | What "fair" means |
|--------|-------------------|
| bolt | This library, workers equal to core count, backend that won the baseline gate in [research.md](../research.md) |
| c | `bench/c/server.c`, compiled at `-O3`, one non-blocking worker per core with `SO_REUSEPORT`, same payloads |
| cpp | `bench/cpp/server.cpp`, compiled at `-O3 -std=c++20`, one non-blocking worker per core with `SO_REUSEPORT`, same payloads |
| rust | `bench/rust`, compiled with `cargo build --release`, `axum` on multi-threaded `tokio`, same payloads |
| fastify | `bench/fastify/server.mjs` on Node, same payloads |
| http.zig | Pinned revision that builds with Zig 0.16.0, its ordinary multi-threaded server, same payloads |
| zap | Pinned revision that builds with Zig 0.16.0, its ordinary threaded server, same payloads |
| std.http.Server | The `std.http.Server` from Zig 0.16.0, one worker per core, many connections in parallel. A single-connection loop is not this member |

A member whose pinned revision does not build is listed as `unavailable` with the compile error summarized in one line. An unavailable member is not in the set. A report that skips a member that did build is not a claim (FR-023).

dusty and zzz are not in the set unless a later amendment to this contract adds a 0.16.0-compatible revision before the run.

## Workloads

Shared load: 256 client connections, 5 seconds warmup excluded from the totals, 30 seconds measured, no think time.

| Name | Client behavior | Server payload |
|------|-----------------|----------------|
| `plaintext-keepalive` | Pipeline depth 1. `GET /plaintext` | Body is exactly `Hello, World!`. One prebuilt response is allowed |
| `document-keepalive` | Pipeline depth 1. `GET /document` | Body is a short document formatted on every request. A prebuilt response is not allowed |
| `plaintext-pipeline` | Pipeline depth 8 | Same body rule as `plaintext-keepalive` |
| `document-pipeline` | Pipeline depth 8 | Same body rule as `document-keepalive` |

Header limit, body limit, and idle limit stay at the published defaults. The harness must not raise them.

Every measured response must be a `200` with the payload for that workload. A run with any other status, a short body, or a failed connection is a failed run and is not a median input.

## Metrics

For each member and workload, each run records:

- requests per second: completed good responses divided by 30
- p50 latency in milliseconds
- p99 latency in milliseconds

The claim row is the median of the five runs, taken separately for each metric.

Spread for a workload is this library's maximum requests per second across the five runs minus its minimum. A lead exists only when this library's median requests per second exceeds the next best member's median by more than that spread. Otherwise the workload is a tie and SC-001 through SC-004 fail for that workload.

SC-005 passes for a workload when this library's median p99 is less than or equal to the lowest other member's median p99.

## Report shape

One header, then one section per workload. Each section lists every member that built, the five runs, and the median row. The last lines are `lead:` or `tie:` per workload, plus `p99:` pass or fail. A reader can score the claim from this text alone.

## Baseline gate, not a claim

Before `io_uring` or `kqueue` may appear as Bolt's backend in a claim report, the harness records a plaintext-keepalive comparison against `poll` on that machine. The platform backend must win by more than its own spread. That comparison is printed above the claim sections and is not itself a comparison-member result.
