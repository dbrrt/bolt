# Feature Specification: Moonrepo Task Runner

**Feature Branch**: `012-setup-moonrepo`

**Created**: 2026-12-07

**Status**: Draft

**Input**: User description: "setup moonrepo"

## User Scenarios & Testing *(mandatory)*

### User Story 1 - One task list for the repository (Priority: P1)

A contributor asks the repository's task runner what it can do and sees every workflow the README already documents: a debug build, a release build, the conformance suite, the ranking report, the example server, and the three local samples. They start each of those from that one runner. They do not install or invoke a second runner to do so.

**Why this priority**: The repository already has these workflows, split across a build tool and an optional recipe runner. A second interface is the problem this feature removes.

**Independent Test**: List the tasks. Confirm each workflow below is present. Run the conformance suite from the task runner and confirm it passes. Run a release build from the task runner and confirm the example server binary exists.

**Acceptance Scenarios**:

1. **Given** a checkout with the tools the README already requires, **When** the contributor lists tasks, **Then** the list includes a debug build, a release build, the conformance suite, the ranking report, the example server, and the three local samples.
2. **Given** that list, **When** the contributor runs the conformance suite, **Then** it passes and reports the same pass result as running the suite the way the README describes today.
3. **Given** that list, **When** the contributor runs the release build, **Then** the build finishes and the example server binary is produced.
4. **Given** the README build section after this feature, **When** a contributor follows it, **Then** every command on that page is this task runner. The page does not tell them to install another runner.

---

### User Story 2 - Example and comparison servers (Priority: P1)

A contributor starts the example server and each comparison server the local samples already use. Each one listens on the same default address it listens on today, and the contributor can name a different address and port. The server stays in the foreground until the contributor stops it. A short successful response on the plaintext path shows the server is up.

**Why this priority**: Local samples and manual checks depend on these servers. Moving them behind the task runner must not change where they listen or how a person starts them.

**Independent Test**: Start the example server with no extra arguments. Request the plaintext path on `127.0.0.1:8080` and confirm a successful short response. Stop it. Repeat for each comparison server on its default port.

**Acceptance Scenarios**:

1. **Given** no address and no port, **When** the contributor starts the example server, **Then** it listens on `127.0.0.1:8080` and a plaintext request succeeds.
2. **Given** an address and a port, **When** the contributor starts the example server with those values, **Then** it listens there and not on the default.
3. **Given** no extra arguments, **When** the contributor starts each comparison server, **Then** the Node server listens on `127.0.0.1:8081`, the Rust server on `127.0.0.1:8082`, the C server on `127.0.0.1:8083`, and the C++ server on `127.0.0.1:8084`, and each answers a plaintext request.
4. **Given** a running server task, **When** the contributor stops it, **Then** the process exits and the port is free.

---

### User Story 3 - Local samples keep their meaning (Priority: P1)

A contributor runs the HTTP/1.1 sample, the cleartext HTTP/2 sample, and the HTTP/3 handshake sample from the task runner. Defaults stay 64 connections, 1 second of warmup, and 3 seconds measured. The contributor can pass a different connection count, warmup, and duration. A response counts only under the rule that sample already uses. These runs stay local samples. They are not a ranking claim. The ranking report stays a separate task and is still the only ranking report.

**Why this priority**: The README publishes these samples. A task-runner move that changes the pass rule, the defaults, or which servers run would rewrite the published numbers' meaning.

**Independent Test**: Run each sample with defaults. Confirm the servers, ports, and pass rule below. Run the HTTP/1.1 sample with 4 connections, 0 seconds warmup, and 1 second measured, and confirm those settings are the ones that ran.

**Acceptance Scenarios**:

1. **Given** default arguments, **When** the contributor runs the HTTP/1.1 sample, **Then** it builds the release example server, the C server, the C++ server, the Rust server, and runs the Node server, measures them on ports 18080, 18083, 18084, 18082, and 18081, and counts a response only as HTTP/1.1 200 with the expected body.
2. **Given** default arguments, **When** the contributor runs the cleartext HTTP/2 sample, **Then** it measures the example server on 18080, the Node HTTP/2 server on 18085, the C++ HTTP/2 server on 18086, the Rust server on 18082, and the Node server in HTTP/2 mode on 18081. A sample counts when status is 200 and the body is `Hello, World!`. The C server is not part of this sample. The task states that the result is not a ranking claim.
3. **Given** default arguments, **When** the contributor runs the HTTP/3 handshake sample, **Then** the example server listens on 18090 and the Go server listens on 18091. The example server is measured by its own client. The Go server is measured by its own client. A sample counts when status is 200 and the body is `Hello, World!`. The task states that the result is not a ranking claim and that the two clients are not interchangeable.
4. **Given** 4 connections, 0 seconds warmup, and 1 second measured, **When** the contributor runs any of the three samples with those arguments, **Then** the sample uses those three values and not the defaults.
5. **Given** a server that never accepts a plaintext request, **When** a sample is waiting for it, **Then** the sample fails and shows that server's output. It does not print a zero row as success.

---

### User Story 4 - Unchanged work is not repeated (Priority: P2)

A contributor runs a build task, changes nothing the task reads, and runs it again. The second run finishes without compiling again. A change to an input the task reads causes that task to run again.

**Why this priority**: Skipping repeated work is the reason to adopt this task runner. The workflows in stories 1–3 are useful without it; this story is the gain on top.

**Independent Test**: Run the release build twice with no edits between the runs. Confirm the second run reports that it reused the previous result. Touch a source file the build reads, run it again, and confirm it compiles again.

**Acceptance Scenarios**:

