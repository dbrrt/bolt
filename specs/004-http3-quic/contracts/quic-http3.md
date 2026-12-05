# Contract: QUIC and HTTP/3

Each row is a `zig build test` case. The lossy pipe is in-process: it can drop, reorder, and duplicate datagrams. The test client is not a public API.

## Startup

| Input | Result |
| --- | --- |
| `http3 = false` | No UDP bind. TCP behavior matches the 001 contract |
| `http3 = true`, empty or bad PEM, or a non-P-256 key | `listen` fails. No socket is left accepting |
| `http3 = true`, valid P-256 PEM | UDP and TCP listen on the same IPv4 address and port |

## Packets

| Input | Result |
| --- | --- |
| QUIC version other than `0x00000001` | Version Negotiation, counted against the 3× cap, or drop if the cap is already spent |
| Destination connection id matches no slot | Drop. No datagram is sent |
| Initial that starts a new handshake | A slot is taken and the handshake runs |
| Bytes sent before the handshake completes | ≤ 3 × bytes received from that source |
| Handshake that does not authenticate | Slot freed. Handler does not run |
| ALPN other than `h3` | Connection close. Handler does not run |
| 0-RTT datagram | Discarded. Handler does not run for that data |
| Source address changes after the path is verified | Connection close |
| Loss, reorder, or a duplicate of an accepted stream's packets | Handler sees the body once, in order |
| Idle past `idle_timeout_ms` with an unfinished handshake or request | Slot freed. No later datagram is treated as that request |

RFC 9001 initial-packet protection test vectors pass as vectors, not as a live server.

## HTTP/3

| Input | Result |
| --- | --- |
| One well-formed retrieval after the handshake | Handler runs once. Body matches |
| `:scheme` missing or not `https` | No handler |
| Dynamic QPACK table use | Connection close. No handler |
| Field section size == `max_head_len` | Accepted when otherwise valid |
| Field section one byte over, or body one byte over | No handler |
| `content-length` disagrees with DATA | No handler |
| Three request streams with distinct targets | Three handler calls, three matching bodies |
| Stream reset before the handler | No handler for that stream. Others complete |
| Streams above the concurrent maximum | The extra stream is refused. Accepted streams complete |
| Second control stream, or a push stream | Connection close |
| TCP request to the same port | HTTP/1.1 response. No `QuicConn` is created |

`:method`, `:path`, and `:authority` follow [handler-mapping.md](./handler-mapping.md).

## Platforms

The rows above pass on Linux and on macOS. Darwin socket setup uses `fcntl` for non-blocking and close-on-exec, consistent with the TCP listener.
