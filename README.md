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
| **bolt** | **182,075** | **180,168** | **1,416,389** | **1,411,648** |
| axum 0.8.9 | 166,377 | 168,363 | 772,381 | 768,787 |
| actix-web 4.22.0 | 157,580 | 158,827 | 1,221,680 | 1,224,307 |
| fasthttp 1.82.0 | 146,618 | 144,577 | 1,172,576 | 1,169,053 |
| fastify 5.12.8 | 103,740 | 100,737 | 157,691 | 156,384 |

</details>
<details name="proto">
<summary>HTTP/2 · <code>moon run bolt:bench-h2</code></summary>

| Target | keep | 8 streams |
| --- | ---: | ---: |
| **bolt** | **184,463** | **1,353,733** |
| axum 0.8.9 | 152,914 | 690,165 |
| actix-web 4.22.0 | 145,153 | 1,142,413 |
| x/net/http2 0.64.0 | 92,473 | 158,901 |
| fastify 5.12.8 | 47,782 | 97,024 |

</details>
<details name="proto">
<summary>HTTP/3 · <code>moon run bolt:bench-h3</code> · separate clients · quic-go recorded 1 error</summary>

| Target | handshake |
| --- | ---: |
| **bolt** | **5,590** |
| quic-go 0.59.1 | 4,248 |
| quinn 0.11.12 | 1,522 |
| aioquic 1.9.3 | 340 |

</details>
<details name="proto">
<summary>gRPC · <code>moon run bolt:bench-grpc</code> · grpc-status 0</summary>

| Target | keep | 8 calls |
| --- | ---: | ---: |
| **bolt** | **182,377** | **1,426,659** |
| tonic 0.14.9 | 148,772 | 344,576 |
| grpc-go 1.85.0 | 132,501 | 377,256 |
| grpc-java 1.81.0 | 68,478 | 69,453 |
| kotlinx-rpc 0.11.0-grpc-190 | 49,711 | 54,029 |
| @grpc/grpc-js 1.14.7 | 41,310 | 73,813 |
| grpcio 1.86.0 | 11,810 | 10,195 |

</details>

## License

[Apache-2.0](LICENSE). Contributions submitted for inclusion in bolt are licensed as Apache-2.0, with no additional terms.
