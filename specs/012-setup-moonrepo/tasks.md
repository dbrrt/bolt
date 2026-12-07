---
description: "Task list for moon as the repository task runner"
---

# Tasks: Moonrepo Task Runner

**Input**: Design documents from `/specs/012-setup-moonrepo/`

**Prerequisites**: plan.md, spec.md, research.md, data-model.md, contracts/

**Tests**: Not requested. Validation is the quickstart, run in the polish phase.

**Organization**: Tasks are grouped by user story so each story can be checked on its own.

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no dependencies)
- **[Story]**: Which user story this task belongs to (US1–US4)
- Include exact file paths in descriptions

## Path Conventions

- Moon config at the repository root: `.moon/workspace.yml`, `moon.yml`
- Task scripts: `bench/tasks/`
- Contributor docs: `README.md`

## Phase 1: Setup (Shared Infrastructure)

**Purpose**: One moon project, local result store, no downloaded toolchain

- [x] T001 Create `.moon/workspace.yml` with one project. `data-model.md` `Project.Id` is `bolt`. `data-model.md` `Project.Root` is the repository root. `data-model.md` `Project.Toolchain` is the system `PATH` (no `.moon/toolchains.yml`). `data-model.md` `Project.Dependency install` is off (`pipeline.installDependencies: false`). `vcs.defaultBranch` is `main`
- [x] T002 [P] Ignore `.moon/cache/` in `.gitignore`. That directory is `data-model.md` `Project.Result store`

---

## Phase 2: Foundational (Blocking Prerequisites)

**Purpose**: The project file every task is added to. No task runs until this file exists

**⚠️ CRITICAL**: No user story work can begin until this phase is complete

- [x] T003 Create `moon.yml` with `language: unknown`, which is `data-model.md` `Project.Language`, and an empty `tasks` map
- [x] T004 [P] Create `bench/tasks/args.sh` with the non-negative integer check used by later scripts. A present argument that fails the check exits before any server starts (`data-model.md` `Local sample.Failure` for the numeric half of that rule)

**Checkpoint**: `moon tasks` loads the `bolt` project and lists no tasks yet

---

## Phase 3: User Story 1 - One task list (Priority: P1) 🎯 MVP

**Goal**: A contributor can list and run the debug build, the release build, the conformance suite, and the ranking report from moon

**Independent Test**: `moon task list` shows `build`, `build-release`, `test`, and `rank`. `moon run test` matches a direct `zig build test`. `moon run build-release` produces `zig-out/release/bin/bolt`

### Implementation for User Story 1

- [x] T005 [US1] Add `build` and `build-release` to `moon.yml`. Ids are `data-model.md` `Task.Id`. Kind is `data-model.md` `Task.Kind` `build`. Commands and prefixes are in `contracts/tasks.md`. Do not set the cache fields here; User Story 4 owns them
- [x] T006 [US1] Add `test` and `rank` to `moon.yml`. `data-model.md` `Ranking report.Id` is `rank`. `data-model.md` `Ranking report.Command` is `zig build rank`. `data-model.md` `Ranking report.Platform` stays Linux: the task does not add sample flags. `data-model.md` `Ranking report.Cache` is off. `test` is `data-model.md` `Task.Kind` `check` and runs `zig build test` with cache off

**Checkpoint**: The four check and build tasks run. Servers and samples are not required yet

---

## Phase 4: User Story 2 - Servers (Priority: P1)

**Goal**: The example server and the four comparison servers listen on today's default ports and accept an address and a port

**Independent Test**: `moon run dev` answers `http://127.0.0.1:8080/plaintext`. Each comparison server answers on its default port from `contracts/tasks.md`. Stopping the task frees the port

### Implementation for User Story 2

- [x] T007 [P] [US2] Write `bench/tasks/serve.sh` for the example server and the Node server. Arguments are `data-model.md` `Task.Arguments`: optional address, then optional port, defaults from `contracts/tasks.md`
- [x] T008 [P] [US2] Write `bench/tasks/dev-c.sh` to compile `bench/c/server.c` and serve it. Same `data-model.md` `Task.Arguments` rule. Default port 8083
- [x] T009 [P] [US2] Write `bench/tasks/dev-cpp.sh` to compile `bench/cpp/server.cpp` and serve it. Default port 8084
- [x] T010 [P] [US2] Write `bench/tasks/dev-rust.sh` to build `bench/rust` with `--target-dir bench/rust/target` and serve `bolt-bench-rust`. Keep the `justfile` cargo-home fallback so a missing `cargo` on `PATH` still finds the local toolchain. Default port 8082
- [x] T011 [US2] Register `dev`, `dev-fastify`, `dev-rust`, `dev-c`, and `dev-cpp` in `moon.yml` as servers. `data-model.md` `Task.Kind` is `server`. `data-model.md` `Task.Lifetime` is until the contributor stops the task (`preset: server`). `data-model.md` `Task.Cache` is off for these five. `dev` depends on `build-release`

**Checkpoint**: Each server task listens, accepts an address and port override, and exits when stopped

---

## Phase 5: User Story 3 - Local samples (Priority: P1)

**Goal**: The three samples keep their servers, ports, defaults, and pass rules, and they say they are not a ranking claim

**Independent Test**: `moon run bench -- abc 0 1` fails before a server starts. A default run uses ports and pass rules in `contracts/tasks.md`

### Implementation for User Story 3

