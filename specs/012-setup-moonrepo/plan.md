# Implementation Plan: Moonrepo Task Runner

**Branch**: `012-setup-moonrepo` | **Date**: 2026-12-07 | **Spec**: [spec.md](./spec.md)

**Input**: Feature specification from `/specs/012-setup-moonrepo/spec.md`

## Summary

Moon becomes the one documented task runner. One project at the repository root exposes twelve tasks: debug build, release build, conformance, ranking, five foreground servers, and three local samples. Compile tasks cache locally and install to separate prefixes so they cannot overwrite each other. Servers and samples do not cache. Nothing is downloaded for Zig, Node, Rust, Go, or the C compilers, and no remote cache is configured. The `justfile` is removed. Decisions are in [research.md](./research.md).

## Technical Context

**Language/Version**: Moon 2.6.8, configured with `.moon/workspace.yml` and a root `moon.yml`. `.prototools` pins that moon and Zig 0.16.0, the same pin as `build.zig.zon`. Tasks shell out to those binaries and to the Node, Rust, C, C++, and Go tools already on `PATH`. No `.moon/toolchains.yml`.

**Primary Dependencies**: The `moon` binary on `PATH`. No new library dependency. No Moonbase account.

**Storage**: Local task cache under `.moon/cache/`, gitignored. No remote cache.

**Testing**: `moon run test` runs `zig build test` with caching off. Sample tasks keep today's pass rules. Quickstart is [quickstart.md](./quickstart.md). Task ids and arguments are [contracts/tasks.md](./contracts/tasks.md).

**Target Platform**: macOS for the local samples and the servers, which is where `just` runs today. `moon run rank` still runs `zig build rank`. Linux remains the only ranking platform.

**Project Type**: Repository task graph for a single Zig library. Not a multi-package workspace.

**Performance Goals**: No protocol speed claim. A second `moon run build-release` with unchanged inputs is a cache hit and does not invoke the compiler. Server tasks still reach a plaintext response within 30 seconds when the tools are already installed.

**Constraints**: Do not change protocol behavior, sample pass rules, sample ports, or the ranking workloads. Do not add a remote cache, an account, or CI. A missing tool fails the task and the error names that tool.

**Scale/Scope**: Twelve public tasks. Three sample scripts moved out of `justfile`. Five server entry points. README is the contributor-facing list.

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

Gates are taken from `.specify/memory/constitution.md` v1.0.0.

| Gate | Plan condition | Result |
|------|----------------|--------|
| I. Speed is a measured claim | No new ranking row. Sample tasks print that they are not a ranking claim. `moon run rank` is still `zig build rank`. | Pass |
| II. Protocol correctness | No parser, framer, or I/O change. Conformance stays `zig build test`. | Pass |
| III. Hot path does no extra work | Tasks run outside the server process. The release binary the servers launch is the same `bolt` executable. | Pass |
| IV. Conformance and benchmarks gate changes | `moon run test` is uncached. Sample pass rules and ports stay the ones in the spec. | Pass |
| V. Complexity must win a benchmark | One moon project. No per-language project graph. System compilers stay on `PATH`. | Pass |
| Performance standards | Core protocol code stays Zig. This feature adds task files and shell scripts only. | Pass |
| Development workflow | Spec is written. This plan is the design. Tasks come next. | Pass |

**Post-design re-check**: Passed. The task contract does not add a workload, a competitor, or a cache of the conformance suite. Debug and release outputs use different prefixes so a cache hit cannot restore the wrong binary. Server presets are persistent and uncached, so a listening server is never skipped.

## Project Structure

### Documentation (this feature)

```text
specs/012-setup-moonrepo/
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
├── contracts/
│   └── tasks.md
└── tasks.md
```

### Source Code (repository root)

```text
.prototools             # moon 2.6.8 and Zig 0.16.0 for proto shims
.moon/workspace.yml      # one project, local pipeline, no remote
moon.yml                 # twelve tasks
bench/tasks/serve.sh     # foreground server, address and port
bench/tasks/dev-c.sh     # compile then serve the C server
bench/tasks/dev-cpp.sh   # compile then serve the C++ server
bench/tasks/dev-rust.sh  # cargo build --release, then serve
bench/tasks/bench.sh     # HTTP/1.1 sample
bench/tasks/bench-h2.sh  # cleartext HTTP/2 sample
bench/tasks/bench-h3.sh  # HTTP/3 handshake sample
README.md                # moon commands replace just
justfile                 # deleted
.gitignore               # ignore .moon/cache/
```

**Structure Decision**: The repository root is the only moon project, id `bolt`. Language is set to `unknown` so the root `package.json` is not treated as a Node project and moon does not install its dependencies. Sample and server bodies live in `bench/tasks/` because moon `script` strings do not take the extra arguments a contributor types after `--`.

## Tasks

Public ids, from the repository root. Details and failure rows are in [contracts/tasks.md](./contracts/tasks.md).

| Task | Runs | Cache |
|------|------|-------|
| `build` | `zig build --prefix zig-out/debug` | local |
| `build-release` | `zig build -Doptimize=ReleaseFast --prefix zig-out/release` | local |
| `test` | `zig build test` | off |
| `rank` | `zig build rank` | off |
| `dev` | `zig-out/release/bin/bolt`, after `build-release` | off, server |
| `dev-fastify` | `node bench/fastify/server.mjs` | off, server |
| `dev-rust` | release `bolt-bench-rust` | off, server |
| `dev-c` | `bench/c/bolt-bench-c` | off, server |
| `dev-cpp` | `bench/cpp/bolt-bench-cpp` | off, server |
| `bench` | HTTP/1.1 sample, after `build-release` | off |
| `bench-h2` | cleartext HTTP/2 sample, after `build-release` | off |
| `bench-h3` | HTTP/3 handshake sample, after `build-release` | off |

`dev` is a server by moon's name rule. The other four server tasks set `preset: server`. Sample tasks do not depend on server tasks. A non-persistent task cannot depend on a persistent one, and the samples already start and stop their own processes.

Inputs for both Zig builds are `build.zig`, `build.zig.zon`, and `src/**`. Outputs are that task's prefix only. A one-line change under `src/` misses the cache. A second run with the same inputs hits it and does not invoke `zig`.

Contributor arguments go after `--`:

```text
moon run dev -- 127.0.0.1 9090
moon run bench -- 4 0 1
```

Omitted arguments keep the defaults in the spec. A present sample argument that is not a non-negative integer fails before a server starts.

## What changes for readers

The README build section and the quick-start `just dev` become `moon run` lines. `just bench`, `just bench-h2`, and `just bench-h3` in the README become the matching moon tasks. Two comments in `src/h2.zig` that name `just bench-h2` name `moon run bench-h2` instead. The words change. The HTTP/2 path does not.

`specs/002-transport-and-h2-boundary/spec.md`, `specs/003-http2-server/quickstart.md`, and `specs/003-http2-server/tasks.md` mention `just` as the way to start a server or a sample. Those instructions name the moon task. Their pass rules stay.

## Complexity

No second project. No toolchain plugin. No remote cache. The shell scripts are the current `justfile` bodies, pointed at `zig-out/release` instead of `zig-out`, with the numeric check the spec adds.
