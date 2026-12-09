<h1 align="center">bolt</h1>

<p align="center">
<b>Serve HTTP from one handler.</b>
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/License-Apache--2.0-blue.svg" /></a>
  <a href="https://ziglang.org/download/"><img alt="Zig 0.16.0" src="https://img.shields.io/badge/zig-0.16.0-f7a41d.svg" /></a>
</p>

<p align="center">
<a href="https://dbrrt.github.io/bolt/">Docs</a> ·
<a href="#install">Install</a> ·
<a href="#quick-start">Quick start</a> ·
<a href="#usage">Usage</a> ·
<a href="#build-from-source">Build from source</a> ·
<a href="#benchmarks">Benchmarks</a>
</p>

You pass an IPv4 address, a port, and a handler to `Server.init`. bolt calls that handler when the bytes are one HTTP request, and answers 400 without calling it when they are not. The port speaks HTTP/1.1 and HTTP/2 in the clear (`http://` or `curl --http2-prior-knowledge`); a TLS handshake is closed.

`build.zig.zon` is version `0.0.1`. `zig fetch --save` pins the commit it resolves.

## Install

**Zig** 0.16.0 (`zig` on `PATH`). Tasks use [moon](https://moonrepo.dev) 2.6.8 (`moon` on `PATH`). With [proto](https://moonrepo.dev/proto), `.prototools` selects both.

```bash
zig fetch --save git+https://github.com/dbrrt/bolt.git
```

```zig
const bolt_dep = b.dependency("bolt", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("bolt", bolt_dep.module("bolt"));
```

A checkout can use `.bolt = .{ .path = "../bolt" }` instead of a fetch.

## Quick start

```zig
const std = @import("std");
const bolt = @import("bolt");

fn handler(req: *const bolt.Request, resp: *bolt.Response) void {
    if (std.mem.eql(u8, req.target, "/plaintext")) {
        resp.setHeader("content-type", "text/plain; charset=utf-8") catch {};
        resp.body = "Hello, World!";
        return;
    }

    if (std.mem.eql(u8, req.target, "/document")) {
        resp.setHeader("content-type", "application/json") catch {};
        resp.body = resp.formatBody("{{\"message\":\"{s}\"}}", .{"Hello, World!"});
        return;
    }

    resp.status = 404;
    resp.body = "not found\n";
}

pub fn main() !void {
    var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{});
    try server.run();
}
```

`run` binds and blocks.

```bash
moon run dev
curl -sS http://127.0.0.1:8080/plaintext
curl -sS http://127.0.0.1:8080/document
```

`GET /plaintext` returns `Hello, World!`. `GET /document` returns `{"message":"Hello, World!"}`. Any other path is 404. The same server, without moon: `zig build run -Doptimize=ReleaseFast -- --address 127.0.0.1 --port 8080`.

## Usage

| Name | What it does |
| --- | --- |
| `Server` | Bind an IPv4 address, run one worker per CPU, stop from another thread |
| `Request` | Method, target, version, headers, and the decoded body |
| `Response` | Status, up to 32 headers, body, and an optional close |
| `Router` | Comptime routes with `:param` and `*wildcard` segments |
| `Limits` | Header size, body size, idle timeout, worker count, extended methods, HTTP/3, and gRPC |
| `Backend` | `auto`, `poll`, `kqueue`, or `io_uring` |
| `protobuf` | Read and write fields in the caller's buffer. A struct with `proto` generates encode and decode |

```text
fn handle(req: *const bolt.Request, resp: *bolt.Response) void
```

| Call | What it does |
| --- | --- |
| `run` | Bind and block |
| `listen` | Return `error.BadAddress` or `error.AddressInUse` when the port cannot be taken |
| `stop` | From another thread, make `run` return |

Request bytes stay valid until the handler returns. Keep-alive, pipelining, chunked bodies, and `Expect: 100-continue` work on this listener.

| Call | What it does |
| --- | --- |
| `req.header(name)` | Case-insensitive header lookup |
| `req.path()` | Target with the query removed |
| `req.query()` | Raw query when present |

bolt writes the status line, headers, `Content-Length` or `Transfer-Encoding: chunked`, and `Connection`. Header values and `resp.body` must still be valid for that copy.

| Call | What it does |
| --- | --- |
| `setHeader` | Add a header. The 33rd returns `error.TooManyHeaders` and the connection closes |
| `formatBody` | Write the body into a 512-byte buffer. A format that does not fit hits `unreachable` |

`Router` matches a static segment, then `:param`, then a trailing `*wildcard`. With default limits the handler sees `GET`, `HEAD`, and `POST`.

| Case | What happens |
| --- | --- |
| `HEAD` on a `GET` route | Runs the `GET` handler |
| Unknown path | 404 |
| Known path, wrong method | 405 |

| Status | When |
| --- | --- |
| 400 | The bytes are not one HTTP message ([framing](specs/001-fast-http-library/contracts/framing.md)) |
| 405 | Method |
| 413 | Body |
| 417 | Expectation |
| 431 | Headers |

Handler contract: [`specs/001-fast-http-library/contracts/public-api.md`](specs/001-fast-http-library/contracts/public-api.md).

### Configuration

| Field | Default | Purpose |
| --- | --- | --- |
| `max_head_len` | 8,192 | Maximum header block |
| `max_body_len` | 1,048,576 | Maximum body, after chunked decoding |
| `idle_timeout_ms` | 60,000 | Close a connection idle this long |
| `workers` | one per CPU | `null` uses the CPU count, capped at 128 |
| `allow_extended_methods` | `false` | Also accept `PUT`, `DELETE`, `OPTIONS`, and `PATCH` |
| `max_concurrent_streams` | 128 | Advertised `SETTINGS_MAX_CONCURRENT_STREAMS`, clamped at 128 |
| `http3` | `false` | Bind UDP. The default listener stays TCP ([spec](specs/004-http3-quic/spec.md)) |
| `http3_cert_pem` | empty | Caller-owned ECDSA P-256 PEM. Required when `http3` is set |
| `http3_key_pem` | empty | Caller-owned PEM. Must match the certificate |
| `grpc` | `false` | Decode a unary gRPC message. Does not bind a socket |

When `http3` is set, `listen` returns `error.Crypto` if the certificate is missing, not PEM, not ECDSA P-256, or does not match the key.

`server.backend` defaults to `auto`: `kqueue` on macOS, `io_uring` on Linux, `poll` elsewhere.

| Flag | Default | What it does |
| --- | --- | --- |
| `--address` | `127.0.0.1` | Bind address |
| `--port` | `8080` | Bind port |
| `--backend` | `auto` | `auto`, `poll`, `kqueue`, or `io_uring` |
| `--http3` | off | Serve HTTP/3. The default listener stays TCP |
| `--grpc` | off | Serve unary gRPC |

## Build from source

**Zig** 0.16.0, the `minimum_zig_version` in `build.zig.zon`. Run the tasks with moon 2.6.8.

| Task | Description |
| --- | --- |
| `moon run build` | Debug build. Installs under `zig-out/debug` |
| `moon run build-release` | ReleaseFast build. Installs bolt and bolt-bench under `zig-out/release` |
| `moon run dev -- [address] [port]` | ReleaseFast example server. Defaults to `127.0.0.1:8080` |
| `moon run dev-fastify -- [address] [port]` | fastify 5.12.8. Defaults to `127.0.0.1:8081` |
| `moon run dev-rust -- [address] [port]` | axum 0.8.9. Defaults to `127.0.0.1:8082` |
| `moon run dev-c -- [address] [port]` | C server. Defaults to `127.0.0.1:8083` |
| `moon run dev-cpp -- [address] [port]` | C++ server. Defaults to `127.0.0.1:8084` |
| `moon run bench -- [connections] [warmup] [duration]` | HTTP/1.1 sample against the C and C++ servers, axum, and fastify. Defaults to 64, 1, 3 |
| `moon run bench-h2 -- [connections] [warmup] [duration]` | Cleartext HTTP/2 sample against the C++ server, axum, node:http2, and fastify. Defaults to 64, 1, 3 |
| `moon run bench-h3 -- [connections] [warmup] [duration]` | HTTP/3 handshake sample against quic-go. Defaults to 64, 1, 3 |
| `moon run bench-grpc -- [connections] [warmup] [duration]` | Cleartext unary gRPC sample against grpc-go, tonic, and @grpc/grpc-js. Defaults to 64, 1, 3 |
| `moon run test` | Framing, pipelining, keep-alive, chunked bodies, smuggling rejection |
| `moon run rank` | Linux ranking report ([contract](specs/001-fast-http-library/contracts/ranking.md)) |

## Benchmarks

A cell is req/s from one local run on this Apple Silicon machine (12 cores) for a 200 `Hello, World!` (gRPC also `grpc-status: 0`); quic-go recorded 1 error, and these samples are not a ranking.

<details name="proto" open>
<summary>HTTP/1 · <code>moon run bench</code></summary>

| Target | plain keep | doc keep | plain pipe | doc pipe |
| --- | ---: | ---: | ---: | ---: |
| **bolt** | **188,265** | **182,892** | **1,461,880** | **1,468,549** |
| C++ | 168,425 | 170,499 | 1,365,197 | 1,145,579 |
| C | 176,162 | 167,127 | 1,173,440 | 1,080,805 |
| axum 0.8.9 | 164,447 | 161,968 | 752,147 | 753,467 |
| fastify 5.12.8 | 99,756 | 97,281 | 148,000 | 152,795 |

</details>
<details name="proto">
<summary>HTTP/2 · <code>moon run bench-h2</code></summary>

| Target | keep | 8 streams |
| --- | ---: | ---: |
| **bolt** | **185,905** | **1,444,835** |
| C++ | 173,362 | 1,412,563 |
| axum 0.8.9 | 158,257 | 624,941 |
| node:http2 | 87,543 | 174,536 |
| fastify 5.12.8 | 53,263 | 97,451 |

</details>
<details name="proto">
<summary>HTTP/3 · <code>moon run bench-h3</code> · separate clients</summary>

| Target | handshake |
| --- | ---: |
| **bolt** | **6,831** |
| quic-go 0.54.0 | 5,150 |

</details>
<details name="proto">
<summary>gRPC · <code>moon run bench-grpc</code></summary>

| Target | keep | 8 calls |
| --- | ---: | ---: |
| **bolt** | **179,818** | **1,428,139** |
| tonic 0.14.9 | 160,722 | 365,595 |
| grpc-go 1.85.0 | 141,012 | 421,325 |
| @grpc/grpc-js 1.14.7 | 47,049 | 78,867 |

</details>

## License

[Apache-2.0](LICENSE). Contributions submitted for inclusion in bolt are licensed as Apache-2.0, with no additional terms.
