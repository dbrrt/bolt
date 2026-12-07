---
description: "Task list for cleartext HTTP/2 server implementation"
---

# Tasks: Cleartext HTTP/2 Server

**Input**: Design documents from `/specs/003-http2-server/`

**Prerequisites**: plan.md, spec.md, research.md, data-model.md, contracts/, quickstart.md

**Tests**: Required. Constitution principle IV and `contracts/framing.md` say every new protocol behavior lands with a `zig build test` case that fails before the implementation and passes after it. Tests live in the Zig sources (`src/hpack.zig`, `src/conformance.zig`), not a separate `tests/` tree. `curl` stays a manual check in `quickstart.md`.

**Organization**: Tasks are grouped by user story so each story can be implemented and tested as its own increment.

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no dependency on an incomplete task)
- **[Story]**: User story label (`[US1]` … `[US6]`). Setup, foundational, and polish tasks have no story label
- Every task names a file path

## Path Conventions

- Library sources: `src/` at the repository root
- HTTP/2 acceptance tests: `src/conformance.zig`
- HPACK unit tests: `src/hpack.zig`
- Worker dispatch: `src/server.zig` (`readAndProcessConn`, used by `src/io_poll.zig` and `src/io_macos.zig`) and the first-read path in `src/io_linux.zig`
- `src/conn.zig` `processBuffer` stays the HTTP/1.1 loop. No HTTP/2 branch there

---

## Phase 1: Setup

**Purpose**: Give the new modules a place in the existing Zig library

- [X] T001 Add compiling `src/hpack.zig` and `src/h2.zig` modules and reference both from `src/root.zig`, including the root `test` block. Do not add a second public handler type. `build.zig.zon` stays `0.0.0`.

---

## Phase 2: Foundational (Blocking Prerequisites)

**Purpose**: Shared types and the header codec. No connection is served as HTTP/2 until User Story 1.

**⚠️ CRITICAL**: No user story work begins until this phase is complete

- [X] T002 [P] Add `http_2` to `Version` in `src/parse.zig` per `contracts/handler-mapping.md`. Fix every exhaustive `switch` on `Version` under `src/` so `zig build test` compiles. Do not add `Limits.max_concurrent_streams` in this task.
- [X] T003 [P] Add `max_concurrent_streams: u32 = 128` to `Limits` in `src/conn.zig` per `contracts/handler-mapping.md`. Existing `Limits` literals stay valid. This value is the capacity of `data-model.md` `H2Conn.Stream table`.
- [X] T004 Define `H2Conn` and `Stream` in `src/h2.zig` after T003. `H2Conn` lives on a per-worker freelist and is not stored in `ConnMeta`. Allocate `data-model.md` `H2Conn.Socket`, `H2Conn.Read buffer`, `H2Conn.Preface`, `H2Conn.Peer and local settings`, `H2Conn.HPACK decode state`, `H2Conn.Header arena`, `H2Conn.Stream table`, `H2Conn.Connection send and receive windows`, `H2Conn.Goaway`, `H2Conn.Idle deadline`, `Stream.Id`, `Stream.State`, `Stream.Header block`, `Stream.Body window`, `Stream.Body length`, and `Stream.Reset`. Include the RFC 9113 error codes used later for `GOAWAY` and `RST_STREAM` (`PROTOCOL_ERROR`, `FRAME_SIZE_ERROR`, `COMPRESSION_ERROR`, `FLOW_CONTROL_ERROR`, `REFUSED_STREAM`, `ENHANCE_YOUR_CALM`, `CANCEL`).
- [X] T005 [P] Write failing HPACK tests in `src/hpack.zig` for a static-table index, a Huffman literal, a dynamic-table insert, eviction at the 4,096-byte table, and an index that does not exist. Run `zig build test` and confirm these tests fail.
- [X] T006 Implement the RFC 7541 static table, Huffman decode and encode, and a 4,096-byte dynamic table in `src/hpack.zig` so T005 passes. The table is `data-model.md` `H2Conn.HPACK decode state`. No C library.

