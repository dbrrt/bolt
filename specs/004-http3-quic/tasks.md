---
description: "Task list for HTTP/3 over QUIC server implementation"
---

# Tasks: HTTP/3 over QUIC

**Input**: Design documents from `/specs/004-http3-quic/`

**Prerequisites**: plan.md, spec.md, research.md, data-model.md, contracts/, quickstart.md

**Tests**: Required. Constitution principle IV and `contracts/quic-http3.md` say every new protocol behavior lands with a `zig build test` case that fails before the implementation and passes after it. Tests live in the Zig sources (`src/qpack.zig`, `src/quic_tls.zig`, `src/quic.zig`, `src/conformance.zig`), not a separate `tests/` tree. `curl --http3` stays a manual check in `quickstart.md`.

**Organization**: Tasks are grouped by user story so each story can be implemented and tested as its own increment.

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no dependency on an incomplete task)
- **[Story]**: User story label (`[US1]` … `[US5]`). Setup, foundational, and polish tasks have no story label
- Every task names a file path

## Path Conventions

- Library sources: `src/` at the repository root
- HTTP/3 acceptance tests: `src/conformance.zig`
- QPACK unit tests: `src/qpack.zig`
- QUIC packet and recovery tests: `src/quic.zig`
- Handshake vectors: `src/quic_tls.zig`
- Test-only client: `src/h3_test_client.zig`, not exported from `src/root.zig`
- UDP bind: `src/server.zig`, `src/io_linux.zig`, `src/io_macos.zig`, `src/io_poll.zig`
- `src/conn.zig` `processBuffer` stays the HTTP/1.1 loop. No QUIC branch there

---

## Phase 1: Setup

**Purpose**: Give the new modules a place in the existing Zig library

- [X] T001 Add compiling `src/quic.zig`, `src/quic_tls.zig`, `src/qpack.zig`, `src/h3.zig`, and `src/h3_test_client.zig` modules. Reference `quic`, `quic_tls`, `qpack`, and `h3` from `src/root.zig`, including the root `test` block. Do not export `h3_test_client`. Do not add a second public handler type. `build.zig.zon` stays `0.0.0`.

---

## Phase 2: Foundational (Blocking Prerequisites)

**Purpose**: Shared types, the certificate fixture, QPACK, and initial-packet crypto. No UDP socket is bound and no request is served until User Story 1.

**⚠️ CRITICAL**: No user story work begins until this phase is complete

- [X] T002 [P] Add `http_3` to `Version` in `src/parse.zig` per `contracts/handler-mapping.md`. `http_2` is already present. Fix every exhaustive `switch` on `Version` under `src/` so `zig build test` compiles.
- [X] T003 [P] Add `http3: bool = false`, `http3_cert_pem`, and `http3_key_pem` to `Limits` in `src/conn.zig` per `data-model.md` `Limits.http3`, `Limits.http3_cert_pem`, and `Limits.http3_key_pem`. Existing `Limits` literals stay valid. Do not bind a socket in this task.
- [X] T004 [P] Check in a test-only ECDSA P-256 certificate and matching key at `src/fixtures/http3_cert.pem` and `src/fixtures/http3_key.pem`. They are a local fixture, not a trust anchor. `src/h3_fixture.zig` exposes the PEM bytes to tests and to `src/rank.zig` later. Do not export the fixture from `src/root.zig`.
- [X] T005 [P] Write failing QPACK tests in `src/qpack.zig` for a static-table index, a Huffman literal, a rejected dynamic-table reference, a rejected capacity change, a field section of `max_head_len` bytes accepted, and one byte over refused. Run `zig build test` and confirm these tests fail.
- [X] T006 [P] Write failing RFC 9001 initial-packet protection tests in `src/quic_tls.zig` using the published vectors. Confirm they fail before T008. Do not install 0-RTT keys.
- [X] T007 Implement the RFC 9204 static table, Huffman, and literal decode in `src/qpack.zig` so T005 passes. Dynamic table capacity stays 0. A dynamic-table reference or a capacity change is an error and must not commit decoder state. No C library.
- [X] T008 Implement QUIC initial-packet protection in `src/quic_tls.zig` so T006 passes. Use `std.crypto` only: X25519, AES-128-GCM, ChaCha20-Poly1305, SHA-256, and HKDF. Do not call `std.crypto.tls.Client`.
- [X] T009 Implement long-header and short-header packet codec in `src/quic.zig`: version `0x00000001`, an 8-byte connection id, and a Version Negotiation packet for any other version. This task does not open a socket.
- [X] T010 Define the per-worker `QuicConn` freelist in `src/quic.zig` after T009. Reserve `data-model.md` `QuicConn.Local connection id`, `QuicConn.Peer connection ids`, `QuicConn.Path`, `QuicConn.Packet number spaces`, `QuicConn.Recovery`, `QuicConn.Amplification`, `QuicConn.Streams`, `QuicConn.Header arena`, and `QuicConn.Idle deadline`. The slot is not stored in TCP `ConnMeta`. 0-RTT keys are not a field.

