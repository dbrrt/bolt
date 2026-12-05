# Data Model: gRPC Unary Calls

## Limits

| Field | Default | Rule |
| --- | --- | --- |
| `grpc` | `false` | `false` means no gRPC framing. HTTP/1.1 does not read `content-type` for this feature |

`grpc = true` does not bind a socket. UDP stays under `http3`. `grpc = true` and `http3 = false` is valid and serves cleartext HTTP/2 only.

The body limit is the existing `max_body_len`. The message payload, not the five-byte prefix, is what counts against it.

## Call

One accepted unary call. Not stored on the TCP connection metadata. Not stored on the QUIC slot after the handler returns.

| Field | Rule |
| --- | --- |
| Service | First path segment. Non-empty. No slash |
| Method | Second path segment. Non-empty. No slash |
| Path | `/Service/Method` with no query and no extra segment |
| Transport | HTTP/2 or HTTP/3. HTTP/1.1 never produces a call |
| Request message | The bytes after a prefix whose flag is 0. Length may be 0 |
| Response message | The handler body, prefixed on the wire. Not compressed |
| Trailer status | `grpc-status` from the handler, or `0` when unset |
| Trailer message | `grpc-message` from the handler, omitted when unset |

The handler sees `target` as the path, `body` as the message bytes, and `version` as `http_2` or `http_3`. Pseudo-headers and the length prefix are not ordinary headers and are not part of the body.

## Message prefix

Five bytes, then the payload.

| Offset | Rule |
| --- | --- |
| 0 | `0` uncompressed. Any other value rejects the call |
| 1..4 | Payload length, unsigned, big-endian |
| 5.. | That many bytes. End of the body. No second prefix |

The prefix is not copied into the handler body. The response prefix is written in the existing response buffer.

## What is not stored

- A protobuf schema or descriptor
- A compression dictionary
- Stream state for a second message
- A deadline timer
- A gRPC client
- Trailers on the HTTP/1.1 connection