**Checkpoint**: `zig build test` is green, including the new HPACK tests. The listener still serves only HTTP/1.1.

---

## Phase 3: User Story 1 - One cleartext HTTP/2 request (Priority: P1) 🎯 MVP

**Goal**: A client that sends the connection preface and one well-formed retrieval runs the existing handler once and receives that status and body. A second stream on the same connection does not see leftover bytes.

**Independent Test**: Drive one preface plus one `GET` of a fixed short body through `h2.serveBuffer` in `src/h2.zig` over `transport.BufferTransport`. The handler runs once. The response body is the handler body. Repeat on a second stream of the same buffer.

### Tests for User Story 1

- [X] T007 [US1] Add failing tests in `src/conformance.zig` that call `h2.serveBuffer` for spec scenarios 1–4: one retrieval returns the handler body on that stream; `:method`, `:path`, and `:authority` arrive as method, target, and `header("host")`; the response has no `connection` or `transfer-encoding` header the handler did not set; a second stream on the same connection matches its own request. Include one loopback test that binds `127.0.0.1` with `Server` and sends a full preface in one write. Confirm the buffer tests fail before T008.

### Implementation for User Story 1

- [X] T008 [US1] Implement preface handling and the opening `SETTINGS` exchange in `src/h2.zig` (`h2.serveBuffer`). Consume `data-model.md` `H2Conn.Preface` once. Read frames through `data-model.md` `H2Conn.Read buffer`. Apply `data-model.md` `H2Conn.Peer and local settings` from the settings table in `plan.md`. The first client frame must be `SETTINGS`. Send the server `SETTINGS` before the first response. A header block may span `CONTINUATION` frames.
- [X] T009 [US1] Decode one header block with `src/hpack.zig` into the handler request in `src/h2.zig`. Store blocked header bytes in `data-model.md` `H2Conn.Header arena` and `data-model.md` `Stream.Header block`. Map `data-model.md` `Handler call.method`, `Handler call.target`, `Handler call.version` (`http_2`), `Handler call.headers` (ordinary headers plus `host` from `:authority`), and `Handler call.keep_alive`. Do not copy pseudo-headers into `headers`. `data-model.md` `Handler call.body` is empty when `END_STREAM` arrives on `HEADERS`.
- [X] T010 [US1] After the handler returns, write `:status`, header pairs, and `DATA` from `resp` in `src/h2.zig`. Strip `connection`, `transfer-encoding`, and `keep-alive`. Split `DATA` at 16,384 bytes. Move `data-model.md` `Stream.State` to `closed` when the response finishes. A second sequential stream on the same connection must not observe the first request's slices. `resp.close` sets `data-model.md` `H2Conn.Goaway`, flushes the response, then closes.
- [X] T011 [US1] Apply the HTTP/1.1 method policy in `src/h2.zig`. `GET`, `HEAD`, and `POST` reach the handler. `PUT`, `DELETE`, `OPTIONS`, and `PATCH` reach it only when `Limits.allow_extended_methods` is true. Any other method whose header block was valid gets a 405 on that stream and the connection stays up, per `data-model.md` `Header block.Method outside the allowed set`.
- [X] T012 [US1] Classify the first readable bytes with `transport.detectProtocolPreface` in `src/server.zig` and on the first-read path in `src/io_linux.zig`, before `processBuffer`. A full `.http_2_preface` moves `data-model.md` `H2Conn.Socket` onto the `H2Conn` freelist and runs `h2` until the connection closes. `.http_1_x` stays on the existing slab and is not classified again. Returning an `H2Conn` to the freelist empties `data-model.md` `H2Conn.HPACK decode state`. Do not add a protocol branch inside `src/conn.zig` `processBuffer`. `.incomplete` and `.tls_client_hello` must not be parsed as HTTP/1.1; User Story 2 replaces the temporary close of `.incomplete` with a holding slot.

