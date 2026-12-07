# Data Model: Server-Streaming gRPC

Parent: [spec.md](./spec.md). No new socket, no new `Limits` field, no schema.

## Request

Unchanged from unary gRPC.

| Field | Rule |
| --- | --- |
| Method | POST |
| Path | `/Service/Method`, both segments non-empty, no query |
| Content type | `application/grpc` or `application/grpc+proto` |
| HTTP/2 `te` | Must list `trailers`. HTTP/3 has no `te` check |
| Body | One prefix, flag 0, length equal to the following bytes, payload ≤ `max_body_len` |

A second prefix, a non-zero flag, or a length mismatch is trailer 13. The handler does not run. A payload over `max_body_len` is trailer 8. The handler does not run.

## Response list

Owned by the connection for the duration of the handler call. Not allocated per message.

| Field | Rule |
| --- | --- |
| Set | False until the handler supplies a list. False means unary: `Response.body` is the one payload |
| Count | 0 through 32 when set |
| Entry | Offset and length into the connection body buffer. Length may be 0 |
| Total | Sum of lengths ≤ `max_body_len`. Prefixes are not stored in that sum |
| Overflow | Set when count would exceed 32 or the total would exceed `max_body_len` |

On overflow the entries are discarded. The wire response has no DATA and trailer `grpc-status` 8, even if the handler set another status.

A set list of zero entries is valid. The wire response has no DATA and the handler's trailer, or `0`.

## Wire

| Piece | When |
| --- | --- |
| Response headers | Transport status 200, `content-type: application/grpc`, handler headers except the names unary already moves to trailers |
| One message | Five-byte prefix, flag 0, then that payload. Repeated in list order |
| Trailers | `grpc-status` and, when set, `grpc-message` |

HTTP/2 writes the messages under the existing stream window, then HEADERS with END_STREAM. HTTP/3 writes them on the request stream, then trailer HEADERS. An ordinary HTTP/3 response stays one HEADERS plus DATA.

## What is not stored

No per-call heap block. No compressor state. No second handler. No client-stream cursor. `ConnMeta` does not gain a gRPC field. The list dies when the response is finished.
