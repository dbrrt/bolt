# Data Model: Moonrepo Task Runner

Parent: [spec.md](./spec.md). One project, twelve tasks. No remote record.

## Task

A named action in the `bolt` project. A contributor lists it and runs it from the repository root.

| Field | Rule |
| --- | --- |
| Id | One of the twelve ids in [contracts/tasks.md](./contracts/tasks.md) |
| Kind | `build`, `check`, `server`, or `sample` |
| Arguments | Optional words after `--`. Servers take address then port. Samples take connections, warmup, then duration. Missing words use the defaults |
| Inputs | For a build: `build.zig`, `build.zig.zon`, `src/**`. Other kinds do not hash a reuse key |
| Outputs | For a build: that task's prefix directory. Other kinds have none |
| Cache | `local` for builds. Off for checks, servers, and samples |
| Lifetime | A server runs until the contributor stops it. Every other task exits |

A build moves from missed to hit when its inputs are unchanged since the last successful run. A changed input moves it back to missed, and the task runs. A server never moves to hit.

## Local sample

One measurement run. Not a ranking report.

| Field | Rule |
| --- | --- |
| Id | `bench`, `bench-h2`, or `bench-h3` |
| Defaults | 64 connections, 1 second warmup, 3 seconds measured |
| Servers | The set and ports in the contract for that id |
| Pass rule | HTTP/1.1 counts `HTTP/1.1 200` and the expected body. HTTP/2 and HTTP/3 count status 200 and body `Hello, World!` |
| Claim | The task says the run is not a ranking claim. HTTP/3 also says the two clients are not interchangeable |
| Failure | A non-numeric argument fails before a server starts. A server that never accepts a plaintext request fails the run and the server's output is shown. Stopping the task stops the servers it started |

## Ranking report

| Field | Rule |
| --- | --- |
| Id | `rank` |
| Command | `zig build rank`, unchanged |
| Platform | Linux is the ranking platform. The task does not relabel a macOS sample as this report |
| Cache | Off. Each run measures |

## Project

| Field | Rule |
| --- | --- |
| Id | `bolt` |
| Root | Repository root |
| Language | `unknown`. The stub `package.json` does not make this a Node project |
| Toolchain | System `PATH`. No downloaded compiler |
| Dependency install | Off. Tasks that need a compiled bench binary compile it themselves, as `just` does today |
| Result store | `.moon/cache/` on this machine. No account, no remote |

## What is not stored

No Moonbase token. No hosted blob. No second copy of the Zig pin. Sample tables are not stored as a successful cache entry.
