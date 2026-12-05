# Research: QUIC Extensions

Phase 0 for [plan.md](./plan.md). This wave edits the HTTP/3 modules from [004](../004-http3-quic/plan.md). It does not start until those modules exist.

## Decision: Path migration is PATH_CHALLENGE, not "accept the new address"

**Rationale**: RFC 9000 section 8.2. A source-address change is untrusted until the peer echoes a path challenge. The HTTP/3 spec closes the connection on any change. This wave replaces that close with a challenge on the new path. Until the response matches, requests on the new path are not delivered, and bytes sent there stay within the 3× anti-amplification cap. The previously verified path keeps serving. A challenge that sits until the idle limit is discarded.

**Alternatives considered**: Keep closing, and document migration as impossible. Rejected; that is the previous wave, and this spec replaces it. Accept any new address that presents a valid connection id. Rejected; that is a spoofing path and fails FR-702.

## Decision: Issue one spare connection id for the move

**Rationale**: A client migrates by sending from a new address, often with a new destination connection id that the server previously issued. This wave issues one spare connection id after the handshake and retires the previous id only after the new path is verified. Full rotation on a timer, and a pool of many ids, are out of scope. Retry packets stay out of scope.

**Alternatives considered**: A table of eight connection ids. Rejected until a peer actually needs more than one spare. No new connection id, probing only. Rejected; a NAT rebinding that also changes the destination id is the case curl and browsers hit.

## Decision: Early data is delivered once, after handshake success, with an in-memory replay window

**Rationale**: RFC 9001 0-RTT. The HTTP/3 wave discards early data. This wave accepts it only on a resumption of a connection this process has finished, and only delivers a well-formed request to the handler after the handshake succeeds. The replay window is an in-memory set of ticket identifiers large enough for the conformance test (replay once, second call does not run). Tickets die with the process. A request that is not well-formed follows the HTTP/3 refusal rules and does not run the handler.

**Alternatives considered**: Deliver early data before the handshake succeeds. Rejected; a failed handshake would have run the handler. A durable ticket store. Rejected; restart survival is a different product. Keep discarding 0-RTT. Rejected; the spec replaces that rule.

## Decision: WebTransport is off unless enabled, and the slice is one session

**Rationale**: WebTransport over HTTP/3 uses extended CONNECT and `:protocol = webtransport`. Ordinary HTTP/3 retrievals must keep working when the setting is off, which is the default even if HTTP/3 is on. The first conformance slice is one session, one bidirectional stream, and one datagram of at most 1,200 bytes. A second session is refused. The session callback is not the HTTP handler.

**Alternatives considered**: Advertise WebTransport whenever HTTP/3 is on. Rejected; an operator who wanted HTTP/3 requests would accept a session protocol they did not ask for. Full unidirectional streams and pooling. Rejected until the one-session tests exist.

## Decision: Three test filters, one module set

**Rationale**: FR-711 asks for failures that can be told apart. `zig build test` has no filter flag in this tree today; tests use distinct names (`QUIC path`, `QUIC early data`, `QUIC webtransport`) so a failure names its set. They still live in the HTTP/3 test files. No new public client. The private HTTP/3 test client grows the three flows.

**Alternatives considered**: Three new exported clients. Rejected; the client wave is a different spec, and these flows are conformance drivers.
