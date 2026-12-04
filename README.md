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

[bolt](https://github.com/dbrrt/bolt) is an HTTP/1.1 server library. You pass an IPv4 address, a port, and a handler. It accepts connections, parses the request, and calls the handler with slices that last until the handler returns.

A live connection parses and writes from buffers it already owns. Linux uses `io_uring`, macOS uses `kqueue`, and other targets use `poll`. Keep-alive, pipelining, chunked bodies, and `Expect: 100-continue` are implemented. Ambiguous framing is rejected before the handler runs. The library has no dependencies beyond Zig.

The package version in `build.zig.zon` is `0.0.0`. `zig fetch --save` pins the commit it resolves.

## Install

**Zig** 0.16.0 (`zig` on `PATH`).

From the project that will import bolt:

```bash
zig fetch --save git+https://github.com/dbrrt/bolt.git
```

`--save` writes the URL and content hash into `build.zig.zon` under the name `bolt`. In `build.zig`:

```zig
const bolt_dep = b.dependency("bolt", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("bolt", bolt_dep.module("bolt"));
```

Source files then use `@import("bolt")`.

A local checkout can use a path dependency instead of a fetch:

```zig
.dependencies = .{
    .bolt = .{ .path = "../bolt" },
},
```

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

`run` binds the address and blocks on the worker threads. `listen` binds first and returns `error.BadAddress` or `error.AddressInUse` when the port cannot be taken. `stop`, called from another thread, makes `run` return.

This repository includes the same two routes as a benchmark server:

```bash
just dev
# or, without just:
zig build run -Doptimize=ReleaseFast -- --address 127.0.0.1 --port 8080
```

```bash
curl -sS http://127.0.0.1:8080/plaintext
curl -sS http://127.0.0.1:8080/document
```

`GET /plaintext` returns `Hello, World!` as `text/plain; charset=utf-8`. `GET /document` formats `{"message":"Hello, World!"}` on every request. Any other path returns 404.

## Usage

| Name | What it does |
| --- | --- |
| `Server` | Bind an IPv4 address, run one worker per CPU, stop from another thread |
| `Request` | Method, target, version, headers, and the decoded body |
| `Response` | Status, up to 32 headers, body, and an optional close |
| `Router` | Comptime routes with `:param` and `*wildcard` segments |
| `Limits` | Header size, body size, idle timeout, worker count, extended methods |
| `Backend` | `auto`, `poll`, `kqueue`, or `io_uring` |

Handler contract: [`specs/001-fast-http-library/contracts/public-api.md`](specs/001-fast-http-library/contracts/public-api.md). Framing rules: [`specs/001-fast-http-library/contracts/framing.md`](specs/001-fast-http-library/contracts/framing.md).

### Handler

```text
fn handle(req: *const bolt.Request, resp: *bolt.Response) void
```

The handler runs only after framing succeeds. It sets `resp.status` (100–599, default 200), headers, `resp.body`, and optionally `resp.close`. bolt writes the status line, `Content-Length`, and `Connection`.

Header names and `resp.body` are copied after the handler returns. Point them at string literals, at the buffer from `formatBody`, or at bytes that already live in the request. `formatBody` writes a 512-byte scratch buffer, and the formatted text has to fit. `setChunkedChunks` encodes a chunked body into that same scratch and switches the response to `Transfer-Encoding: chunked`.

`req.header(name)` is case-insensitive and returns the first value. `req.path()` is the target without the query string. `req.query()` is the raw query, when one is present. Request slices are invalid after the handler returns.

`setHeader` accepts 32 headers. The 33rd fails with `error.TooManyHeaders` and the connection closes. A panic in the handler fails that worker. Malformed requests never reach the handler.

### Routing

```zig
fn hello(req: *const bolt.Request, resp: *bolt.Response, params: *const bolt.Params) void {
    _ = req;
    const name = params.get("name") orelse "world";
    resp.setHeader("content-type", "text/plain; charset=utf-8") catch {};
    resp.body = resp.formatBody("Hello, {s}!\n", .{name});
}

const App = bolt.Router(&.{
    bolt.Route.get("/hello/:name", hello),
});

pub fn main() !void {
    var server = bolt.Server.init("127.0.0.1", 8080, &App.handler, .{});
    try server.run();
}
```

Static segments, `:param`, and a trailing `*wildcard` are matched in that order. `HEAD` on a `GET` route runs the `GET` handler. An unknown path is 404. A known path with another method is 405.

`Route.get`, `head`, `post`, `put`, `delete`, `options`, and `patch` build routes. `PUT`, `DELETE`, `OPTIONS`, and `PATCH` reach the router when `allow_extended_methods` is true. With the default limits, `GET`, `HEAD`, and `POST` are the methods the handler sees.

### What bolt writes

After the handler returns, bolt sends one response:

- The status line for `resp.status`.
- Headers, in the order `setHeader` was called.
- `Content-Length` from the body length. For `HEAD`, the length is the length of `resp.body` and the body bytes are omitted. A chunked body sends `Transfer-Encoding: chunked` instead.
- `Connection: close` for HTTP/1.0, a request that asked to close, `resp.close`, or a rejected request. Otherwise `Connection: keep-alive`.
- The body bytes, except for `HEAD`.

Rejected requests are answered by the library: `400` for bad framing, `405` for a method outside the allowed set, `413` for a body over the limit, `417` for a failed expectation, and `431` for a header block over the limit. An HTTP/2 connection preface is rejected. Each worker binds the same address; platforms with `SO_REUSEPORT` share the port across workers. A worker starts with 512 connection slots and can grow that slab to 16,384.

## Configuration

Limits replace the defaults for one server. Pass `.{}` to keep them.

| Field | Default | Purpose |
| --- | --- | --- |
| `max_head_len` | 8,192 | Maximum header block. One byte over is rejected |
| `max_body_len` | 1,048,576 | Maximum body, after chunked decoding |
| `idle_timeout_ms` | 60,000 | Close a connection that stays idle this long |
| `workers` | one per CPU | Worker threads. `null` uses the CPU count, capped at 128 |
| `allow_extended_methods` | `false` | Also accept `PUT`, `DELETE`, `OPTIONS`, and `PATCH` |

`server.backend` defaults to `auto`: `kqueue` on macOS, `io_uring` on Linux, and `poll` elsewhere. `kqueue` off macOS and `io_uring` off Linux run the `poll` loop.

The included `bolt` binary:

| Flag | Default |
| --- | --- |
| `--address` | `127.0.0.1` |
| `--port` | `8080` |
| `--backend` | `auto` (`poll`, `kqueue`, or `io_uring`) |

## Build from source

**Zig** 0.16.0, the version in `build.zig.zon` (`minimum_zig_version`).

Optional: [just](https://github.com/casey/just) for the recipes below.

```bash
zig build
zig build -Doptimize=ReleaseFast
zig build run -- --help
zig build test
```

| Recipe | Description |
| --- | --- |
| `just dev [address] [port]` | ReleaseFast example server. Defaults to `127.0.0.1:8080` |
| `just bench` | Build bolt, C, C++, Rust (axum), and Fastify, then measure all four workloads |
| `zig build test` | RFC framing, pipelining, keep-alive, chunked bodies, and smuggling rejection |
| `zig build rank` | Linux ranking report. See [`specs/001-fast-http-library/contracts/ranking.md`](specs/001-fast-http-library/contracts/ranking.md) |

`zig build` installs `bolt`, `bolt-bench`, and `bolt-rank` into `zig-out/bin`. `zig build test` is the conformance suite.

Repository map: `src/root.zig` (public exports), `src/server.zig` (`Server`, workers, listen), `src/conn.zig` (`Request` and the connection loop), `src/parse.zig` (framing; header-end search is a 16-byte vector scan), `src/response.zig` (`Response`), `src/router.zig` (`Router`), `src/io_linux.zig`, `src/io_macos.zig`, `src/io_poll.zig`, `src/main.zig` (example server). Comparison servers live under `bench/`.

## Benchmarks

Linux is the ranking platform. Run `zig build rank` there. The table below is one local `just bench` run on Apple Silicon (12 cores): 64 connections, 1 second of warmup, 3 seconds measured. Keep-alive workloads send one request at a time. Pipeline workloads send 8 requests per connection. The client counts a response only when it is `HTTP/1.1 200` with the expected body. Re-run `just bench` to measure the tree you have.

| Target | `plaintext-keepalive` | `document-keepalive` | `plaintext-pipeline` | `document-pipeline` |
| --- | ---: | ---: | ---: | ---: |
| **bolt** (Zig 0.16) | **206,608 req/s** | **207,515 req/s** | **1,620,096 req/s** | **1,638,301 req/s** |
| C++ (`-O3 -std=c++20`) | 184,427 req/s | 181,082 req/s | 1,433,843 req/s | 1,282,760 req/s |
| C (`-O3 -std=c11`) | 181,181 req/s | 183,045 req/s | 1,356,827 req/s | 1,364,779 req/s |
| Rust (axum + tokio) | 163,269 req/s | 162,234 req/s | 770,016 req/s | 767,669 req/s |
| Fastify (Node 24) | 126,195 req/s | 119,832 req/s | 187,019 req/s | 180,152 req/s |

## FAQ

**What is bolt?**
An HTTP/1.1 server library for Zig. You supply a handler. bolt accepts connections, checks framing, and writes the response.

**How do I add it to a project?**
`zig fetch --save git+https://github.com/dbrrt/bolt.git`, then `b.dependency("bolt", ...)` and `addImport` as in [Install](#install). Zig 0.16.0 is required.

**Which requests reach my handler?**
`GET`, `HEAD`, and `POST` that pass framing. `PUT`, `DELETE`, `OPTIONS`, and `PATCH` do too when `allow_extended_methods` is true. The body on `req.body` is the decoded payload. Chunk framing stays inside the library.

**How long are request slices valid?**
Until the handler returns. Copy anything you need to keep. Response header values and `resp.body` must still be valid when bolt copies them after the handler returns.

**How do I measure it?**
`just bench` on a checkout compares bolt with the C, C++, Rust, and Fastify servers in `bench/`. `zig build rank` is the Linux ranking run.

**What is the license?**
[Apache-2.0](LICENSE).

## License

[Apache-2.0](LICENSE)

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in bolt by you shall be licensed as Apache-2.0, without any additional terms or conditions.
