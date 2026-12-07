---
description: "Task list for unary gRPC on HTTP/2 and HTTP/3"
---

# Tasks: gRPC Unary Calls

**Input**: Design documents from `/specs/008-grpc/`

**Prerequisites**: plan.md, spec.md, research.md, data-model.md, contracts/grpc.md, quickstart.md

**Tests**: Required. Constitution principle IV and `contracts/grpc.md` say the unary call and the refusal rows land in `zig build test` and fail before the codec. Tests live in `src/grpc.zig`, `src/conformance.zig`, and `src/h3.zig`, not a separate `tests/` tree. No `zig build rank` row.

**Organization**: Tasks are grouped by user story so each story can be implemented and tested as its own increment.

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no dependency on an incomplete task)
- **[Story]**: User story label (`[US1]`, `[US2]`, `[US3]`). Setup, foundational, and polish tasks have no story label
- Every task names a file path

## Path Conventions

- Library sources: `src/` at the repository root
- Codec: `src/grpc.zig`
- HTTP/2: `src/h2.zig`
- HTTP/3: `src/h3.zig`
- `src/conn.zig` `processBuffer` stays the HTTP/1.1 loop. No gRPC branch there
- `Limits.grpc` defaults false. UDP stays under `Limits.http3`

---

## Phase 1: Setup

**Purpose**: Give the codec a place in the existing Zig library

- [X] T001 Add `src/grpc.zig` and reference it from the test block in `src/root.zig`. Do not export a gRPC client and do not add a second handler type.

---

## Phase 2: Foundational (Blocking Prerequisites)

**Purpose**: The flag and the pure codec. No listener decodes a gRPC message until User Story 1.

**⚠️ CRITICAL**: No user story work begins until this phase is complete

- [X] T002 Add `grpc: bool = false` to `Limits` in `src/conn.zig` for `data-model.md` `Limits.grpc`. Add `requestBodyCap` so a gRPC payload of `max_body_len` plus the five-byte prefix fits in the connection buffer. Existing `Limits` literals stay valid. Do not read `content-type` in `processBuffer`.
- [X] T003 Implement `src/grpc.zig`: `isContentType`, `isCallPath` for `data-model.md` `Call.Path` (and `Call.Service` / `Call.Method`), `requestsTrailers`, `decode`, and `writePrefix` for `data-model.md` `Message prefix` (offset 0 flag, offsets 1..4 length, offset 5 payload). `decode` returns the payload or gRPC status 8 or 13. A declared length above `max_body_len` is 8. A compressed flag, a short buffer, a length mismatch, and a second prefix are 13. Name `data-model.md` `Call.Trailer status` (`grpc-status`) and `data-model.md` `Call.Trailer message` (`grpc-message`). No allocation.

**Checkpoint**: `zig build test` compiles. HTTP/1.1, HTTP/2, and HTTP/3 behavior is unchanged because nothing calls the codec yet.

---

## Phase 3: User Story 1 - One gRPC call on HTTP/2 (Priority: P1) 🎯 MVP

**Goal**: With gRPC on, one unary cleartext HTTP/2 call runs the existing handler once. The handler sees the message bytes, not the length prefix. The client receives those bytes as one uncompressed message and a status in the trailers. With gRPC off, the same bytes stay an ordinary HTTP/2 request.

**Independent Test**: Drive one preface plus one `POST /Echo/Once` through `h2.serveBuffer` with `Limits.grpc = true`. The handler runs once. The response DATA is the five-byte prefix plus the handler body, then a HEADERS frame carrying `grpc-status: 0`.

### Tests for User Story 1

- [X] T004 [US1] Add failing tests in `src/conformance.zig` for spec scenarios 1–3: one well-formed call returns the handler bytes and trailer status 0; a handler `grpc-status` and `grpc-message` move to the trailer block and the transport status stays 200; with `Limits.grpc` false the handler sees the raw prefix and no trailer is written. Include an empty message (`00 00 00 00 00`) and `application/grpc+proto`.

### Implementation for User Story 1

- [X] T005 [US1] After HTTP/2 headers are complete in `src/h2.zig`, when `Limits.grpc` is true and the request is `POST` to `data-model.md` `Call.Path` with an accepted content type and `te: trailers`, set the stream to a gRPC call. `data-model.md` `Call.Transport` is HTTP/2. Decode with `src/grpc.zig` and pass `data-model.md` `Call.Request message` as `Request.body`. Write transport status 200, `content-type: application/grpc`, one uncompressed prefix plus `data-model.md` `Call.Response message`, then trailers. A handler header `grpc-status` is `data-model.md` `Call.Trailer status` (default `0`). `grpc-message` is `data-model.md` `Call.Trailer message` and is omitted when unset. Do not send the handler's HTTP status. Paths that are not gRPC stay on the existing HTTP/2 response path. `src/main.zig` accepts `--grpc` and sets `Limits.grpc`.

**Checkpoint**: The HTTP/2 unary tests pass. `zig build rank` is unchanged.

---

## Phase 4: User Story 2 - The same call on HTTP/3 (Priority: P1)

**Goal**: With HTTP/3 and gRPC both on, the same unary call succeeds over HTTP/3. The handler sees the same message bytes and `version = http_3`. With HTTP/3 off, gRPC binds no UDP socket. An HTTP/1.1 request is still HTTP/1.1.

**Independent Test**: `h3.writeReply` with both flags on returns the same payload bytes and trailer status as HTTP/2. `Server.listen` with `grpc = true` and `http3 = false` leaves `udp_fd` at `-1`. `processBuffer` with `grpc = true` still answers HTTP/1.1.

### Tests for User Story 2

