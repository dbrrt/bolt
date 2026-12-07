# Research: Moonrepo Task Runner

Decisions for [plan.md](./plan.md). The spec asked for moon as the task runner and left the layout, the cache, and the toolchain to this phase.

## Decision: One project at the repository root

**Rationale**: The twelve workflows share one library binary and one set of bench programs. A project per language would be a graph with nothing to build first. Constitution V keeps the simpler form when it does not lose a measured workload. There is no such workload here.

**Alternatives considered**: A project for Zig, one for `bench/rust`, one for `bench/fastify`, one for the C and C++ servers, and one for `bench/h3go`. Rejected. `moon run` would need a project id on every command, and the samples would wait on five projects to say the same thing the shell already says.

## Decision: Moon 2 config, system tools, proto pins for moon and Zig only

**Rationale**: Docs used for this plan are the moon 2 pages (workspace, project tasks, toolchain). Tasks invoke `zig`, `node`, `cargo`, `cc`, `c++`, and `go` by name. Moon does not download them: there is no `.moon/toolchains.yml`. The root `package.json` is a stub. `language: unknown` keeps moon from treating the repo as a Node project. `pipeline.installDependencies: false` keeps `moon run test` from running npm or cargo before the task.

`.prototools` pins `zig` to `0.16.0` and `moon` to `2.6.8`. The Zig pin is the same value as `build.zig.zon`. On this machine the unpinned proto shim was Zig 0.17, which cannot compile `build.zig`, and the unpinned `moon` shim had no version to run. A missing `zig` still fails with `zig` in the error (FR-1210). Node, Rust, C, C++, and Go stay on `PATH`.

**Alternatives considered**: Pin Zig, Node, Rust, and Go in `.moon/toolchains.yml` and let moon install them. Rejected. The spec says this feature does not change the pinned compiler or which tools the samples already expect. Leaving Zig unpinned was also rejected once the shim resolved to 0.17.

## Decision: Local cache on the two Zig builds only

**Rationale**: SC-005 is a reused release build that does not compile. Moon's cache hit is that report. `options.cache: local` stores the result on disk and does not upload it. No `remote` block is set, so no account is required (FR-1212). `test`, `rank`, the five servers, and the three samples set `cache: false`. A cached conformance run could hide a missed input. A cached sample would reprint an old table. A cached server would not listen.

**Alternatives considered**: Cache every task. Rejected for the rows above. Cache the C, C++, Rust, and Go compiles inside moon as well. Rejected. Those compilers already rebuild only when their own inputs change, the spec does not require a moon hit for them, and archiving `bench/rust/target/` is a large cache for no required outcome.

## Decision: Separate install prefixes

**Rationale**: `zig build` and `zig build -Doptimize=ReleaseFast` both install `bolt`, `bolt-bench`, and `bolt-rank` into the same `zig-out/`. Two cached tasks that archive one directory will restore the wrong binary. Debug installs to `zig-out/debug`. Release installs to `zig-out/release`. Servers and samples launch `zig-out/release/bin/bolt` and `zig-out/release/bin/bolt-bench`. `zig build test` and `zig build rank` keep the default prefix and are uncached, so they do not participate in that pair.

**Alternatives considered**: Cache only `build-release` and leave debug on `zig-out/`. Rejected. A later debug build would still overwrite the release tree the samples use, and the debug task would not meet the same reuse rule the spec states for a build task.

## Decision: Shell files take the arguments after `--`

**Rationale**: Moon runs a `script` string with the shell and does not treat `$1` inside that string as the contributor's extra arguments. A `command` of `bash` plus the script path does. `moon run dev -- 127.0.0.1 9090` appends those two words. Omitted words keep the spec defaults. The long sample bodies move out of `justfile` into `bench/tasks/` so the YAML stays a graph.

**Alternatives considered**: Inline `script` with environment variables and `KEY=value moon run`. Rejected. The spec's acceptance is positional arguments with defaults, which is how `just bench 4 0 1` works today. Env-only overrides would not match that.

## Decision: Retire `justfile` rather than wrap it

**Rationale**: FR-1208 says the README names moon and does not tell the reader to install a second runner. A `justfile` that remains the real implementation leaves two interfaces. The sample scripts are the recipes, called by moon.

**Alternatives considered**: Keep `just` as a thin wrapper around `moon run`. Rejected. Readers would still see `just`, and the feature would not have one task runner.

## Decision: Do not add CI or a hosted cache

**Rationale**: The repository has no CI workflow. The spec leaves remote cache and CI out. `cache: local` is the whole store.

**Alternatives considered**: A GitHub Actions workflow that runs `moon run test`. Rejected. Out of scope, and the constitution's gate is still `zig build test`, which `moon run test` already runs.
