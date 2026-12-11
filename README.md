<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="apps/site/public/logo-dark.svg">
    <img src="apps/site/public/logo.svg" alt="bolt" width="220">
  </picture>
</h1>

<p align="center">
<b>Blazing fast HTTP and gRPC framework for Zig</b>
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/License-Apache--2.0-blue.svg" /></a>
  <a href="https://ziglang.org/download/"><img alt="Zig 0.16.0" src="https://img.shields.io/badge/zig-0.16.0-f7a41d.svg" /></a>
</p>

<p align="center">
<a href="https://dbrrt.github.io/bolt/">Docs</a> ·
<a href="#install">Install</a> ·
<a href="#features">Features</a> ·
<a href="#quick-start">Quick start</a> ·
<a href="#build-from-source">Build from source</a> ·
<a href="#benchmarks">Benchmarks</a> ·
<a href="#license">License</a>
</p>

```zig
const std = @import("std");
const bolt = @import("bolt");

fn handler(req: *const bolt.Request, resp: *bolt.Response) void {
    if (!std.mem.eql(u8, req.target, "/plaintext")) {
        resp.status = 404;
        return;
    }
    resp.setHeader("content-type", "text/plain; charset=utf-8") catch {};
    resp.body = "Hello, World!";
}

pub fn main() !void {
    var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{});
    try server.run();
}
```

## Install

Zig 0.16.0. The [install guide](https://dbrrt.github.io/bolt/guide/#install) uses this fetch.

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

## Features

- HTTP/1.1 and HTTP/2 answer on the port you bind.
- HTTP/3 answers when you bring a certificate.
- A unary gRPC call answers when you turn it on.
- A route takes a parameter or a trailing wildcard.
- App runs middleware, then the route. `resp.html` is a page. `resp.json` is an API body.

## Docs

[https://dbrrt.github.io/bolt/](https://dbrrt.github.io/bolt/)

## Quick start

The example server answers `GET /plaintext` with `Hello, World!`.

Run

```bash
moon run bolt:dev
```

Request

```bash
curl -sS http://127.0.0.1:8080/plaintext
```

## Build from source

Clone the repo. Tasks use Zig 0.16.0 and moon 2.6.8.

| Task | Description |
| --- | --- |
| `moon run bolt:build` | Debug build. Installs under `zig-out/debug` |
| `moon run bolt:build-release` | ReleaseFast build. Installs bolt and bolt-bench under `zig-out/release` |
| `moon run bolt:dev -- [address] [port]` | Example server. Defaults to `127.0.0.1:8080` |
| `moon run bolt:dev-fastify -- [address] [port]` | fastify 5.12.8. Defaults to `127.0.0.1:8081` |
| `moon run bolt:dev-rust -- [address] [port]` | axum 0.8.9. Defaults to `127.0.0.1:8082` |
| `moon run bolt:dev-c -- [address] [port]` | C server. Defaults to `127.0.0.1:8083` |
| `moon run bolt:dev-cpp -- [address] [port]` | C++ server. Defaults to `127.0.0.1:8084` |
| `moon run bolt:bench -- [connections] [warmup] [duration]` | HTTP/1.1 sample. Defaults to 64, 1, 3 |
| `moon run bolt:bench-h2 -- [connections] [warmup] [duration]` | HTTP/2 sample. Defaults to 64, 1, 3 |
| `moon run bolt:bench-h3 -- [connections] [warmup] [duration]` | HTTP/3 sample. Defaults to 64, 1, 3 |
| `moon run bolt:bench-grpc -- [connections] [warmup] [duration]` | gRPC sample. Defaults to 64, 1, 3 |
| `moon run bolt:test` | Tests |
| `moon run bolt:rank` | Linux ranking report |

## Benchmarks

A cell is requests per second from one local run of a 200 `Hello, World!`, and these samples are not a ranking.

<details name="proto" open>
<summary>HTTP/1 · <code>moon run bolt:bench</code></summary>

| Target | plain keep | doc keep | plain pipe | doc pipe |
| --- | ---: | ---: | ---: | ---: |
| **bolt** | **176,241** | **179,933** | **1,417,304** | **1,397,117** |
| axum 0.8.9 | 167,086 | 167,194 | 762,573 | 768,819 |
| actix-web 4.22.0 | 155,268 | 154,933 | 1,203,752 | 1,213,744 |
| fasthttp 1.82.0 | 148,989 | 148,533 | 1,189,925 | 1,210,368 |
| fastify 5.12.8 | 107,554 | 103,726 | 166,531 | 161,107 |

</details>
<details name="proto">
<summary>HTTP/2 · <code>moon run bolt:bench-h2</code></summary>

| Target | keep | 8 streams |
| --- | ---: | ---: |
| **bolt** | **177,586** | **1,408,565** |
| actix-web 4.22.0 | 158,215 | 1,303,275 |
| axum 0.8.9 | 149,052 | 703,472 |
| x/net/http2 0.64.0 | 102,431 | 186,461 |
| fastify 5.12.8 | 53,632 | 102,571 |

</details>
<details name="proto">
<summary>HTTP/3 · <code>moon run bolt:bench-h3</code> · separate clients · quic-go recorded 1 error</summary>

| Target | handshake |
| --- | ---: |
| **bolt** | **3,080** |
| quic-go 0.59.1 | 1,032 |
| quinn 0.11.12 | 683 |
| aioquic 1.9.3 | 318 |

</details>
<details name="proto">
<summary>gRPC · <code>moon run bolt:bench-grpc</code> · grpc-status 0</summary>

| Target | keep | 8 calls |
| --- | ---: | ---: |
| **bolt** | **182,223** | **1,480,733** |
| tonic 0.14.9 | 160,698 | 369,213 |
| grpc-go 1.85.0 | 139,181 | 432,483 |
| grpc-java 1.81.0 | 90,835 | 92,232 |
| kotlinx-rpc 0.11.0-grpc-190 | 53,282 | 52,144 |
| @grpc/grpc-js 1.14.7 | 40,616 | 76,288 |
| grpcio 1.86.0 | 12,552 | 13,595 |

</details>

## License

[Apache-2.0](LICENSE). Contributions submitted for inclusion in bolt are licensed as Apache-2.0, with no additional terms.
