# Data Model: Fast HTTP Library

In-memory entities for [spec.md](./spec.md). No field is stored beyond the connection that owns it. Slice fields point into a buffer owned by the connection or the worker and are invalid after the handler returns.

## Connection

One client session on one worker.

| Field | Meaning | Rule |
|-------|---------|------|
| worker | The event loop that owns this connection | Never shared across workers |
| fd | The socket | Closed before the object returns to the freelist |
| read_buf | 8,192 bytes, reused | Header bytes and a small body live here |
| read_len | Bytes currently valid in `read_buf` | Compacted after each message |
| write_buf | Reused bytes for a formatted response | Unused when the response is a prebuilt slice |
| phase | State below | Illegal combinations are not representable |
| idle_deadline | Time after which an incomplete message is abandoned | Reset when new request bytes arrive. Cleared while a full message is being handled or written |

Relationships: a connection has at most one request in `handling` or `writing`, and may hold the bytes of the next request in `read_buf` only while `phase` is `writing` a pipelined batch that was already received. Those next-request bytes are not parsed until the current response has been fully queued.

### States

```text
reading_head → reading_body → handling → writing → reading_head
                    │              │          │
                    │              │          └→ closing → closed
                    │              └→ closing
                    └→ closing
reading_head → closing          (malformed head, idle timeout, disconnect)
```

| State | Entry condition | Exit |
|-------|-----------------|------|
| reading_head | New connection, or the previous response is fully sent and the connection stays open | Head complete → `reading_body` if a body is required, else `handling`. Malformed head, oversize head, idle timeout, or disconnect → `closing` |
| reading_body | Head is valid and a body length or chunked framing remains | Body complete and inside the limit → `handling`. Invalid framing, oversize body, idle timeout, or disconnect → `closing` |
| handling | The handler is on the stack | Handler returns → `writing`. Disconnect is noticed on the following write |
| writing | Response bytes are queued | Full response sent and the peer asked to keep the connection → `reading_head`. Peer asked to close, handler asked to close, or the request was HTTP/1.0 → `closing`. Write error or disconnect → `closing` |
| closing | A terminal condition was reached | Socket closed, buffers dropped, object returned to the freelist → `closed` |
| closed | On the freelist | Accept or freelist pop → `reading_head` with empty buffers |

Rejection responses (400, 405, 408, 413, 417, 431) are written from `writing` only when the connection can still frame a response. If the message boundary is already lost, the connection goes to `closing` with no response. After a rejection for ambiguous framing, leftover bytes are discarded, not parsed.

## Request

The view passed to the handler. Built only in `handling`.

| Field | Meaning | Validation |
|-------|---------|------------|
| method | `GET`, `HEAD`, or `POST` | Any other token is refused before the handler runs |
| target | Origin-form path and query, as received | Non-empty. No scheme or authority is required |
| version | `HTTP/1.0` or `HTTP/1.1` | Anything else never becomes a `Request` |
| headers | Name and value slices in receive order | Names are case-insensitive for lookup. Values are trimmed of surrounding spaces. Obsolete folding is a reject, not a join |
| body | Exact payload bytes | Empty when absent. Length-delimited or chunk-decoded. Never includes chunk sizes or trailers |
| keep_alive | Whether another request is allowed after this response | False for HTTP/1.0, for `Connection: close`, and after any rejection that closes |
| content_length | The single agreed length, if any | Two disagreeing lengths: reject. Length together with chunked framing: reject |

Header lookup returns the first matching value. The handler cannot mutate the receive buffer.

## Response

The view the handler fills. The library owns the status line and framing.

| Field | Meaning | Validation |
|-------|---------|------------|
| status | Status code, default 200 | 100–599. The library sends `100` itself for a granted continue; the handler's status is the final response |
| headers | Up to 32 name/value pairs the handler adds | A 33rd header fails the response explicitly. `Content-Length` and `Connection` are written by the library |
| body | Bytes to send for GET and POST | Ignored for HEAD. Not sent for HEAD even if set |
| close | Handler asks to close after this response | Forces `closing` after the write |

The library sets `Content-Length` from the body length (zero for HEAD's on-the-wire body, matching the length HEAD would have claimed for the GET body). It sets `Connection: keep-alive` or `Connection: close` from `Request.keep_alive` and `Response.close`.

## Worker

| Field | Meaning | Rule |
|-------|---------|------|
| id | Index `0 .. workers-1` | One OS thread |
| backend | `poll`, `io_uring`, or `kqueue` | Chosen at compile time per platform, then dropped if it loses the baseline gate |
| connections | Freelist of `Connection` | No shared connection map |
| body_buf | 1,048,576 bytes | At most one checked-out body at a time |
| plaintext | Optional prebuilt response bytes | Shared read-only across workers. Not used for the document workload |

Workers do not take locks on accept or on the request path. `SO_REUSEPORT` is what spreads new connections.

## Claimed workload

Fixed by [contracts/ranking.md](./contracts/ranking.md) before a run. Not a runtime object inside the library. The ranking harness is the only writer.

| Workload | Request pattern | Response rule |
|----------|-----------------|---------------|
| Plaintext, reused | One request, read the response, repeat on the same connection | Prebuilt `Hello, World!` body |
| Document, reused | Same connection pattern | Handler formats a short document into `write_buf` on every request |
| Plaintext, pipelined | Eight requests written before any response is read | Same prebuilt body, eight matching responses |
| Document, pipelined | Eight requests written before any response is read | Eight formatted documents, in order |

## Comparison member

A pinned source revision, not a type in the library.

| Field | Meaning |
|-------|---------|
| name | `bolt`, `http.zig`, `zap`, `std.http.Server`, `c`, `cpp`, `rust`, or `fastify` |
| revision | Commit or Zig version that builds with 0.16.0 |
| serves | All four workloads, or the member is absent |

## Ranking report

One record per workload per member per run, plus the median row the claim uses.

| Field | Meaning |
|-------|---------|
| workload | One of the four names |
| member | Comparison member name |
| machine | `uname -sm`, CPU model, core count |
| command | `zig build rank` |
| backend | Which Bolt I/O backend ran, or `n/a` for a rival |
| requests_per_second | Completed responses divided by measured seconds |
| p50_ms | 50th percentile end-to-end latency |
| p99_ms | 99th percentile end-to-end latency |
| run | `1` through `5`, or `median` |
