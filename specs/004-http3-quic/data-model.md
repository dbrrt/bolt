# Data Model: HTTP/3 over QUIC

## Limits

| Field | Default | Rule |
| --- | --- | --- |
| `http3` | `false` | `false` means no UDP socket |
| `http3_cert_pem` | empty | Required when `http3` is true. ECDSA P-256. Parsed in `listen` |
| `http3_key_pem` | empty | Required when `http3` is true. Must match the certificate |

A parse failure or a non-P-256 key fails `listen`. Workers do not start.

## UdpSlot

One bound UDP socket per worker, present only when `http3` is true.

| Field | Rule |
| --- | --- |
| fd | IPv4 `SOCK.DGRAM`, non-blocking, `SO_REUSEPORT`, same port as TCP |
| recv scratch | One datagram buffer, 65,535 bytes, reused |
| Remote map | Connection id → `QuicConn` slot. Unknown ids are dropped |

The scratch is worker-owned. A packet is copied into the matching `QuicConn` only when the header says it belongs there and the slot has room.

## QuicConn

Reserved from a per-worker freelist. Not embedded in the TCP `ConnMeta`.

| Field | Rule |
| --- | --- |
| Local connection id | 8 bytes, chosen by the server, stable for the life of the slot |
| Peer connection ids | The ids the peer has used. Rotation from the peer can be stored; this server does not issue a replacement |
| Path | The source address observed when the handshake became verified. A different source closes the connection |
| Packet number spaces | Initial, Handshake, Application. Separate numbers and keys |
| Recovery | NewReno: bytes in flight, congestion window, RTT, loss time, PTO |
| Amplification | Bytes received and bytes sent before the handshake completes. Send budget is 3 × received |
| Streams | Control, QPACK encoder, QPACK decoder, plus request streams up to `max_concurrent_streams` |
| Header arena | 64 KiB for request header blocks not yet in the handler |
| Idle deadline | `idle_timeout_ms` from the last acknowledged progress |

0-RTT keys are not installed. A 0-RTT packet is discarded and does not change stream state.

## Request stream

Client-initiated bidirectional QUIC stream.

| Field | Rule |
| --- | --- |
| Id | 0, 4, 8, … |
| HTTP/3 state | Waiting for headers, waiting for body, in handler, responding, closed |
| Body window | Granted when the stream is selected to run. Otherwise held |
| Body | Assembled in the worker body buffer up to `max_body_len` |
| Cancel | `STOP_SENDING` or `RESET_STREAM` before the handler skips the handler |

Unidirectional streams are the control stream and the two QPACK streams. A second control stream closes the connection. A push stream closes the connection. An unknown unidirectional type required by a later extension is ignored if the frame type is reserved; a request on a unidirectional stream is a connection error.

## Header block

QPACK with capacity 0.

| Check | Failure |
| --- | --- |
| Dynamic table reference or capacity change | Connection error |
| Huffman or literal does not decode | Connection error |
| Missing `:method`, `:path`, or `:scheme` | Request stream reset. No handler |
| `:scheme` other than `https` | Request stream reset |
| Section larger than `max_head_len` | Request stream reset. Exact limit allowed |
| `content-length` disagrees with DATA | Request stream reset. No handler |

`:authority` is presented as `host`. Pseudo-headers are not ordinary headers.

## Handler call

Same shape as HTTP/1.1 and as wave 003.

| `Request` field | Source |
| --- | --- |
| `method`, `target`, `headers`, `body` | The HTTP/3 request |
| `version` | `http_3` |
| `keep_alive` | True while the QUIC connection accepts new streams |

One call at a time per connection. Slices die when the call returns.

## Keys

Handshake keys live on the slot and are wiped when the slot returns to the freelist. Application keys replace handshake keys. The certificate and parsed public key are read-only and shared across workers after `listen`. Warm application packets do not look up a certificate and do not allocate.

## What is not stored

- Retry tokens
- 0-RTT application data
- Additional verified paths
- A QPACK dynamic table
- TCP TLS session state
- A public client connection object