**Checkpoint**: `zig build test` is green, including the new QPACK and initial-packet tests. The listener still binds TCP only.

---

## Phase 3: User Story 1 - One HTTP/3 request (Priority: P1) 🎯 MVP

**Goal**: With HTTP/3 enabled and a P-256 certificate, one finished handshake and one well-formed retrieval run the existing handler once and return that status and body. With HTTP/3 left off, no UDP socket is bound.

**Independent Test**: The test client in `src/h3_test_client.zig` completes one handshake against `127.0.0.1` and a spare port, sends `GET /plaintext`, and reads `Hello, World!`. A second test leaves `http3` false and does not bind UDP.

### Tests for User Story 1

- [X] T011 [US1] Add failing tests in `src/conformance.zig` for spec scenarios 1–3: one retrieval returns the handler body; the handler sees method, target, headers, and body with `version = http_3` and `host` from `:authority`; `http3` false does not bind UDP and the TCP listener still answers HTTP/1.1. Drive the retrieval through `src/h3_test_client.zig`. Confirm the new tests fail before T012.

### Implementation for User Story 1

- [X] T012 [US1] Implement the test-only client in `src/h3_test_client.zig`: one QUIC v1 handshake, ALPN `h3`, one `GET /plaintext`, read the body. It is not exported from `src/root.zig` and it is not the public client in `specs/006-client-api/`.
- [X] T013 [US1] Implement the server handshake in `src/quic_tls.zig`. Parse `data-model.md` `Limits.http3_cert_pem` and `Limits.http3_key_pem` as ECDSA P-256 and fail `listen` when they are empty, not PEM, not P-256, or mismatched. ALPN must be `h3`. Accept only `TLS_AES_128_GCM_SHA256` and `TLS_CHACHA20_POLY1305_SHA256` with X25519. Install application keys in `data-model.md` `QuicConn.Packet number spaces` and wipe handshake keys when the slot is freed. Discard 0-RTT datagrams without changing stream state.
- [X] T014 [US1] Complete the lossless packet path in `src/quic.zig` so one handshake can finish. Enforce `data-model.md` `QuicConn.Local connection id` (server-chosen, 8 bytes, stable for the slot), `data-model.md` `QuicConn.Peer connection ids` (stored, never replaced by this server), `data-model.md` `QuicConn.Path` (source address at verification), `data-model.md` `QuicConn.Amplification` (send budget 3 × bytes received until the handshake completes), and `data-model.md` `QuicConn.Recovery` (NewReno variables exist; loss recovery is User Story 3). Do not send Retry or `NEW_CONNECTION_ID`.
- [X] T015 [US1] Serve one request in `src/h3.zig`. Open the control stream and the two QPACK streams on `data-model.md` `QuicConn.Streams`. Decode the field section into `data-model.md` `QuicConn.Header arena`. Map `data-model.md` `Request stream.Id` (0, 4, 8, …), `Request stream.HTTP/3 state`, and `Request stream.Body` onto `data-model.md` `Handler call.method`, `Handler call.target`, `Handler call.headers` (`host` from `:authority`; pseudo-headers not copied), `Handler call.body`, `Handler call.version` (`http_3`), and `Handler call.keep_alive`. `:scheme` must be `https`. Run the existing handler once, one call at a time. Write `:status` and DATA. Strip `connection` and `transfer-encoding`. `HEAD` sends content-length and no DATA. Methods match HTTP/1.1, including `allow_extended_methods`; a disallowed method on a valid field section gets 405 and the connection stays up. `setChunkedChunks` is DATA of the decoded bytes. `resp.close` finishes the response, then closes the QUIC connection.
- [X] T016 [US1] Bind UDP from `listen` in `src/server.zig` only when `data-model.md` `Limits.http3` is true, and arm that fd in `src/io_linux.zig`, `src/io_macos.zig`, and `src/io_poll.zig`. `data-model.md` `UdpSlot.fd` is IPv4, non-blocking, `SO_REUSEPORT`, same address and port as TCP. On Darwin set `FD_CLOEXEC` and `O_NONBLOCK` with `fcntl`, not `SOCK.CLOEXEC`. Each wake calls `recvfrom` once into `data-model.md` `UdpSlot.recv scratch` and demuxes through `data-model.md` `UdpSlot.Remote map`. A bad certificate fails `listen` before accept. `http3` false queues no UDP operation. TCP completions stay on their current path.

