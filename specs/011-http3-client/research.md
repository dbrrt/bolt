# Research: HTTP/3 Client

## Decision: Fill `http3` on the client wave's function

**Rationale**: The client wave reserved `Protocol.http3` and returns `ProtocolUnavailable` before connect. That is the hole. A second public entry point would make two clients. The call takes the same address, request, body buffer, and deadline. The caller also names the certificate, using the same optional view as the HTTPS client wave. Without that certificate the call still fails before connect, so the client wave's refusal row stays true for callers who do not opt in.

**Alternatives considered**: Exporting the private HTTP/3 test client. Rejected. It is built for the ranking measurement and is not the documented API. A URL parser and DNS. Rejected. The cleartext client takes an IPv4 address, and this call does too.

## Decision: Reuse the QUIC handshake, do not export the test client

**Rationale**: Wave 004 already has a client role on the QUIC handshake and a private test client that drives one request. The public function should call that handshake and the HTTP/3 request writer. The test client remains the tool behind `zig build rank -- --protocol h3`. Promoting it would freeze a bench harness as the library API.

**Alternatives considered**: A second QUIC stack inside `client.zig`. Rejected. It would drift from the server. Folding the public client into `h3_test_client.zig`. Rejected. That file's job is the measurement.

## Decision: Exact certificate match, request only after the handshake

**Rationale**: The HTTPS client wave compares the peer certificate to the bytes the caller named. Doing the same here keeps one rule for both encrypted clients. The HTTP/3 server already skips 0-RTT. This client must not send the request early, or a later server that grows early-data support would accept bytes this wave did not specify. Path migration and WebTransport stay in wave 007, on the server. This client keeps the source address it opened.

**Alternatives considered**: Trust on first use. Rejected. The operator has the certificate. Sending the request in 0-RTT for one fewer round trip. Rejected. There is no speed claim, and wave 007 owns early data.

## Decision: One request at a time, sequential reuse

**Rationale**: The client wave allows a second request on a connection that stayed up, and forbids an overlapping call. HTTP/3 connections stay up after one retrieval. The same rule applies: one stream in flight, then another on the same connection without a new handshake. Concurrent streams are the server's multiplexer, not this caller's API.

**Alternatives considered**: Eight concurrent streams to mirror the server. Rejected. The client wave explicitly left that out. A fresh handshake per request. Rejected. It would make the reuse row untestable and hide connection bugs.

## Decision: Write this plan now, implement after the cleartext client

**Rationale**: Wave 004 is implemented, so the server and the handshake exist. The public function does not. Coding this first would invent the client API that wave 006 is supposed to settle. The TCP TLS server is not required, because this path is QUIC. The chosen queue is still wave 005, then 006, then 007, before this code. Tasks stay unwritten until then.

**Alternatives considered**: Tasking this immediately because the server is done. Rejected for the queue. Waiting on the HTTPS client so both encrypted clients land together. Rejected. They do not share a handshake, and neither blocks the other's design.
