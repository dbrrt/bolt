# Contract: HTTP Framing

Normative accept and reject behavior for the server. Requirements in parentheses are from [spec.md](../spec.md). A connection that is "not left mid-message" has either consumed the bad message and closed, or sent an error response and closed. Leftover bytes are never the next request (SC-007).

## Versions and methods

| Input | Result | Requirement |
|-------|--------|-------------|
| `HTTP/1.1` with a `Host` header | Eligible for keep-alive | FR-003, FR-011 |
| `HTTP/1.1` without `Host` | `400` and close | FR-011 |
| `HTTP/1.0` | One final response, then close, even if the client asked to keep the connection | FR-016 |
| Any other version, including an HTTP/2 preface | Close. A `400` is sent only if a status line can be framed without guessing | FR-020 |
| `GET` | Handler runs. Body is empty unless a length or chunked framing is present, in which case the body is still read and then the handler runs | FR-002 |
| `HEAD` | Handler runs. Response body bytes are not written. `Content-Length` matches the body the handler set | FR-002 |
| `POST` | Handler runs after the body is fully read | FR-002, FR-006 |
| Any other method, with intact framing | `405` and the connection stays usable | FR-015 |
| Any other method, with broken framing | Close, no second request parsed from the leftover | FR-015, SC-007 |

## Header block

The header block is the bytes from the start of the request line through the blank line that ends the head, inclusive.

| Input | Result | Requirement |
|-------|--------|-------------|
| Block length ≤ 8,192 and well formed | Accept | FR-012 |
| Block length = 8,192 exactly, well formed | Accept | Edge case |
| Block length ≥ 8,193, or a head that fills the buffer with no terminating blank line | `431` if a response can be framed, otherwise close. No `200` | FR-012 |
| Obsolete line folding | `400` and close | II, FR-020 |
| NUL in the head | `400` and close | II |
| Duplicate `Content-Length` with different values | `400` and close | FR-007 |
| Duplicate `Content-Length` with the same value | Treat as one length | FR-007 |
| `Transfer-Encoding` present together with `Content-Length` | `400` and close | FR-008 |
| `Transfer-Encoding` whose coding is not exactly one `chunked` | `400` and close | FR-008, FR-020 |
| `Connection: close` | Finish this response, then close | FR-004 |
| No `Connection` header on HTTP/1.1 | Keep the connection | FR-003 |

Header names are compared case-insensitively. The first `Host` satisfies FR-011.

## Bodies

| Input | Result | Requirement |
|-------|--------|-------------|
| No length and no chunked framing | Body is empty | FR-001 |
| Single `Content-Length` of N, N ≤ 1,048,576, N bytes follow | Handler sees those N bytes | FR-006 |
| `Content-Length` equal to the limit exactly | Handler sees the bytes | Edge case |
| `Content-Length` one byte over the limit, or more | `413` and close. The extra byte is not a new request | FR-013 |
| Valid chunked body, including a zero-length chunk | Handler sees the decoded payload only | FR-006 |
| Chunk size that is not a hex length, or a chunk cut so the next request would begin inside it | Close. No following request is parsed from those bytes | FR-009 |
| Chunked trailers after the zero-length chunk | Trailers are consumed and discarded. They are not headers of the next request and not part of `request.body` | FR-010 |
| `Expect: 100-continue` and a body is expected | Send `HTTP/1.1 100 Continue\r\n\r\n`, read the body, then the final response | FR-017 |
| Any other `Expect` value | `417` and close | FR-017 |

## Pipelining and order

| Input | Result | Requirement |
|-------|--------|-------------|
| Several well-formed requests already in the buffer | One response each, same order, then read again only if the buffer is exhausted | FR-005 |
| A well-formed request followed by a malformed one in the same buffer | The first response is written intact. The second is rejected or the connection closes. Bytes of the bad request are discarded | FR-018 |
| Client disconnect during read or write | That connection alone is dropped. No other connection receives its bytes | FR-019 |
| Incomplete head or body with no new bytes for 60 seconds | Close. No response is built from the partial head | FR-014 |

## Idle and disconnect

The idle deadline runs only while the connection is waiting for the rest of an incomplete message. It does not fire during the handler or during a write of a complete response. A peer reset at any time moves that connection to `closing`.

## Status codes used by the library

| Code | When |
|------|------|
| 100 | Granted `Expect: 100-continue` |
| 400 | Contradictory or illegal framing, missing `Host`, bad version that can still be answered |
| 405 | Method outside GET, HEAD, POST, framing intact |
| 408 | Not used for the idle close. The idle path closes with no status, because the request is incomplete |
| 413 | Body over the limit |
| 417 | Unsupported expectation |
| 431 | Header block over the limit |

Handler-chosen statuses are passed through unchanged when framing succeeded.