- [X] T006 [P] [US2] Add failing tests in `src/h3.zig` for one HTTP/3 unary call, a handler trailer status, gRPC left off, and an ordinary GET while gRPC is on. Add a failing test in `src/conformance.zig` that `grpc = true` does not bind UDP and that an HTTP/1.1 request, including `Content-Type: application/grpc`, stays HTTP/1.1.

### Implementation for User Story 2

- [X] T007 [US2] In `src/h3.zig`, when both flags are on and the request matches the contract, run the handler once with `data-model.md` `Call.Transport` HTTP/3 and `data-model.md` `Call.Request message` as the body. Write HEADERS, DATA (prefix plus `data-model.md` `Call.Response message`), and trailer HEADERS on that stream. Do not require `te`. Ordinary HTTP/3 responses stay one HEADERS plus DATA. `grpc = true` does not bind UDP; `src/server.zig` already keys the socket on `http3`. Size the HTTP/2 body buffer in `src/io_linux.zig`, `src/io_macos.zig`, and `src/io_poll.zig` with `requestBodyCap` so the prefix fits when the flag is on and the size is unchanged when it is off. `src/conn.zig` `processBuffer` still does not call `src/grpc.zig`.

**Checkpoint**: The HTTP/3 unary call matches HTTP/2. HTTP/1.1 still passes with gRPC on. No UDP socket is bound unless HTTP/3 is on.

---

## Phase 5: User Story 3 - Refuse a bad call (Priority: P2)

**Goal**: A compressed flag, a second message, a length mismatch, or a payload one byte over `max_body_len` does not run the handler. A message of exactly `max_body_len` does. A bad path, method, or content type is not a gRPC call. A missing `te: trailers` on HTTP/2 does not run the handler. Another connection's well-formed call still completes.

**Independent Test**: Each refusal row in `contracts/grpc.md` leaves the handler uncalled. A following `h2.serveBuffer` or `h3.writeReply` returns the handler bytes.

### Tests for User Story 3

- [X] T008 [US3] Add failing tests in `src/conformance.zig` and `src/h3.zig` for the refusal rows in `contracts/grpc.md`: compressed flag, second prefix, length mismatch, payload one byte over `max_body_len` (status 8), payload equal to `max_body_len`, a path that is not `/Service/Method`, a non-POST method, a content type that is not accepted, HTTP/2 missing `te: trailers` (handler not called, no `grpc-status`), and a well-formed call after a refusal on another connection.

### Implementation for User Story 3

- [X] T009 [US3] In `src/h2.zig` and `src/h3.zig`, a framing failure after the call is known to be gRPC writes transport status 200 and trailer `grpc-status` 8 or 13 and does not call the handler. Allow the raw body to reach `max_body_len + 5` only for a classified gRPC call so an exact-limit payload is accepted; one byte over that cap is status 8 when the declared length exceeds `max_body_len`, otherwise 13. A missing `te: trailers` on HTTP/2 writes HTTP status 400 with an empty body and does not call the handler. Other connections are separate `serveBuffer` / `writeReply` calls and are not closed by the refusal.

**Checkpoint**: Every refusal row passes on HTTP/2 and HTTP/3. User Story 1 and User Story 2 still pass.

---

## Phase 6: Polish & Cross-Cutting Concerns

**Purpose**: Docs match the behavior. No ranking row.

- [X] T010 Update `README.md` so unary gRPC is described as off unless `--grpc`, on cleartext HTTP/2, and on HTTP/3 when `--http3` is also set. State that `zig build rank` does not turn gRPC on. Link `specs/008-grpc/spec.md`.
- [X] T011 Run `zig build test` and tick the covered rows in `specs/008-grpc/quickstart.md`. Do not add a `zig build rank` protocol and do not describe a sample as a lead.

---

## Dependencies & Execution Order

### Phase Dependencies

- **Setup (Phase 1)**: No dependencies
- **Foundational (Phase 2)**: Depends on Setup. Blocks all user stories
- **User Story 1 (Phase 3)**: Depends on Foundational. No dependency on User Story 2
- **User Story 2 (Phase 4)**: Depends on Foundational and the codec. Uses the same handler contract as User Story 1. HTTP/3 trailers are written only on the gRPC response path
- **User Story 3 (Phase 5)**: Depends on User Story 1 and User Story 2 so the refusal tests have a success path to follow
- **Polish (Phase 6)**: Depends on the stories being complete

### User Story Dependencies

- **User Story 1 (P1)**: First increment. Cleartext HTTP/2 only
- **User Story 2 (P1)**: Same codec on HTTP/3. Does not start waves 005–007
- **User Story 3 (P2)**: Refusal rows on both transports

### Parallel Opportunities

- T006 can be written beside T004 (different files) after the codec exists
- T010 is docs only and can follow the tests

---

## Parallel Example: User Story 2

```bash
# HTTP/3 tests and the HTTP/1.1 / UDP checks touch different files:
Task: "HTTP/3 unary tests in src/h3.zig"
Task: "UDP unbound and HTTP/1.1 unchanged in src/conformance.zig"
```

---

## Implementation Strategy

### MVP First (User Story 1 Only)

1. Complete Phase 1 and Phase 2
2. Complete Phase 3 (cleartext HTTP/2 unary)
3. Stop and run the HTTP/2 tests

### Incremental Delivery

1. Codec and `Limits.grpc = false`
2. HTTP/2 unary call
3. HTTP/3 unary call, without binding UDP on its own
4. Refusal rows
5. README and `zig build test`

---

## Notes

- Ordinary HTTP/3 responses do not gain a trailer. The second HEADERS frame is written only for a call `src/grpc.zig` accepted.
- `src/rank.zig` stays the four HTTP/1.1 workloads plus the existing `h2` and `h3` measurements. gRPC is not a measurement.
- Do not implement waves 005–007 as part of this feature.