**Checkpoint**: T011 is green. `curl --http3` is optional. The default server still binds TCP only.

---

## Phase 4: User Story 2 - Refuse bad handshakes and bad HTTP/3 (Priority: P1)

**Goal**: A failed handshake, an amplification attempt, an illegal frame, or an over-limit request does not call the handler. A well-formed connection beside it still completes.

**Independent Test**: Each row in `contracts/quic-http3.md` under Packets and the refusal rows under HTTP/3 runs on its own connection. The handler call count for the bad input is zero.

### Tests for User Story 2

- [X] T017 [US2] Add failing tests in `src/conformance.zig` for the refusal rows in `contracts/quic-http3.md`: other QUIC version, unknown connection id, send budget before the handshake, handshake that does not authenticate, ALPN other than `h3`, 0-RTT datagram, source address change, idle timeout, `:scheme` missing or not `https`, dynamic QPACK use, field section one byte over `max_head_len`, body one byte over `max_body_len`, `content-length` disagreeing with DATA, a second control stream, and a push stream. Include one accepted field section of exactly `max_head_len`. A second well-formed connection still receives its body. Confirm the tests fail before T018.

### Implementation for User Story 2

- [X] T018 [US2] Enforce packet refusal in `src/quic.zig`. An unknown destination connection id is dropped with no reply. A version other than `0x00000001` gets a Version Negotiation packet only while `data-model.md` `QuicConn.Amplification` still has budget. A source address that differs from `data-model.md` `QuicConn.Path` closes the connection. `data-model.md` `QuicConn.Idle deadline` discards an unfinished handshake or request and does not parse a later datagram as that request.
- [X] T019 [US2] Enforce handshake refusal in `src/quic_tls.zig`. A handshake that does not authenticate frees the slot and does not call the handler. ALPN other than `h3` closes the connection. A 0-RTT datagram is discarded and does not change `data-model.md` `QuicConn.Streams`.
- [X] T020 [US2] Enforce HTTP/3 refusal in `src/h3.zig` for the `data-model.md` Header block checks: dynamic table reference or capacity change, Huffman or literal that does not decode, missing `:method` / `:path` / `:scheme`, `:scheme` other than `https`, section larger than `max_head_len` (the exact limit stays valid), and `content-length` that disagrees with DATA. A second control stream or a push stream closes the connection. One byte over `max_body_len` does not call the handler. A 33rd response header still fails with `error.TooManyHeaders` and closes the connection. Other connections keep the responses they already formed.

**Checkpoint**: The refusal tests pass. User Story 1 and the HTTP/1.1 suite still pass.

---

## Phase 5: User Story 4 - TCP stays unchanged (Priority: P1)

**Goal**: HTTP/3 compiled in and left off does not change HTTP/1.1 or cleartext HTTP/2. With HTTP/3 on, a TCP request to the same port is still HTTP/1.1 and creates no QUIC connection.

**Independent Test**: The existing HTTP/1.1 and cleartext HTTP/2 tests pass with the feature left off. One new test enables HTTP/3 and still receives `HTTP/1.1 200` on TCP.

### Tests for User Story 4

- [X] T021 [US4] Add failing tests in `src/conformance.zig` for spec scenarios 1–3: HTTP/1.1 acceptance still returns HTTP/1.1 with HTTP/3 left off; with HTTP/3 enabled, a TCP request to the same port is HTTP/1.1 and no `QuicConn` is created; cleartext HTTP/2 prior knowledge on that TCP port still returns `Hello, World!` when the bytes are not a UDP datagram. Confirm they fail before T022 only if the current tree does not already pass them.

### Implementation for User Story 4

- [X] T022 [US4] Keep `src/conn.zig` `processBuffer` free of QUIC branches and keep every QUIC field off TCP `ConnMeta`, per `data-model.md` "What is not stored" (no Retry token, no 0-RTT application data, no extra verified path, no QPACK dynamic table, no TCP TLS session, no public client object). In `src/io_linux.zig`, `src/io_macos.zig`, and `src/io_poll.zig`, a warm TCP read must not call `src/quic.zig` or `src/h3.zig` when `data-model.md` `Limits.http3` is false, and a TCP accept must not allocate a `QuicConn` when it is true.

