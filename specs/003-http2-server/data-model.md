# Data Model: Cleartext HTTP/2 Server

Entities from [spec.md](./spec.md) and the state they take on. Layout rules are in [plan.md](./plan.md).

## H2Conn

One cleartext HTTP/2 connection. Lives on a per-worker freelist, never inside `ConnMeta`.

| Field | Rule |
| --- | --- |
| Socket | The accepted TCP fd, after classification |
| Read buffer | 16,393 bytes (9-byte header + 16,384 payload) |
| Preface | Consumed exactly once. A mismatch closes before any frame |
| Peer and local settings | Local values are the table in [plan.md](./plan.md). Peer `MAX_FRAME_SIZE` below 16,384 is fatal |
| HPACK decode state | Dynamic table, 4,096 bytes, emptied when the connection returns to the freelist |
| Header arena | 64 KiB, reset per connection. Holds header blocks for streams not yet in the handler |
| Stream table | `max_concurrent_streams` slots (default 128) |
| Connection send and receive windows | Receive window raised to `max_body_len` after settings |
| Goaway | Set when the handler sets `resp.close`, the peer goaways, or a connection error is sent |
| Idle deadline | Same `idle_timeout_ms` as HTTP/1.1, from the last byte read or written |

Creating an `H2Conn` is connection setup (freelist pop, or a slab grow off the warm path). A request on a live connection does not allocate.

## Stream

| Field | Rule |
| --- | --- |
| Id | Odd, greater than the last accepted client id. Zero is the connection. Even is a connection error |
| State | `idle`, `open`, `half_closed_remote`, `half_closed_local`, `closed` |
| Header block | Bytes in the connection arena, or empty if this stream owns the worker body buffer and is in the handler |
| Body window | Default until selected. Then raised so the remaining body up to `max_body_len` can arrive |
| Body length | Count of `DATA` bytes. Compared with `content-length` when that header is present |
| Reset | Peer `RST_STREAM` before the handler runs moves the stream to `closed` with no handler call |

State changes that matter:

- `idle` + `HEADERS` (end headers) → headers stored, stream open or half-closed if `END_STREAM`.
- Selected + body complete → handler runs → response frames → `closed`.
- `RST_STREAM` before the handler → `closed`, slot freed, arena bytes for that stream dropped.
- `RST_STREAM` after the handler has started → response write is abandoned, slot freed.
- Stream id above the last id in a sent or received `GOAWAY` → refused.

## Header block

Decoded into method, target, authority, and a list of ordinary headers.

| Check | Failure |
| --- | --- |
| HPACK does not decode | Connection error `COMPRESSION_ERROR` |
| Missing `:method`, `:path`, or `:scheme` | Stream error `PROTOCOL_ERROR` |
| `:scheme` is not `http` | Stream error `PROTOCOL_ERROR` |
| Duplicate pseudo-header | Stream error `PROTOCOL_ERROR` |
| Pseudo-header after an ordinary header | Stream error `PROTOCOL_ERROR` |
| `connection`, `transfer-encoding`, or `keep-alive` present | Stream error `PROTOCOL_ERROR` |
| `te` present and not exactly `trailers` | Stream error `PROTOCOL_ERROR` |
| `:path` empty, or not origin-form (`/`…) and not `*` | Stream error `PROTOCOL_ERROR` |
| Decoded size over `max_head_len` | Stream error. Exact limit is allowed |
| Arena cannot hold the block | Stream error `ENHANCE_YOUR_CALM` |
| Method outside the allowed set | 405 response on that stream. The connection stays up. A malformed block never gets a 405 |

`:authority` is copied into the header list as `host` when the handler reads `host`. If both are present they must match on a case-insensitive host compare; a mismatch is `PROTOCOL_ERROR`. `:method`, `:path`, `:scheme`, and `:authority` are not also passed through as pseudo-headers.

`content-length`, when present, must equal the `DATA` total. A mismatch is a stream error and the handler does not run.

## Flow-control credit

| Credit | Bound |
| --- | --- |
| Connection receive window | Raised to `max_body_len` at start |
| Unselected stream window | Protocol default, and the connection does not send a stream `WINDOW_UPDATE` until the stream is selected |
| Selected stream window | Raised so the unread remainder of the body, at most `max_body_len`, fits |
| Bytes accepted | Never beyond the sum of granted credit. Further `DATA` is a flow-control error (`FLOW_CONTROL_ERROR`) if the peer ignores the window |

`WINDOW_UPDATE` of length 0 is a stream error on a stream and a connection error on stream 0. A window that would exceed 2^31 − 1 is a flow-control error.

## Handler call

Built only when the stream's headers are valid and its body is complete (or `END_STREAM` arrived with the headers).

| Request field | Source |
| --- | --- |
| `method` | `:method` |
| `target` | `:path`, including the query |
| `version` | `http_2` |
| `headers` | Ordinary headers, plus `host` from `:authority` |
| `body` | `DATA` payload, in the worker body buffer when it does not already sit in the read buffer |
| `keep_alive` | True until a `GOAWAY` is in effect for a new stream |

The call returns. Slices are then invalid. Response framing happens after return, from copies the HTTP/1.1 path already defines: header values and `resp.body` stay readable until the server finishes the write.

## What is not stored

- Priority trees
- Pushed streams
- Trailer fields (consumed from `CONTINUATION` / trailing `HEADERS`, discarded)
- TLS exporters or ALPN
- Any HTTP/2 field on `ConnMeta`
