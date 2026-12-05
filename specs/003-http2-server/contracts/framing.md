# Contract: HTTP/2 Framing

Normative behavior for wave `003-http2-server`. Error names are RFC 9113 codes. Each row needs a `zig build test` case that fails before the implementation and passes after it.

## Connection open

| Input | Result |
| --- | --- |
| Bytes match `PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n`, possibly split across reads | HTTP/2 connection |
| Bytes match an HTTP/1.1 request line | Existing HTTP/1.1 connection. No HTTP/2 code runs after this |
| First byte `0x16` and a TLS-looking version | Close. No handler |
| Preface prefix that diverges | Close |
| Preface still incomplete at `idle_timeout_ms` | Close |

The first frame from the client must be `SETTINGS`. Anything else is `PROTOCOL_ERROR`. The server sends its `SETTINGS` before the first response. Values are the table in [plan.md](../plan.md).

## Frames

| Frame | Result |
| --- | --- |
| `DATA`, `HEADERS`, `PRIORITY`, `RST_STREAM`, `SETTINGS`, `PING`, `GOAWAY`, `WINDOW_UPDATE`, `CONTINUATION` | Implemented as below |
| `PUSH_PROMISE` | Connection `PROTOCOL_ERROR`. The server never sends one |
| Unknown type | Ignored, including its flags and payload |
| Length greater than 16,384 | Connection `FRAME_SIZE_ERROR` |
| `SETTINGS` ACK with a non-zero length | Connection `FRAME_SIZE_ERROR` |
| `PING` not exactly 8 bytes | Connection `FRAME_SIZE_ERROR` |
| `WINDOW_UPDATE` not exactly 4 bytes | Connection `FRAME_SIZE_ERROR` |
| Pad length greater than the remaining payload | Connection `PROTOCOL_ERROR` |

`PRIORITY` is parsed and discarded. `PING` is answered with an ACK and the same 8 bytes. `CONTINUATION` extends the current header block. A different frame inserted before `END_HEADERS` is a connection `PROTOCOL_ERROR`.

## Streams

| Input | Result |
| --- | --- |
| Client stream id even, or `DATA` / `HEADERS` on stream 0 | Connection `PROTOCOL_ERROR` |
| Stream id not greater than the last client stream id | Connection `PROTOCOL_ERROR` |
| Open streams above `max_concurrent_streams` | That stream `REFUSED_STREAM` when the peer ignored settings; a client that never exceeded the advertised value is not failed as a group |
| `RST_STREAM` before the handler | No handler call. Other streams continue |
| `GOAWAY` | Finish streams at or below the last id. Refuse higher ids |
| `WINDOW_UPDATE` increment 0 on a stream | Stream `PROTOCOL_ERROR` |
| `WINDOW_UPDATE` increment 0 on stream 0 | Connection `PROTOCOL_ERROR` |
| Increment that overflows 2^31 − 1 | `FLOW_CONTROL_ERROR` on the stream or the connection |
| `DATA` beyond the granted window | `FLOW_CONTROL_ERROR` |

## Header blocks

HPACK errors, including an index that does not exist, are connection `COMPRESSION_ERROR`. The dynamic table is updated only as a successful decode goes.

| Block | Result |
| --- | --- |
| Missing `:method`, `:path`, or `:scheme` | Stream `PROTOCOL_ERROR` |
| `:scheme` other than `http` | Stream `PROTOCOL_ERROR` |
| `:protocol` present | Stream `PROTOCOL_ERROR` |
| Uppercase field name | Stream `PROTOCOL_ERROR` |
| `connection` or `transfer-encoding` | Stream `PROTOCOL_ERROR` |
| Decoded size > `max_head_len` | Stream error. Size == limit is accepted |
| `content-length` disagrees with `DATA` | Stream `PROTOCOL_ERROR`. No handler |
| Trailing `HEADERS` after the body | Consumed. Not a new request. Not passed to the handler |
| Two `:path` values | Stream `PROTOCOL_ERROR` |

A well-formed block at exactly 8,192 decoded bytes is accepted. 8,193 is refused.

## Bodies

| Input | Result |
| --- | --- |
| `DATA` total ≤ `max_body_len` and consistent with `content-length` | `req.body` is those bytes |
| One byte over `max_body_len` | Stream error. Handler does not run |
| `END_STREAM` on `HEADERS` and no `DATA` | Empty body |
| Selected stream | May receive a `WINDOW_UPDATE` up to the body limit |
| Unselected stream | No stream `WINDOW_UPDATE` from this server |

## Responses

| Case | Frames |
| --- | --- |
| Normal | `HEADERS` (`:status`, headers, `content-length`) then `DATA` with `END_STREAM` |
| HEAD | `HEADERS` only, `content-length` set, no `DATA` |
| Handler `resp.close` | Response, then `GOAWAY`, then close |
| 405 for a disallowed method | `HEADERS` with `:status` 405. Connection stays up |
| Connection error | `GOAWAY` with the error code, then close. No handler for the bad request |

## HTTP/1.1 isolation

A connection classified as HTTP/1.1 never produces an HTTP/2 frame. The existing framing contract in [`specs/001-fast-http-library/contracts/framing.md`](../../001-fast-http-library/contracts/framing.md) still holds on that connection, including preface rejection for a preface that arrives after the connection has already been classified as HTTP/1.1. A preface is only special on the first bytes.

## Platforms

Every row above passes on Linux and on macOS.
