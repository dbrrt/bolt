# Contract: Server-streaming gRPC

gRPC is off unless `Limits.grpc` is true. Off, these bytes are not decoded as a stream. Request framing is the [unary contract](../../008-grpc/contracts/grpc.md). This contract adds the response list.

## Request

| Check | Failure |
| --- | --- |
| One uncompressed message, payload ≤ `max_body_len` | Accepted. Handler runs once |
| Second prefix, non-zero flag, or length mismatch | Trailer 13. Handler not called |
| Payload over `max_body_len` | Trailer 8. Handler not called |

A second request message is not client streaming.

## Response list

| Handler | Wire |
| --- | --- |
| List unset, body `abc` | One message `abc`, then trailer `0` unless the handler set a status |
| List unset, empty body | One empty message (prefix `00 00 00 00 00`), then the trailer |
| List of three payloads | Those three messages in order, then the trailer |
| List of one payload | One message, then the trailer |
| List of zero payloads | No response message, then the trailer |
| 32 payloads whose lengths sum to `max_body_len` | All 32 messages, then the trailer |
| Lengths summing to one byte over `max_body_len` | No response message. Trailer 8. Handler did run |
| 33 payloads | No response message. Trailer 8. Handler did run |

Each message is flag 0. The prefix does not count toward `max_body_len`. A zero-length entry inside a longer list is one empty message and counts toward 32.

The handler's `grpc-status` is the trailer when the list is within both caps. `grpc-message` is included only when the handler set it. The handler's HTTP status is not sent. Transport status is 200 when the call was accepted as gRPC.

## Transports

HTTP/2: HEADERS, one prefix-plus-payload per message, then trailer HEADERS with END_STREAM. The messages respect the existing stream window.

HTTP/3, only when HTTP/3 is also on: the same messages and the same trailer on the request stream. An ordinary HTTP/3 response is unchanged. HTTP/3 off does not bind UDP.

## Unchanged

`application/grpc` and `application/grpc+proto`, POST, `/Service/Method`, and a missing HTTP/2 `te: trailers` stay on the unary rules. HTTP/1.1 never uses this contract. No ranking row.
