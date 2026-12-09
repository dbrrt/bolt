<h1 align="center">bolt</h1>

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
| **bolt** | **188,265** | **182,892** | **1,461,880** | **1,468,549** |
| axum 0.8.9 | 164,447 | 161,968 | 752,147 | 753,467 |
| fastify 5.12.8 | 99,756 | 97,281 | 148,000 | 152,795 |

</details>
<details name="proto">
<summary>HTTP/2 · <code>moon run bolt:bench-h2</code></summary>

| Target | keep | 8 streams |
| --- | ---: | ---: |
| **bolt** | **185,905** | **1,444,835** |
| axum 0.8.9 | 158,257 | 624,941 |
| fastify 5.12.8 | 53,263 | 97,451 |

</details>
<details name="proto">
<summary>HTTP/3 · <code>moon run bolt:bench-h3</code> · separate clients · quic-go recorded 1 error</summary>

| Target | handshake |
| --- | ---: |
| **bolt** | **6,831** |
| quic-go 0.54.0 | 5,150 |

</details>
<details name="proto">
<summary>gRPC · <code>moon run bolt:bench-grpc</code> · grpc-status 0</summary>

| Target | keep | 8 calls |
| --- | ---: | ---: |
| **bolt** | **175,987** | **1,403,259** |
| tonic 0.14.9 | 153,072 | 365,531 |
| grpc-go 1.85.0 | 133,986 | 411,696 |
| kotlinx-rpc 0.11.0-grpc-190 | 55,568 | 64,339 |
| @grpc/grpc-js 1.14.7 | 45,077 | 70,227 |

</details>

## License

[Apache-2.0](LICENSE). Contributions submitted for inclusion in bolt are licensed as Apache-2.0, with no additional terms.
