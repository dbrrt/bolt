# Constitution

A speed claim names the workload, the hardware, the other implementation, and the command that reproduces it. A single local run is not a ranking. A regression on a published workload blocks the change that caused it.

HTTP follows the RFC it cites (9110, 9112, and later revisions this project adopts). Ambiguous framing, request smuggling, and invalid header or transfer-encoding combinations are rejected. Throughput does not come from skipping validation. Unsupported protocol surface fails explicitly.

On a warm connection the hot path does not allocate, lock, or copy a byte the workload does not need. Memory comes from caller-owned buffers or a reused arena. An abstraction stays on that path only when a benchmark shows it does not lose to the direct form.

A protocol change lands with a conformance test. An optimization of a claimed workload lands with the before and after numbers. Changes to parsing, I/O, buffering, or the connection loop run `zig build test` and the benchmarks they touch.

SIMD, `io_uring`, `kqueue`, a custom allocator, or a C dependency stays only when a benchmark shows it beats the simpler form. If the simpler form is within measurement noise, it stays. The public API stays small.

The core is Zig, on the compiler pinned in `build.zig.zon`. A C dependency is allowed only behind an isolated boundary, and only when pure Zig cannot match it on a claimed workload.

The first claimed workloads are HTTP/1.1 keep-alive and pipelined plaintext and JSON, as requests per second and as p50 and p99. Linux is the ranking platform. macOS is correct and has a native I/O path. It is not the ranking platform. A change that wins on macOS by losing on Linux is rejected.

HTTPS, HTTP/2, HTTP/3, and a client API stay outside a speed claim until they have their own benchmark and conformance suite. They must not slow the claimed workloads.

A public API break needs a major version bump and a migration note.
