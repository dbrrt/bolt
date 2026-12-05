# Data Model: QUIC Extensions

Builds on the HTTP/3 connection slot. Fields below are absent when HTTP/3 is off.

## Path

| Field | Rule |
|-------|------|
| verified address | The handshake address, or the last address that completed a path check |
| pending address | A new source address waiting for PATH_RESPONSE. At most one |
| challenge | The token sent on the pending path. Compared in constant time |
| spare connection id | One id issued after the handshake. Retired when the new path is verified |

An unverified pending path does not replace the verified address. Reply bytes on the pending path count toward the 3× cap.

## Early data

| Field | Rule |
|-------|------|
| held request | Bytes from the early flight. Delivered only after the handshake succeeds and only if they form one well-formed request |
| replay window | Fixed set of ticket ids already delivered. A hit skips the handler. Process memory only |

A failed handshake clears `held request` and does not record a delivery.

## WebTransport

| Field | Default | Rule |
|-------|---------|------|
| `webtransport` | false | `true` requires `http3`. Off does not advertise the setting |
| session | none or one | A second session is refused |
| stream bytes | the one bidirectional payload | Delivered once to the session callback |
| datagram | at most 1,200 bytes | Larger is refused. The stream payload is still delivered |

The session callback is not the HTTP handler. A normal retrieval does not invoke it.

## What this wave does not store

A durable ticket file, a pool of connection ids, more than one pending path, more than one session, or any TCP-side state.