**Checkpoint**: HTTP/1.1 and cleartext HTTP/2 conformance pass. A TCP client on an HTTP/3-enabled port still receives HTTP/1.1.

---

## Phase 6: User Story 3 - Several streams and loss (Priority: P2)

**Goal**: Three well-formed streams each get one handler call and a matching body. A cancel skips the handler. Streams above the concurrent maximum are refused. A lossy pipe delivers each accepted body once, in order.

**Independent Test**: Send three retrievals with distinct targets on one connection and match each body. Reset one stream before the handler. Open one stream past `max_concurrent_streams`. Run the same three retrievals through the lossy pipe.

### Tests for User Story 3

- [X] T023 [US3] Add failing tests in `src/conformance.zig` for spec scenarios 1–4: three streams with distinct targets match across 100 batches; `RESET_STREAM` or `STOP_SENDING` before the handler skips that stream and the others finish; a stream past `max_concurrent_streams` is refused and accepted streams finish; the in-process lossy pipe (drop, reorder, duplicate) delivers each accepted body once, in order. Confirm they fail before T024.

### Implementation for User Story 3

- [X] T024 [US3] Schedule request streams in `src/h3.zig` on `data-model.md` `QuicConn.Streams`. Grant `data-model.md` `Request stream.Body window` only for the stream selected to run; hold the others. Assemble `data-model.md` `Request stream.Body` in the worker body buffer up to `max_body_len`. `data-model.md` `Request stream.Cancel` before the handler skips the handler and drops that stream's arena bytes. A stream beyond `Limits.max_concurrent_streams` is refused and does not fail streams already under the maximum. One handler call at a time per connection.
- [X] T025 [US3] Implement NewReno recovery in `src/quic.zig` on `data-model.md` `QuicConn.Recovery` (bytes in flight, congestion window, RTT, loss time, PTO) using the RFC 9002 initial window and probe timeout. The lossy pipe in `src/quic.zig` may drop, reorder, and duplicate datagrams. Do not add CUBIC, `recvmmsg`, or GRO.

**Checkpoint**: Three multiplexed retrievals match across 100 batches. The lossy pipe delivers each accepted body once.

---

## Phase 7: User Story 5 - HTTP/3 measurement (Priority: P3)

**Goal**: A separate command prints an HTTP/3 measurement and does not call it a speed claim. The default ranking command stays the four HTTP/1.1 workloads and does not open UDP.

**Independent Test**: A pure report function names both HTTP/3 workloads, requests per second, p50, p99, machine class, and the command, and does not contain "fastest" or "lead". Default `zig build rank` does not mention HTTP/3.

### Tests for User Story 5

- [X] T026 [US5] Add a failing test in `src/conformance.zig` for a pure report function that prints `h3-plaintext-keepalive` and `h3-plaintext-multiplex`, requests per second, the 50th and 99th percentile latency, machine class, and the command line `zig build rank -- --protocol h3`. The text must not contain `fastest` or `lead`. Confirm the test fails before T027.

### Implementation for User Story 5

- [X] T027 [US5] Add `--protocol h3` to `src/rank.zig` per `contracts/measurement.md`. Default `zig build rank` stays the four HTTP/1.1 workloads, does not bind UDP, and does not add an HTTP/3 row. The HTTP/3 path uses `src/fixtures/http3_cert.pem` and `src/fixtures/http3_key.pem`, prints the report from T026, and is not a speed claim. Load is 64 connections, 1 second warmup, and 3 seconds measured unless overridden. A sample counts only when `:status` is 200 and the body is `Hello, World!`. The measurement client is `src/h3_test_client.zig`, not a documented public client.

**Checkpoint**: The report test passes. Default ranking source still has no HTTP/3 branch.

---

## Phase 8: Polish & Cross-Cutting Concerns

**Purpose**: Docs and the quickstart gate after the stories are green

- [X] T028 [P] Update the protocol sentence in `README.md` so HTTP/3 is described as served only when the operator turns it on, the default listener stays TCP, and `zig build rank -- --protocol h3` is named as a measurement with no lead claim. Keep the links to `specs/005-tcp-tls/spec.md`, `specs/006-client-api/spec.md`, and `specs/007-quic-extensions/spec.md`.
- [X] T029 Run `zig build test` and tick quickstart step 1 in `specs/004-http3-quic/quickstart.md` only for what that run actually covered. Leave the Linux `zig build rank` non-regression (step 3) as an operator step on the ranking platform. Step 2 is the optional `curl --http3` check. Step 4 is the measurement from T027 and must not be described as a speed claim.