**Checkpoint**: T007 is green, including the loopback retrieval. `moon run dev` plus `curl --http2-prior-knowledge http://127.0.0.1:8080/plaintext` returns `Hello, World!`.

---

## Phase 4: User Story 2 - HTTP/1.1 on the same listener stays put (Priority: P1)

**Goal**: HTTP/1.1 clients still get HTTP/1.1. A TLS client hello is refused. A preface that never completes closes at the idle limit and is never parsed as a request.

**Independent Test**: The existing HTTP/1.1 tests in `src/conformance.zig` still pass. A separate test sends a TLS client hello and a truncated preface and sees each connection closed with no handler call.

### Tests for User Story 2

- [X] T013 [US2] Add failing tests in `src/conformance.zig` for spec scenarios 1–4: the existing HTTP/1.1 acceptance path still returns HTTP/1.1 and does not emit HTTP/2 frames; a TLS client hello closes with no handler call; a preface prefix that diverges closes; a preface still incomplete at `idle_timeout_ms` closes and is not parsed as a request. Keep the existing Wave 10 test that feeds `h2_connection_preface` to `processBuffer` and expects a close with an empty write.

### Implementation for User Story 2

- [X] T014 [P] [US2] Add an unclassified holding slot in `src/server.zig`, used by `src/io_poll.zig`, `src/io_macos.zig`, and `src/io_linux.zig`. `.incomplete` stays there until the preface is decided. `.tls_client_hello` and a divergent prefix close the socket and do not call the handler. Enforce `data-model.md` `H2Conn.Idle deadline` on a live HTTP/2 connection and the same `Limits.idle_timeout_ms` on the holding slot, measured from the last byte read or written. This replaces the temporary `.incomplete` close from T012.
- [X] T015 [P] [US2] Keep `src/conn.zig` `processBuffer` free of HTTP/2 branches and keep every HTTP/2 field off `ConnMeta`, per `data-model.md` "What is not stored". A warm HTTP/1.1 request must not call `src/h2.zig` or `src/hpack.zig`. The Wave 10 preface-through-`processBuffer` test stays a rejection.

**Checkpoint**: HTTP/1.1 conformance passes. TLS and a stalled partial preface close. A full preface still serves User Story 1.

---

## Phase 5: User Story 3 - Reject illegal HTTP/2 framing (Priority: P1)

**Goal**: A forbidden frame, header block, or stream identifier refuses that stream or the connection, does not call the handler for the bad request, and does not change any other connection.

**Independent Test**: Each malformed case in `contracts/framing.md` runs on its own connection. The handler does not run for that request. The peer receives the named stream or connection error.

### Tests for User Story 3

- [X] T016 [US3] Add failing tests in `src/conformance.zig` for the rows in `contracts/framing.md`: frame longer than 16,384, `SETTINGS` ACK with a payload, `PING` not 8 bytes, `WINDOW_UPDATE` not 4 bytes, pad longer than the payload, even stream id, `DATA` or `HEADERS` on stream 0, stream id not increasing, bad HPACK, missing `:method` / `:path` / `:scheme`, `:scheme` other than `http`, `:protocol`, uppercase field name, `connection` or `transfer-encoding`, decoded header size 8,192 accepted and 8,193 refused, `PUSH_PROMISE`, unknown frame type ignored, `PRIORITY` ignored, a frame inserted before `END_HEADERS`, and a second connection left intact when the first is malformed. Confirm they fail before T017.

### Implementation for User Story 3

