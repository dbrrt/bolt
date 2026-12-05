# Research: Client API

Phase 0 for [plan.md](./plan.md).

## Decision: One public client, two protocols, one request at a time

**Rationale**: The constitution treats a client API as its own workload. The servers that exist today speak HTTP/1.1 and cleartext prior-knowledge HTTP/2. Those two are the acceptance targets. A single call shape (method, target, headers, optional body, caller buffer, deadline, protocol) covers both. Concurrent streams and a pool are a second product. One request at a time per connection is enough for keep-alive reuse and matches FR-609.

**Alternatives considered**: Export the bench client in `h2load.zig`. Rejected; it counts samples and histograms, and it is not a request API. A general `std.http.Client` wrapper. Rejected; Zig 0.16's client is a different I/O stack and would put a vtable on a path this library owns. HTTPS and HTTP/3 in the same wave. Rejected; those servers are not the implementation gate, and a half-handshake would look like success.

## Decision: Caller-owned response buffer, fail rather than truncate

**Rationale**: The server's contract is borrowed slices that die when the handler returns. The client's caller lives longer than the read, so the body has to be copied somewhere. The caller passes the buffer. If content-length or the HTTP/2 data exceeds it, the call returns an error and does not report success with a short body. That matches FR-604 and keeps the client from allocating a megabyte it was not given.

**Alternatives considered**: Allocate up to `max_body_len` inside the client. Rejected; the hot path rule is caller-owned storage, and a hidden allocation surprises a caller who wanted a bound. Stream the body through a callback. Rejected for this wave; one buffer is the obvious way to read a response.

## Decision: Redirects and cookies stay with the caller

**Rationale**: Following a redirect is a second request with policy (method change, cross-host, limit). Storing cookies is state the caller did not ask for. Both are visible on the response. The client does not send the next request. This keeps SC-603 countable: zero follow-up requests.

**Alternatives considered**: Follow up to 5 redirects. Rejected until a later wave writes that policy down.

## Decision: HTTPS and HTTP/3 fail before `connect`

**Rationale**: FR-603. A client that sends a cleartext preface to a TLS port wastes a round trip and can be mistaken for a working HTTPS client. The protocol enum includes the future values only as rejected choices, or the call takes a protocol tag whose HTTPS and HTTP/3 tags return `error.ProtocolUnavailable` before a socket is created. Tests assert no socket by pointing at a closed port and observing the error is the protocol error, not connection refused.

**Alternatives considered**: Attempt the connection and then fail. Rejected; SC-605 says the socket does not connect.

## Decision: Deadlines use the same clock as the server idle path

**Rationale**: The server already measures idle time from a monotonic clock. The client uses that clock for the call deadline. A stall past the deadline closes the socket and returns an error. No background timer thread. The call polls with the remaining time.

**Alternatives considered**: A process-wide timer wheel. Rejected; one call does not need one.

## Decision: Tests talk to the in-process server

**Rationale**: `zig build test` starts the existing server on a spare port, runs one HTTP/1.1 retrieval, one cleartext HTTP/2 retrieval, two keep-alive requests, the short-buffer failure, the redirect, and the protocol refusal. No external curl. The public symbols are the ones `src/root.zig` exports. `h2load` stays unexported as a supported API.