- [x] T012 [P] [US3] Write `bench/tasks/bench.sh` from the `just bench` body, launching `zig-out/release/bin/bolt` and `zig-out/release/bin/bolt-bench` instead of calling `zig build`. `data-model.md` `Local sample.Id` `bench`. `data-model.md` `Local sample.Defaults` are 64, 1, and 3. `data-model.md` `Local sample.Servers` and `data-model.md` `Local sample.Pass rule` are the HTTP/1.1 rows in `contracts/tasks.md`. `data-model.md` `Local sample.Claim` requires the script to say this is not a ranking claim. `data-model.md` `Local sample.Failure` requires a bad argument to exit first, and a server that never becomes ready to fail and show its log
- [x] T013 [P] [US3] Write `bench/tasks/bench-h2.sh` from the `just bench-h2` body with the same release binaries. Cite `data-model.md` `Local sample.Id` `bench-h2`, and the HTTP/2 servers, pass rule, claim, and failure rows already defined for `Local sample.Servers`, `Local sample.Pass rule`, `Local sample.Claim`, and `Local sample.Failure`
- [x] T014 [P] [US3] Write `bench/tasks/bench-h3.sh` from the `just bench-h3` body with the release bolt binary. Cite `data-model.md` `Local sample.Id` `bench-h3` and the same four `Local sample` fields for the HTTP/3 rows, including the line that the two clients are not interchangeable
- [x] T015 [US3] Register `bench`, `bench-h2`, and `bench-h3` in `moon.yml`. Each depends on `build-release`, cache off (`data-model.md` `Task.Cache`). They must not depend on the server tasks

**Checkpoint**: The three sample tasks are listed and the argument check fails closed

---

## Phase 6: User Story 4 - Unchanged work is not repeated (Priority: P2)

**Goal**: A second release build with no input change does not compile. A changed source file compiles again. Servers still run every time

**Independent Test**: Run `moon run build-release` twice with no edits. The second run reports a reused result and does not invoke `zig`. Touch a file under `src/` and confirm the next run compiles

### Implementation for User Story 4

- [x] T016 [US4] Set `data-model.md` `Task.Inputs` to `build.zig`, `build.zig.zon`, and `src/**` on `build` and `build-release` in `moon.yml`. Set `data-model.md` `Task.Outputs` to that task's prefix only. Set `data-model.md` `Task.Cache` to `local` for those two tasks and leave every server, sample, `test`, and `rank` uncached

**Checkpoint**: Cache hit and cache miss match the quickstart. `zig-out/debug` and `zig-out/release` do not replace each other

---

## Phase 7: Polish & Cross-Cutting Concerns

**Purpose**: One reader-facing runner, and the quickstart

- [x] T017 Update `README.md` so the quick start, the build table, and the three sample captions use `moon run`. Do not tell the reader to install `just`
- [x] T018 [P] Rename reader-facing `just` instructions to the moon task in `specs/002-transport-and-h2-boundary/spec.md`, `specs/003-http2-server/quickstart.md`, `specs/003-http2-server/tasks.md`, and the two `just bench-h2` comments in `src/h2.zig`. Do not change HTTP behavior
- [x] T019 Delete `justfile` now that `bench/tasks/` and `moon.yml` own the workflows
- [x] T020 Run the checks in `specs/012-setup-moonrepo/quickstart.md` that do not need a full multi-server sample: task list, `moon run test` against `zig build test`, release-build reuse, and `moon run bench -- abc 0 1`

---

## Dependencies & Execution Order

### Phase Dependencies

- **Setup (Phase 1)**: No dependencies
- **Foundational (Phase 2)**: Depends on Setup. Blocks all stories
- **User Story 1 (Phase 3)**: Depends on Foundational. No other story
- **User Story 2 (Phase 4)**: Depends on Foundational. `dev` also depends on `build-release` from User Story 1
- **User Story 3 (Phase 5)**: Depends on Foundational and on `build-release` from User Story 1. Does not depend on User Story 2
- **User Story 4 (Phase 6)**: Depends on the build tasks from User Story 1
- **Polish (Phase 7)**: Depends on the stories whose commands the README names

### User Story Dependencies

- **User Story 1 (P1)**: Starts after Foundational. MVP
- **User Story 2 (P1)**: Starts after Foundational. The example server waits on User Story 1's release build
- **User Story 3 (P1)**: Starts after User Story 1's release build. Sample scripts do not call server tasks
- **User Story 4 (P2)**: Starts after User Story 1's build tasks exist. It only edits their cache fields

### Parallel Opportunities

- T001 and T002 touch different files
- T003 and T004 touch different files
- T007, T008, T009, and T010 touch different scripts
- T012, T013, and T014 touch different scripts
- T018 touches different files from T017

---

## Parallel Example: User Story 2

```bash
# Four server scripts, four files:
Task: "Write bench/tasks/serve.sh"
Task: "Write bench/tasks/dev-c.sh"
Task: "Write bench/tasks/dev-cpp.sh"
Task: "Write bench/tasks/dev-rust.sh"
```

---

## Implementation Strategy

### MVP First (User Story 1 Only)

1. Complete Phase 1 and Phase 2
2. Complete User Story 1
3. Stop and check: `moon task list`, `moon run test`, `moon run build-release`

### Incremental Delivery

1. Setup and foundational config
2. User Story 1: builds and checks
3. User Story 2: servers
4. User Story 3: samples
5. User Story 4: local cache on the two builds
6. Polish: README, retire `justfile`, quickstart

### Parallel Team Strategy

After Foundational:

- One person: User Story 1 in `moon.yml`
- Another: User Story 2 scripts, then register them after `build-release` exists
- Another: User Story 3 scripts, registered after `build-release` exists

---

## Notes

- [P] tasks are different files with no ordering requirement
- User Story 4 is the cache behavior of the User Story 1 build tasks, not a new command
- Sample tasks stay uncached so a table is a new run
- Commit after each phase if you are committing. This task list does not itself commit