---

## Dependencies & Execution Order

### Phase Dependencies

- **Setup (Phase 1)**: No dependencies
- **Foundational (Phase 2)**: Depends on T001. Blocks every user story
- **User Stories (Phase 3+)**: Depend on Phase 2. Ship in this order: US1 → US2 → US4 → US3 → US5
- **Polish**: Depends on the user stories that the docs describe

### User Story Dependencies

- **User Story 1 (P1)**: Starts after Phase 2. No dependency on later stories. Later stories use the handshake and the UDP fd this story creates
- **User Story 2 (P1)**: Starts after T016. Uses the same handshake and HTTP/3 decoder
- **User Story 4 (P1)**: Starts after T016. The existing HTTP/1.1 and cleartext HTTP/2 suites are the regression check. It does not need the refusal rows from User Story 2
- **User Story 3 (P2)**: Starts after User Story 1. Loss recovery in T025 is what makes the lossy pipe pass. Flow control in T024 is what bounds a body
- **User Story 5 (P3)**: Starts after User Story 1 for the one-stream workload and after User Story 3 for the multiplexed workload

### Within Each User Story

- Tests are written and fail before that story's implementation tasks
- The handshake and one retrieval (US1) exist before refusals, TCP regression, multiplexing, and the measurement extend them
- `src/conn.zig` `processBuffer` is not the place those extensions go

### Parallel Opportunities

- T002, T003, T004, T005, and T006 can run together after T001 (different files)
- T007 (`src/qpack.zig`), T008 (`src/quic_tls.zig`), and T009 (`src/quic.zig`) can run together after their tests exist
- T010 waits on T009, same file
- T018 and T019 can run together after T017 (`src/quic.zig` vs `src/quic_tls.zig`); T020 waits on both and edits `src/h3.zig`
- T024 and T025 can run together after T023 (`src/h3.zig` vs `src/quic.zig`)
- T028 can run beside the quickstart check once the behavior it describes is true
- Story test tasks all edit `src/conformance.zig`, so they stay sequential

---

## Parallel Example: Foundational

```bash
# After T001, different files:
Task: "T002 Add Version.http_3 in src/parse.zig"
Task: "T003 Add Limits.http3 and PEM fields in src/conn.zig"
Task: "T004 Add the P-256 fixture under src/fixtures/"
Task: "T005 Failing QPACK tests in src/qpack.zig"
Task: "T006 Failing RFC 9001 initial-packet tests in src/quic_tls.zig"

# After those tests exist, different files:
Task: "T007 Implement QPACK in src/qpack.zig"
Task: "T008 Implement initial-packet protection in src/quic_tls.zig"
Task: "T009 Implement the packet codec in src/quic.zig"
```

---

## Implementation Strategy

### MVP First (User Story 1 Only)

1. Complete Phase 1 and Phase 2
2. Complete Phase 3 (T011 through T016)
3. Stop and run the one-retrieval test and the `http3 = false` test

### Incremental Delivery

1. Setup + foundational → codec, fixture, and packet headers; listener still TCP only
2. User Story 1 → one handshake and one retrieval
3. User Story 2 → bad handshakes and bad HTTP/3 do not call the handler
4. User Story 4 → TCP HTTP/1.1 and cleartext HTTP/2 stay correct with the feature off and on
5. User Story 3 → three streams, cancel, max streams, lossy pipe
6. User Story 5 → measurement report, default ranking untouched
7. Polish → README and quickstart

### Parallel Team Strategy

1. One pass through Setup and Foundational
2. After that, QPACK, the handshake, and the packet codec are in different files
3. User-story tests share `src/conformance.zig`, so the story order above stays sequential even when `src/quic.zig` and `src/h3.zig` could otherwise move together

---

## Notes

- `[P]` tasks touch different files and do not wait on each other
- `[USn]` maps the task to a user story in `spec.md`. US4 is a P1 story and lands before US3
- Field rules are cited as `data-model.md` `Entity.field`. Do not copy those rules into new prose unless a task narrows one
- Confirm a new test fails, then implement until `zig build test` passes
- Path migration, early data delivered to the handler, WebTransport, TCP TLS, and a public client API are out of scope. They are specified in `specs/007-quic-extensions/`, `specs/005-tcp-tls/`, and `specs/006-client-api/`