1. **Given** a successful release build, **When** the contributor runs it again and no input has changed, **Then** the runner reports a reused result and does not compile again.
2. **Given** a changed input of that build, **When** the contributor runs it again, **Then** the task runs again and the binary matches the change.
3. **Given** a long-running server task, **When** the contributor starts it, **Then** it is not skipped as already done. Server tasks run when asked.

---

### Edge Cases

- A required tool is missing. The task fails before it reports a sample or a pass, and the failure names the missing tool.
- The contributor passes a port that is already taken. The server task fails. It does not attach to the process that already holds the port.
- The contributor passes a connection count, warmup, or duration that is not a non-negative number. The sample fails before it starts a server.
- A sample is not a speed claim. Publishing its rows as "fastest" is out of scope and unchanged: a claim still has to name the workload, the hardware, the competitor, and the ranking command.
- This feature does not change protocol behavior. Conformance results after the move match conformance results before it.
- Tasks run with a local store of previous results. No account, token, or remote service is required to list or run a task.
- Stopping a sample or a server task stops the servers it started. No sample server is left listening.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-1201**: The repository MUST expose one task runner, moon, as the documented way to build, test, rank, serve, and sample.
- **FR-1202**: A contributor MUST be able to list every task in FR-1203 through FR-1208 from one command.
- **FR-1203**: The runner MUST provide a debug build and a release build. The release build MUST produce the example server binary the samples launch.
- **FR-1204**: The runner MUST provide the conformance suite. Its pass result MUST match the suite the README already documents.
- **FR-1205**: The runner MUST provide the ranking report as its own task. A local sample MUST NOT be presented as that report.
- **FR-1206**: The runner MUST provide the example server and the four comparison servers. Defaults MUST be `127.0.0.1` on ports 8080 (example), 8081 (Node), 8082 (Rust), 8083 (C), and 8084 (C++). Each MUST accept an address and a port. Each MUST stay in the foreground until stopped.
- **FR-1207**: The runner MUST provide the HTTP/1.1 sample, the cleartext HTTP/2 sample, and the HTTP/3 handshake sample. Defaults MUST be 64 connections, 1 second warmup, and 3 seconds measured. Each MUST accept those three arguments. Pass rules, server sets, and ports MUST match User Story 3. Each sample MUST say it is not a ranking claim.
- **FR-1208**: The README build section MUST name these tasks and MUST NOT instruct the contributor to install a second task runner. References that currently tell a reader to run the optional recipe runner MUST name the moon task instead.
- **FR-1209**: A build task whose inputs have not changed MUST reuse its previous result and MUST NOT compile again. A changed input MUST run the task again. A server task MUST run every time the contributor starts it.
- **FR-1210**: A missing tool, a taken port, or a non-numeric sample argument MUST fail the task before it reports success. A sample whose server never becomes ready MUST fail and MUST show that server's output.
- **FR-1211**: Stopping a task MUST stop the servers that task started.
- **FR-1212**: Tasks MUST run from a local result store. The contributor MUST NOT need an account or a remote service.
- **FR-1213**: This feature MUST NOT change protocol behavior, the conformance assertions, the sample pass rules, or what the ranking report measures.

### Key Entities

- **Task**: A named workflow a contributor can list and run. It has a visible outcome (a binary, a pass or fail, a listening server, or a sample table) and optional arguments (address, port, connections, warmup, duration).
- **Local sample**: One of the three measurement runs. It records throughput and latency for a fixed server set. It is not a ranking claim.
- **Ranking report**: The separate Linux report already documented in the README. It stays the only ranking output.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: In under a minute, without reading source, a contributor can list tasks and see all twelve: debug build, release build, conformance suite, ranking report, example server, Node server, Rust server, C server, C++ server, HTTP/1.1 sample, HTTP/2 sample, and HTTP/3 sample.
- **SC-002**: On a machine that already passes the conformance suite, running that suite from the task runner passes, and the result matches a direct run of the same suite.
- **SC-003**: With tools already installed, the example server started from the task runner answers a plaintext request on `127.0.0.1:8080` within 30 seconds. Each comparison server does the same on its default port.
- **SC-004**: Each default sample uses 64 connections, 1 second of warmup, and 3 seconds measured, and a row counts only under that sample's existing pass rule. A server that never becomes ready yields a failed run, not a successful table.
- **SC-005**: After a successful release build, a second run with no input change finishes without compiling and reports a reused result. A one-line source change causes the next run to compile again.
- **SC-006**: A new reader of the README can start the example server and find the three samples using only the documented task runner. The page names zero additional runners.

## Assumptions

- Moon is the task runner this feature adopts. Naming it is the request, not an internal choice of library.
- The optional recipe runner is retired in this feature. Its workflows move to moon, and the README stops telling readers to install it. The build tool the README already requires for the language stays required; this feature does not change the pinned compiler.
- Debug build, release build, conformance suite, and ranking report mean the four actions the README build section already documents, invoked through moon.
- Comparison servers stay the Node, Rust, C, and C++ programs the samples already build and launch. This feature does not add or remove a competitor.
- Sample ports stay 18080 (example), 18081 (Node), 18082 (Rust), 18083 (C), 18084 (C++), 18085 (Node HTTP/2), 18086 (C++ HTTP/2), 18090 (example HTTP/3), and 18091 (Go HTTP/3).
- No remote cache, no hosted account, and no continuous-integration workflow are in scope. None of those exist today.
- Local samples remain local samples. Linux remains the ranking platform. This feature does not publish a speed claim.
- Server tasks are foreground tasks. They are not background daemons the runner supervises after the contributor disconnects.