- [X] T017 [US3] Send connection errors from `src/h2.zig` as `GOAWAY` plus close, with no handler call for the bad request. Set `data-model.md` `H2Conn.Goaway`. Cover `FRAME_SIZE_ERROR`, connection `PROTOCOL_ERROR` (including `PUSH_PROMISE`, which this server never sends), and `COMPRESSION_ERROR` for `data-model.md` `Header block.HPACK does not decode`. A failed decode must not commit `data-model.md` `H2Conn.HPACK decode state`.
- [X] T018 [US3] Send stream errors from `src/h2.zig` for `data-model.md` `Header block.Missing :method, :path, or :scheme`, `data-model.md` `Header block.:scheme is not http`, `data-model.md` `Header block.Duplicate pseudo-header`, `data-model.md` `Header block.Pseudo-header after an ordinary header`, `data-model.md` `Header block.connection, transfer-encoding, or keep-alive present`, `data-model.md` `Header block.te present and not exactly trailers`, `data-model.md` `Header block.:path empty, or not origin-form and not *`, `data-model.md` `Header block.Decoded size over max_head_len` (the exact limit stays valid), and `data-model.md` `Header block.Arena cannot hold the block` (`ENHANCE_YOUR_CALM`). Also refuse `:protocol` and an uppercase field name per `contracts/framing.md`. Other connections keep the responses they already formed.
- [X] T019 [US3] In `src/h2.zig`, ignore unknown frame types and parse-and-discard `PRIORITY`. Answer `PING` with an ACK of the same 8 bytes. Treat a peer `MAX_FRAME_SIZE` below 16,384 as fatal on `data-model.md` `H2Conn.Peer and local settings`. Do not treat settings as active before the acknowledgement. Do not raise the local receive size above 16,384.
- [X] T020 [US3] Count request `DATA` into `data-model.md` `Stream.Body length` in `src/h2.zig`. One byte over `max_body_len` is a stream error and does not call the handler. Do not deliver the extra bytes.

**Checkpoint**: The malformed-framing tests pass. User Story 1 and the HTTP/1.1 suite still pass.

---

## Phase 6: User Story 4 - Several streams on one connection (Priority: P2)

**Goal**: Several well-formed streams each get one handler call and a response on their own stream. The server runs the handler one call at a time and does not store an unbounded amount of request body.

**Independent Test**: Start three retrievals with distinct targets on one connection before reading, then match each body to its target. Repeat that batch 100 times with zero mismatches.

### Tests for User Story 4

- [X] T021 [US4] Add failing tests in `src/conformance.zig` for spec scenarios 1–4: three concurrent streams with distinct targets match their bodies across 100 batches; `DATA` beyond granted credit is `FLOW_CONTROL_ERROR`; `RST_STREAM` before the handler skips the handler and other streams still finish; a stream past `max_concurrent_streams` is refused and streams already accepted still finish. Also cover a `WINDOW_UPDATE` of increment 0 and an increment that would pass 2^31 − 1.

### Implementation for User Story 4

- [X] T022 [US4] Schedule streams in `src/h2.zig` on `data-model.md` `H2Conn.Stream table`. Enforce `data-model.md` `Stream.Id`: client ids are odd, greater than the last accepted client id, and stream 0 is the connection. Run the handler once per well-formed stream, one call at a time on the connection. A stream beyond `Limits.max_concurrent_streams` gets `REFUSED_STREAM` and does not fail streams already under the maximum.
- [X] T023 [US4] Implement flow control in `src/h2.zig` for `data-model.md` `Flow-control credit.Connection receive window`, `Flow-control credit.Unselected stream window`, `Flow-control credit.Selected stream window`, and `Flow-control credit.Bytes accepted`, using `data-model.md` `H2Conn.Connection send and receive windows` and `data-model.md` `Stream.Body window`. After local `SETTINGS`, raise the connection receive window to `max_body_len`. Leave an unselected stream at the protocol default and send it no stream `WINDOW_UPDATE`. Raise the selected stream so the unread remainder, at most `max_body_len`, can arrive. Increment 0 is a stream error on a stream and a connection error on stream 0. An increment past 2^31 − 1, or `DATA` past granted credit, is `FLOW_CONTROL_ERROR`.
- [X] T024 [US4] Honor `data-model.md` `Stream.Reset`: a peer `RST_STREAM` before the handler moves the stream to `closed` with no handler call and drops that stream's arena bytes. `RST_STREAM` after the handler has started abandons the response write and frees the slot. A peer `GOAWAY` sets `data-model.md` `H2Conn.Goaway`, finishes streams at or below the last id, and refuses higher ids.

