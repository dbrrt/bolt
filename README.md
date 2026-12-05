<h1 align="center">bolt</h1>

<p align="center">
<b>HTTP/1.1 server library for Zig — one handler, borrowed request slices, and strict RFC 9110 / RFC 9112 framing.</b>
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/License-Apache--2.0-blue.svg" /></a>
  <a href="https://ziglang.org/download/"><img alt="Zig 0.16.0" src="https://img.shields.io/badge/zig-0.16.0-f7a41d.svg" /></a>
</p>

<p align="center">
<a href="#install">Install</a> ·
<a href="#quick-start">Quick start</a> ·
<a href="#usage">Usage</a> ·
<a href="#build-from-source">Build from source</a> ·
<a href="#benchmarks">Benchmarks</a>
</p>

[bolt](https://github.com/dbrrt/bolt) takes an IPv4 address, a port, and a handler. Parsing and writing use buffers the connection already owns. Linux uses `io_uring`, macOS uses `kqueue`, and other targets use `poll`. Keep-alive, pipelining, chunked bodies, and `Expect: 100-continue` are implemented. Ambiguous framing is rejected before the handler runs.

The same listener serves HTTP/1.1 and cleartext prior-knowledge HTTP/2. A TLS client hello on that port is refused. `zig build rank` is still the four HTTP/1.1 workloads. `zig build rank -- --protocol h2` prints an HTTP/2 measurement and is not a speed claim. HTTP/3 over QUIC is specified and is the next wave to implement ([spec](specs/004-http3-quic/spec.md)). After it: TCP TLS ([spec](specs/005-tcp-tls/spec.md)), a client ([spec](specs/006-client-api/spec.md)), and QUIC extensions ([spec](specs/007-quic-extensions/spec.md)). Unary gRPC on cleartext HTTP/2 and, once HTTP/3 can send trailers, on QUIC is specified ([spec](specs/008-grpc/spec.md)) and is not implemented.

`build.zig.zon` is version `0.0.0`. `zig fetch --save` pins the commit it resolves.

## Install

**Zig** 0.16.0 (`zig` on `PATH`).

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

`run` binds and blocks. `listen` returns `error.BadAddress` or `error.AddressInUse` when the port cannot be taken. `stop`, from another thread, makes `run` return.

```bash
just dev
curl -sS http://127.0.0.1:8080/plaintext
curl -sS http://127.0.0.1:8080/document
```

`GET /plaintext` returns `Hello, World!`. `GET /document` returns `{"message":"Hello, World!"}`. Any other path is 404. Without just: `zig build run -Doptimize=ReleaseFast -- --address 127.0.0.1 --port 8080`.

## Usage

| Name | What it does |
| --- | --- |
| `Server` | Bind an IPv4 address, run one worker per CPU, stop from another thread |
| `Request` | Method, target, version, headers, and the decoded body |
| `Response` | Status, up to 32 headers, body, and an optional close |
| `Router` | Comptime routes with `:param` and `*wildcard` segments |
| `Limits` | Header size, body size, idle timeout, worker count, extended methods |
| `Backend` | `auto`, `poll`, `kqueue`, or `io_uring` |

```text
fn handle(req: *const bolt.Request, resp: *bolt.Response) void
```

The handler runs only after framing succeeds. bolt then writes the status line, headers, `Content-Length` (or `Transfer-Encoding: chunked`), and `Connection`. Header values and `resp.body` must still be valid for that copy. `formatBody` uses a 512-byte scratch buffer. The 33rd `setHeader` returns `error.TooManyHeaders` and the connection closes. `req.header(name)` is case-insensitive. `req.path()` drops the query. `req.query()` is the raw query when present. Request slices die when the handler returns.

`Router` matches a static segment, then `:param`, then a trailing `*wildcard`. `HEAD` on a `GET` route runs the `GET` handler. An unknown path is 404. A known path with the wrong method is 405. With default limits the handler sees `GET`, `HEAD`, and `POST`. `allow_extended_methods` also admits `PUT`, `DELETE`, `OPTIONS`, and `PATCH`.

Rejected requests are `400` (framing), `405` (method), `413` (body), `417` (expectation), or `431` (headers).

Handler contract: [`specs/001-fast-http-library/contracts/public-api.md`](specs/001-fast-http-library/contracts/public-api.md). Framing: [`specs/001-fast-http-library/contracts/framing.md`](specs/001-fast-http-library/contracts/framing.md).

### Configuration

| Field | Default | Purpose |
| --- | --- | --- |
| `max_head_len` | 8,192 | Maximum header block |
| `max_body_len` | 1,048,576 | Maximum body, after chunked decoding |
| `idle_timeout_ms` | 60,000 | Close a connection idle this long |
| `workers` | one per CPU | `null` uses the CPU count, capped at 128 |
| `allow_extended_methods` | `false` | Also accept `PUT`, `DELETE`, `OPTIONS`, and `PATCH` |

`server.backend` defaults to `auto`: `kqueue` on macOS, `io_uring` on Linux, `poll` elsewhere. The included binary accepts `--address` (`127.0.0.1`), `--port` (`8080`), and `--backend` (`auto`).

## Build from source

**Zig** 0.16.0, the `minimum_zig_version` in `build.zig.zon`. [just](https://github.com/casey/just) is optional.

```bash
zig build
zig build -Doptimize=ReleaseFast
zig build test
```

| Recipe | Description |
| --- | --- |
| `just dev [address] [port]` | ReleaseFast example server. Defaults to `127.0.0.1:8080` |
| `just bench` | Measure bolt, C, C++, Rust (axum), and Fastify on HTTP/1.1 |
| `just bench-h2` | Cleartext HTTP/2 side by side: bolt, Node, C++, Rust (axum), and Fastify. A local measurement, not a ranking claim |
| `zig build test` | Framing, pipelining, keep-alive, chunked bodies, smuggling rejection |
| `zig build rank` | Linux ranking report ([contract](specs/001-fast-http-library/contracts/ranking.md)) |

## Benchmarks

Linux is the ranking platform (`zig build rank`). This table is one local `just bench` on Apple Silicon (12 cores): 64 connections, 1 second warmup, 3 seconds measured. Keep-alive sends one request at a time. Pipeline sends 8 requests per connection. A response counts only as `HTTP/1.1 200` with the expected body.

| Target | `plaintext-keepalive` | `document-keepalive` | `plaintext-pipeline` | `document-pipeline` |
| --- | ---: | ---: | ---: | ---: |
| **bolt** (Zig 0.16) | **206,608 req/s** | **207,515 req/s** | **1,620,096 req/s** | **1,638,301 req/s** |
| C++ (`-O3 -std=c++20`) | 184,427 req/s | 181,082 req/s | 1,433,843 req/s | 1,282,760 req/s |
| C (`-O3 -std=c11`) | 181,181 req/s | 183,045 req/s | 1,356,827 req/s | 1,364,779 req/s |
| Rust (axum + tokio) | 163,269 req/s | 162,234 req/s | 770,016 req/s | 767,669 req/s |
| Fastify (Node 24) | 126,195 req/s | 119,832 req/s | 187,019 req/s | 180,152 req/s |

`just bench-h2` is a local cleartext prior-knowledge HTTP/2 measurement on the same machine and load: 64 connections, 1 second warmup, 3 seconds measured. Keep-alive uses one stream at a time. Multiplex uses 8 streams on the connection. A sample counts only when the status is 200 and the body is `Hello, World!`. This table is not a ranking claim, and `zig build rank` is unchanged.

The C server from `just bench` speaks HTTP/1.1 only. The C++ HTTP/2 server is a specialized prior-knowledge bench server, the same kind of program as the HTTP/1.1 C++ server. Node uses `node:http2`. Fastify listens with `--http2`. Rust is axum with the `http2` feature. Errors on this run were 0. `just bench-h2` also prints p99.

| Target | `h2-plaintext-keepalive` | `h2-plaintext-multiplex` |
| --- | ---: | ---: |
| bolt (Zig 0.16) | 112,758 req/s | 251,629 req/s |
| C++ (`-O3 -std=c++20`) | 127,491 req/s | 247,789 req/s |
| Rust (axum + tokio) | 105,397 req/s | 235,955 req/s |
| Node (`node:http2`) | 79,483 req/s | 177,216 req/s |
| Fastify (Node 24, HTTP/2) | 46,067 req/s | 97,776 req/s |

## License

[Apache-2.0](LICENSE). Contributions submitted for inclusion in bolt are licensed as Apache-2.0, with no additional terms.
