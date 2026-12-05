# Contract: QUIC path, early data, and WebTransport

Parent: [spec.md](../spec.md). Decisions: [research.md](../research.md).

These three sets are separate tests. A failure names which set failed.

## Path

| Input | Result | Handler |
|-------|--------|---------|
| Address change, matching PATH_RESPONSE, then one retrieval | response body is the handler body on the new address | one call |
| Address change, no matching response, retrieval from the new address | no response from that address | not called for that address |
| Address change, no matching response, retrieval from the original address | handler body | one call |
| Bytes sent to the new address before the check completes | ≤ 3 × bytes received from that address | |
| HTTP/3 off | no UDP socket | |

Replaces the HTTP/3 rule that any path change closes the connection.

## Early data

| Input | Result | Handler calls |
|-------|--------|---------------|
| Resumed connection, well-formed early retrieval, handshake succeeds | handler body | 1 |
| Same flight replayed | no second response for that flight | 0 additional |
| Early bytes that are not a well-formed request, handshake succeeds | refused like any bad HTTP/3 request | 0 |
| Early data, handshake fails | no response | 0 |
| Early data with no prior completed connection | not delivered | 0 |

Replaces the HTTP/3 rule that early data is never delivered.

## WebTransport

| Setup | Result |
|-------|--------|
| Off, client opens a session | session refused |
| Off, ordinary HTTP/3 retrieval | handler body |
| On, one session, one stream payload, one datagram ≤ 1,200 bytes | callback sees each once |
| On, second simultaneous session | second refused, first payload still delivered |
| On, datagram over 1,200 bytes | datagram refused, stream payload still delivered |
| On, ordinary HTTP/3 retrieval | HTTP handler runs, session callback does not |

## Non-regression

With HTTP/3 off, HTTP/1.1 acceptance scenarios pass and `zig build rank` still meets the HTTP/1.1 contract. The TCP listener does not observe path checks, early data, or sessions.
