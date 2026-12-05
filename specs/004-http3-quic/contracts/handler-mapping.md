# Contract: Handler Mapping

HTTP/3 uses the handler from [`specs/001-fast-http-library/contracts/public-api.md`](../../001-fast-http-library/contracts/public-api.md).

## Turning it on

```zig
var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{
    .http3 = true,
    .http3_cert_pem = cert_pem,
    .http3_key_pem = key_pem,
});
try server.listen();
```

`cert_pem` and `key_pem` are PEM bytes for an ECDSA P-256 certificate and its key. They must remain valid until the server stops. `listen` fails if `http3` is true and either slice is empty, not PEM, not ECDSA P-256, or the key does not match the certificate.

Default `Limits` leave `http3` false. `Server.init` without those fields does not bind UDP.

## Migration

`Version` gains `http_3`. If wave 003 has landed, the enum is `http_1_0`, `http_1_1`, `http_2`, `http_3`. If it has not, the new tag is still `http_3` and `http_2` is absent. Exhaustive switches need a new arm. `build.zig.zon` stays `0.0.0` until a numbered release, which is MAJOR relative to a build from before the new tag.

## What the handler sees

| HTTP/3 | `Request` |
| --- | --- |
| `:method` | `method` |
| `:path` | `target` |
| `:authority` | `header("host")` |
| `:scheme` | Must be `https`. Not copied into `headers` |
| Ordinary headers | `headers` |
| DATA payload | `body` |
| — | `version = .http_3` |

The handler runs once per well-formed request, one call at a time on the connection, after the body is complete. Slices follow the HTTP/1.1 lifetime: valid until the handler returns. Response header values and `resp.body` stay readable until the server finishes the write.

## What the handler sets

| Field | On the wire |
| --- | --- |
| `resp.status` | `:status` |
| `setHeader` | QPACK field section, up to 32 headers |
| `resp.body` | HTTP/3 DATA on that stream |
| `setChunkedChunks` | Decoded bytes as HTTP/3 DATA |
| `resp.close` | Finish the response, then close the QUIC connection |
| HEAD | Headers and content length, no DATA payload |

`connection` and `transfer-encoding` are not written. A 33rd header fails with `error.TooManyHeaders` and closes the connection.

Methods match HTTP/1.1, including `allow_extended_methods`. A disallowed method on a valid field section gets a 405 on that stream. The QUIC connection stays up.
