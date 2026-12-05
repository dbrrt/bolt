# Data Model: Client API

## Protocol

| Tag | Behavior |
|-----|----------|
| `http1` | HTTP/1.1 request and response. Default |
| `h2c` | Cleartext prior-knowledge HTTP/2. One stream at a time |
| `https` | `error.ProtocolUnavailable` before connect |
| `http3` | `error.ProtocolUnavailable` before connect |

## Request

| Field | Rule |
|-------|------|
| method | Token the caller sends. The server applies its own method policy |
| target | Origin-form path, sent as the request target |
| headers | Caller list. Names the caller set are sent. The client does not add `cookie` |
| body | Caller bytes. Empty is no body. HTTP/1.1 sends `content-length` when the body is non-empty |

## Response

| Field | Rule |
|-------|------|
| status | Integer from the status line or `:status`. Absent when the call fails first |
| headers | Valid until the next request on that connection or until close |
| body | Sub-slice of the caller buffer. Length must match content-length or the HTTP/2 data that ended the stream |

## Connection

| State | Meaning |
|-------|---------|
| `idle` | Connected, no request in flight, reuse allowed |
| `busy` | A request is in flight. A second call fails |
| `closed` | Peer closed or the caller closed. Reuse fails until the caller connects again |

A response with `connection: close`, an HTTP/1.1 close, or an HTTP/2 goaway moves the connection to `closed` after the body is delivered. A stall past the deadline moves it to `closed` and fails the call.

## Limits

| Limit | Default | Rule |
|-------|---------|------|
| header bytes | 8,192 | A larger response header block fails |
| body bytes | 1,048,576 and the caller buffer, whichever is smaller | Over the limit fails. The call does not write past the buffer |
| deadline | caller-provided milliseconds | Poll timeout is the time remaining |

## What this wave does not store

A cookie jar, a redirect chain, a connection pool, or HTTP/2 stream concurrency.
