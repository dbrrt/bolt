# Contract: Handler Mapping

HTTP/2 uses the handler from [`specs/001-fast-http-library/contracts/public-api.md`](../../001-fast-http-library/contracts/public-api.md). This file records only what changes.

## Migration

`Version` in `src/parse.zig` gains `http_2`.

```zig
pub const Version = enum {
    http_1_0,
    http_1_1,
    http_2,
};
```

A `switch` on `req.version` that lists both existing tags and has no `else` must add `http_2`. Code that does not switch on `version` does not change. `build.zig.zon` stays `0.0.0` until a numbered release. That release is MAJOR relative to a build from before this tag, because the enum grew.

`Limits` gains one field with a default:

```zig
max_concurrent_streams: u32 = 128,
```

`Server.init(address, port, handler, limits)` is unchanged. HTTP/2 prior knowledge is served on that socket.

## What the handler sees

| HTTP/2 | `Request` |
| --- | --- |
| `:method` | `method` |
| `:path` | `target` (`path()` and `query()` apply) |
| `:authority` | `header("host")` |
| `:scheme` | Not a header. Must be `http`. Any other value refuses the stream |
| Ordinary headers | `headers`, names lowercased as HPACK delivers them |
| `DATA` payload | `body` |
| — | `version = .http_2` |
| — | `keep_alive = true` while the connection is accepting new streams |

Pseudo-headers are not entries in `headers`.

The handler runs only after the header block checks in [data-model.md](../data-model.md) pass and the body is complete. It runs once per stream, and only one call is active on the connection.

Slices are valid until the handler returns. The same rule as HTTP/1.1 applies to response header values and `resp.body`: they must stay readable until the server finishes writing.

## What the handler sets

| Field | On the wire |
| --- | --- |
| `resp.status` | `:status` |
| `setHeader` pairs | HPACK headers, in call order, up to 32 |
| `resp.body` | `DATA` frames, split at 16,384 bytes |
| `setChunkedChunks` | The decoded bytes as `DATA`. No `Transfer-Encoding` |
| `resp.close` | `GOAWAY` after in-flight responses, then close |
| HEAD | `Content-Length` from the body length, no `DATA` payload |

These are stripped if the handler set them, and are not generated: `connection`, `transfer-encoding`, `keep-alive`. `content-length` is generated from the body length for a non-empty or HEAD response.

A 33rd header still fails with `error.TooManyHeaders` and the connection closes (`GOAWAY` then close).

## Methods

`GET`, `HEAD`, and `POST` reach the handler. `PUT`, `DELETE`, `OPTIONS`, and `PATCH` do too when `allow_extended_methods` is true. Anything else gets a 405 response on that stream when the header block itself was valid. The connection stays up.

## Errors the handler does not see

Framing, compression, and limit failures in [framing.md](./framing.md) do not call the handler. They reset the stream or the connection.
