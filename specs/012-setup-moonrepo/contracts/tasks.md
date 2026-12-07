# Contract: Moon tasks

Parent: [spec.md](../spec.md). Decisions: [research.md](../research.md). Run from the repository root with moon 2.

`moon tasks` includes every id in this file. The workspace default project is `bolt`, so `moon run <id>` from the repository root runs it. `moon run bolt:<id>` is the same task. Extra arguments follow `--`.

## Builds

| Task | Command | Hit |
|------|---------|-----|
| `build` | `zig build --prefix zig-out/debug` | Second run with no change under `build.zig`, `build.zig.zon`, or `src/**` does not invoke `zig` and reports a reused result. Outputs stay under `zig-out/debug/` |
| `build-release` | `zig build -Doptimize=ReleaseFast --prefix zig-out/release` | Same reuse rule. Outputs stay under `zig-out/release/`. Produces `bin/bolt` and `bin/bolt-bench` |

A change to one line under `src/` misses the cache and compiles again. The two prefixes are not the same directory. Restoring one does not replace the other.

`zig` missing fails the task. The error names `zig`.

## Checks

| Task | Command | Result |
|------|---------|--------|
| `test` | `zig build test` | Same pass or fail as running that command directly. Never a cache hit |
| `rank` | `zig build rank` | The existing Linux ranking report. Not a sample. Never a cache hit |

## Servers

Each server stays in the foreground until the contributor stops it. Stopping it exits the process and frees the port. Cache is off. A second start listens again. It does not count as already done.

| Task | Default listen | Process |
|------|----------------|---------|
| `dev` | `127.0.0.1:8080` | `zig-out/release/bin/bolt` after `build-release` |
| `dev-fastify` | `127.0.0.1:8081` | `node bench/fastify/server.mjs` |
| `dev-rust` | `127.0.0.1:8082` | `cargo build --release --manifest-path bench/rust/Cargo.toml --target-dir bench/rust/target`, then `bench/rust/target/release/bolt-bench-rust` |
| `dev-c` | `127.0.0.1:8083` | `cc` of `bench/c/server.c` to `bench/c/bolt-bench-c`, then that binary |
| `dev-cpp` | `127.0.0.1:8084` | `c++` of `bench/cpp/server.cpp` to `bench/cpp/bolt-bench-cpp`, then that binary |

`moon run <task> -- <address> <port>` listens there instead of the default. A port that is already taken fails. The task does not attach to the process that holds it. A plaintext request on the listen address returns a short success when the server is up.

Compile flags for C and C++ stay the ones in `justfile`: `-O3`, `-pthread`, `-Wall -Wextra -Werror`, C11 and C++20.

## HTTP/1.1 sample — `bench`

Depends on `build-release`. Does not call `zig build` itself.

Defaults: 64 connections, 1 second warmup, 3 seconds measured. `moon run bench -- 4 0 1` uses 4, 0, and 1. An omitted word keeps its default. A word that is not a non-negative integer fails before any server starts.

Servers, in order, on these ports:

| Name | Port | Binary |
|------|------|--------|
| `bolt-zig` | 18080 | `zig-out/release/bin/bolt` |
| `c` | 18083 | `bench/c/bolt-bench-c`, compiled as `dev-c` compiles it |
| `cpp` | 18084 | `bench/cpp/bolt-bench-cpp` |
| `rust` | 18082 | `bench/rust/target/release/bolt-bench-rust` |
| `fastify` | 18081 | `node bench/fastify/server.mjs` |

The client is `zig-out/release/bin/bolt-bench`. A response counts only as `HTTP/1.1 200` with the expected body. Readiness is a plaintext request. A server that never becomes ready fails the run and shows that server's log. On exit, the servers this task started are stopped.

## Cleartext HTTP/2 sample — `bench-h2`

Depends on `build-release`. Same argument rule as `bench`. The task states the result is not a ranking claim.

| Name | Port | Binary |
|------|------|--------|
| `bolt-zig` | 18080 | `zig-out/release/bin/bolt` |
| `node` | 18085 | `node bench/node/h2server.mjs` |
| `cpp` | 18086 | `bench/cpp/bolt-bench-cpp-h2` from `bench/cpp/h2server.cpp` |
| `rust` | 18082 | `bench/rust/target/release/bolt-bench-rust` |
| `fastify` | 18081 | `node bench/fastify/server.mjs --http2` |

The C server is not in this sample. The client is `bolt-bench --protocol h2`. A sample counts when status is 200 and the body is `Hello, World!`. Readiness is `curl --http2-prior-knowledge`. The table pivot `bench/h2table.py` still runs. A server that never becomes ready fails the run and shows that server's log.

## HTTP/3 handshake sample — `bench-h3`

Depends on `build-release`. Same argument rule as `bench`. The task states the result is not a ranking claim and that the two clients are not interchangeable.

| Name | Port | How |
|------|------|-----|
| bolt | 18090 | `zig-out/release/bin/bolt --http3`, measured by `bolt-bench --protocol h3` |
| quic-go | 18091 | `bench/h3go` built with `go build`, measured by that program's `--mode load` |

A sample counts when status is 200 and the body is `Hello, World!`. On exit, both servers are stopped.

## README

The build section lists these tasks and does not name `just` or tell the reader to install it. The quick start starts the example server with `moon run dev`. The three sample captions name `moon run bench`, `moon run bench-h2`, and `moon run bench-h3`.
