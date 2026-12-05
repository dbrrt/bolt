# Contract: Unary gRPC

gRPC is off unless `Limits.grpc` is true. Off, these bytes are not decoded as gRPC. HTTP/1.1 never uses this contract.

## Accept

Both transports:

| Check | Failure |
| --- | --- |
| Method POST | Not a gRPC call. Handler not used for gRPC |
| Path `/Service/Method`, both segments non-empty, no query | Not a gRPC call |
| Content type `application/grpc` or `application/grpc+proto` | Not a gRPC call |
| One prefix, flag 0, length equal to the following bytes | gRPC status 13. Handler not called |
| Payload length ≤ `max_body_len` | gRPC status 8. Handler not called |
| Payload length = `max_body_len` | Accepted |
| Second prefix | gRPC status 13. Handler not called |

HTTP/2 only: `te` contains `trailers`. Missing, the call is not gRPC.

HTTP/3 does not require `te`.

A zero-length payload is one prefix (`00 00 00 00 00`) and an empty handler body.

## Handler

| Handler field | Source |
| --- | --- |
| `method` | POST |
| `target` | `/Service/Method` |
| `body` | Payload after the prefix |
| `version` | `http_2` or `http_3` |
| `headers` | Ordinary headers. `grpc-timeout` may appear. It does not cancel the call |

The handler runs once. Its body is the response payload. A header named `grpc-status` is removed and becomes the trailer. A header named `grpc-message` is removed and becomes the trailer when set. Other handler headers are response headers, still without `connection` and `transfer-encoding`.

## Wire response when the handler ran

Transport status 200. Content type `application/grpc`. One uncompressed prefix and the handler body. Then trailers:

| Trailer | Value |
| --- | --- |
| `grpc-status` | The handler value, or `0` |
| `grpc-message` | Only when the handler set it |

The handler's HTTP status is not sent.

## Wire response when framing fails after the call is known to be gRPC

Transport status 200. No handler call. Trailer `grpc-status` is `8` when the payload exceeds `max_body_len`, otherwise `13`. No response message.

## Another connection

A refusal on one connection does not drop a well-formed call already accepted on another.