**Checkpoint**: Three multiplexed retrievals match across 100 batches. A cancelled stream does not run the handler.

---

## Phase 7: User Story 5 - Deliver a submitted body (Priority: P2)

**Goal**: A submission at or under the body limit is exactly the bytes the handler sees. A length that disagrees with the bytes sent is refused. A header-only retrieval sends no body.

**Independent Test**: Submit a known body under the limit and compare handler bytes. Submit one byte over the limit, or a `content-length` that disagrees with `DATA`, and confirm the handler does not see a successful body.

### Tests for User Story 5

- [X] T025 [US5] Add failing tests in `src/conformance.zig` for spec scenarios 1–3: a `POST` at `max_body_len` delivers those exact bytes; a `content-length` that disagrees with `DATA` does not call the handler; `HEAD` sends `content-length` and no `DATA`. Also cover trailing `HEADERS` consumed after the body, and a handler that sets chunked output seeing `DATA` frames of the decoded bytes with no `transfer-encoding`.

### Implementation for User Story 5

- [X] T026 [US5] Assemble a selected stream's body into the worker body buffer in `src/h2.zig` and pass it as `data-model.md` `Handler call.body`. Compare `data-model.md` `Stream.Body length` with `content-length` when that header is present; a mismatch is a stream `PROTOCOL_ERROR` and the handler does not run. Do not generate `100-continue`.
- [X] T027 [US5] Finish response mapping in `src/h2.zig` per `contracts/handler-mapping.md`. `HEAD` writes `content-length` and no `DATA`. `setChunkedChunks` is written as `DATA` of the decoded bytes. Trailing header blocks are consumed and are not a new request and not handler-visible fields. A 33rd response header still fails with `error.TooManyHeaders`, then `GOAWAY` and close. Discard trailer fields rather than storing them.

**Checkpoint**: A submitted body matches, a mismatched length is refused, and `HEAD` sends no payload.

---

## Phase 8: User Story 6 - HTTP/1.1 did not slow down (Priority: P3)

**Goal**: The default ranking command stays the four HTTP/1.1 workloads. A separate command prints an HTTP/2 measurement and does not call it a speed claim.

**Independent Test**: A pure report function names both HTTP/2 workloads, requests per second, p50, p99, machine class, and the command, and does not contain "fastest" or "lead". Default `zig build rank` does not open HTTP/2 connections.

### Tests for User Story 6

- [X] T028 [US6] Add a failing test in `src/conformance.zig` for a pure report function that prints `h2-plaintext-keepalive` and `h2-plaintext-multiplex`, requests per second, the 50th and 99th percentile latency, machine class, and the command line `zig build rank -- --protocol h2`. The text must not contain `fastest` or `lead`. Confirm the test fails before T029.

### Implementation for User Story 6

- [X] T029 [US6] Add `--protocol h2` to `src/rank.zig` per `contracts/measurement.md`. Default `zig build rank` stays the four HTTP/1.1 workloads and must not open an HTTP/2 connection or add a comparison member. The HTTP/2 path prints the report from T028 for this library only: 64 connections, 1 second warmup, and 3 seconds measured, unless the operator overrides them. A sample counts only when `:status` is 200 and the body is `Hello, World!`. The client used for this measurement is not a documented public client API.

**Checkpoint**: The report test passes. Default ranking source still has no HTTP/2 branch.

---

## Phase 9: Polish & Cross-Cutting Concerns

**Purpose**: Docs and the quickstart gate after the stories are green

- [X] T030 [P] Update the protocol sentence in `README.md` so cleartext prior-knowledge HTTP/2 is served on the existing listener, HTTP/1.1 is unchanged, TLS on that port is refused, and `zig build rank -- --protocol h2` is named as a measurement with no lead claim. Keep the link to `specs/004-http3-quic/spec.md`.
- [X] T031 Run `zig build test` and tick quickstart steps 1 and 2 in `specs/003-http2-server/quickstart.md` only for what that run actually covered. Leave the Linux `zig build rank` non-regression (step 3) as an operator step on the ranking platform. Step 4 is the measurement from T029 and must not be described as a speed claim.

---

## Dependencies & Execution Order

### Phase Dependencies

- **Setup (Phase 1)**: No dependencies
- **Foundational (Phase 2)**: Depends on T001. Blocks every user story
- **User Stories (Phase 3+)**: Depend on Phase 2. Ship in order: US1 → US2 → US3 → US4 → US5 → US6
- **Polish**: Depends on the user stories that the docs describe

### User Story Dependencies

- **User Story 1 (P1)**: Starts after Phase 2. No dependency on later stories. Later stories call the connection loop this story creates
- **User Story 2 (P1)**: Starts after T012. The existing HTTP/1.1 suite is the regression check. The new TLS and idle tests need the classifier from T012
- **User Story 3 (P1)**: Starts after User Story 1. Uses the same `h2.serveBuffer` loop. Does not require multiplexing
- **User Story 4 (P2)**: Starts after User Story 1. Flow control in T023 is what lets User Story 5 deliver a body of `max_body_len`
- **User Story 5 (P2)**: Starts after T020 and T023
- **User Story 6 (P3)**: Starts after User Story 1 for the one-stream workload and after User Story 4 for the multiplexed workload

### Within Each User Story

- Tests are written and fail before that story's implementation tasks
- The connection loop (US1) exists before framing errors, multiplexing, and bodies extend it
- `src/conn.zig` `processBuffer` is not the place those extensions go

### Parallel Opportunities

- T002, T003, and T005 can run together after T001 (different files)
- T004 waits on T003, then can run beside T006 ( `src/h2.zig` vs `src/hpack.zig` )
- T014 and T015 can run together after T013
- T030 can run beside the quickstart check once the behavior it describes is true
- Story test tasks all edit `src/conformance.zig`, so they stay sequential

---

## Parallel Example: Foundational

```bash
# After T001, different files:
Task: "T002 Add Version.http_2 in src/parse.zig"
Task: "T003 Add Limits.max_concurrent_streams in src/conn.zig"
Task: "T005 Failing HPACK tests in src/hpack.zig"

# After T003 and T005, different files:
Task: "T004 Define H2Conn and Stream in src/h2.zig"
Task: "T006 Implement the HPACK codec in src/hpack.zig"
```

---

## Implementation Strategy

### MVP First (User Story 1 Only)

1. Complete Phase 1 and Phase 2
2. Complete Phase 3 (T007 through T012)
3. Stop and run the User Story 1 buffer tests and the loopback retrieval

### Incremental Delivery

1. Setup + foundational → codec and types, listener behavior unchanged
2. User Story 1 → one prior-knowledge retrieval and a second stream
3. User Story 2 → HTTP/1.1, TLS, and idle preface stay correct (same priority as US1; land this before calling the wave done)
4. User Story 3 → malformed framing refuses the right stream or connection
5. User Story 4 → three streams, flow control, cancel, max streams
6. User Story 5 → submitted body, `HEAD`, trailers
7. User Story 6 → measurement report, default ranking untouched
8. Polish → README and quickstart

### Parallel Team Strategy

1. One pass through Setup and Foundational
2. After that, HPACK work is already done. User stories share `src/h2.zig` and `src/conformance.zig`, so they stay in the order above rather than splitting by file

---

## Notes

- `[P]` tasks touch different files and do not wait on each other
- `[USn]` maps the task to a user story in `spec.md`
- Field rules are cited as `data-model.md` `Entity.field`. Do not copy those rules into new prose unless a task narrows one
- Confirm a new test fails, then implement until `zig build test` passes
- `src/transport.zig` already classifies the preface and codecs the 9-byte frame header. Extend it only if a task above names it
- HTTP/3, TLS, `Upgrade: h2c`, server push, and a public client API are out of scope
