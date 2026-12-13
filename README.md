<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="apps/site/public/logo-dark.svg">
    <img src="apps/site/public/logo.svg" alt="bolt" width="220">
  </picture>
</h1>

<p align="center">
<b>HTTP/1.1, HTTP/2, HTTP/3, and gRPC from one handler, in Zig.</b><br>
QUIC and TLS 1.3 included. No OpenSSL, no dependencies. 1.5 M requests per second.
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/License-Apache--2.0-blue.svg" /></a>
  <a href="https://ziglang.org/download/"><img alt="Zig 0.16.0" src="https://img.shields.io/badge/zig-0.16.0-f7a41d.svg" /></a>
  <a href="https://github.com/dbrrt/bolt/releases"><img alt="Release" src="https://img.shields.io/github/v/release/dbrrt/bolt" /></a>
</p>

<p align="center">
<a href="https://dbrrt.github.io/bolt/">Docs</a> ·
<a href="#benchmarks">Benchmarks</a> ·
<a href="#install">Install</a> ·
<a href="#usage">Usage</a> ·
<a href="#under-the-hood">Under the hood</a>
</p>

```zig
const bolt = @import("bolt");

fn handler(_: *const bolt.Request, resp: *bolt.Response) void {
    resp.body = "Hello, World!";
}

pub fn main() !void {
    var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{});
    try server.run();
}
```

That server answers HTTP/1.1 and HTTP/2. A certificate adds HTTP/3. `.tls = true` adds TLS 1.3 on TCP. `.grpc = true` adds gRPC.

## Why bolt

- **One handler, four protocols.** HTTP/1.1 and HTTP/2 share the TCP port. HTTP/3 takes the same port over UDP. gRPC rides on HTTP/2 and HTTP/3.
- **QUIC and TLS 1.3 in Zig.** HTTP/3 and TLS on TCP run on `std.crypto`. No OpenSSL, no quiche, nothing to link but libc.
- **Fast on every protocol.** 1.5 M requests per second on pipelined HTTP/1.1 and 1.4 M on multiplexed HTTP/2. 3.4× grpc-go on multiplexed gRPC. 3× quic-go on QUIC handshakes. [Numbers below](#benchmarks).
- **Strict.** Smuggled and ambiguous requests are rejected before your handler runs. The [constitution](constitution.md) blocks any speedup that skips validation.
- **Preallocated.** Each worker allocates its connections and buffers up front, and a request that fits them allocates nothing. io_uring on Linux, kqueue on macOS, one worker per core.
- **Small.** HPACK, QPACK, QUIC, TLS 1.3, and protobuf in 12,000 lines of Zig. 110 tests.

## Benchmarks

Requests per second for a 200 `Hello, World!` on loopback. 64 connections, 1 s warm-up, 3 s measured. bolt leads every column.

<details name="proto" open>
<summary>HTTP/1.1 · <code>moon run bolt:bench</code></summary>

| Target | plain keep | doc keep | plain pipe | doc pipe |
| --- | ---: | ---: | ---: | ---: |
| **bolt** | **187,800** | **181,281** | **1,476,787** | **1,484,424** |
| axum 0.8.9 | 163,163 | 165,560 | 760,237 | 764,259 |
| actix-web 4.22.0 | 154,242 | 148,814 | 1,197,432 | 1,207,640 |
| httpx.zig 0.2.5 | 149,367 | 122,060 | 0 | 0 |
| fasthttp 1.82.0 | 142,072 | 146,843 | 1,172,120 | 1,147,869 |
| mochiweb 3.6.1 | 129,218 | 135,296 | 284,192 | 289,349 |
| fastify 5.12.8 | 99,379 | 93,805 | 151,333 | 138,013 |

`keep` is one request at a time. `pipe` is eight pipelined. `plain` is text and `doc` is JSON. httpx.zig closes a connection that already holds another request, so both pipeline columns are 0 and each records 64 errors.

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

Cleartext HTTP/2. `8 streams` is eight concurrent streams on each connection.

</details>
<details name="proto">
<summary>HTTP/3 · <code>moon run bolt:bench-h3</code></summary>

| Target | handshake |
| --- | ---: |
| **bolt** | **3,080** |
| quic-go 0.59.1 | 1,032 |
| quinn 0.11.12 | 683 |
| aioquic 1.9.3 | 318 |

Each request is a new QUIC connection and one `GET`. Each stack runs its own client, so the handshakes are not interchangeable. quic-go recorded 1 error.

</details>
<details name="proto">
<summary>gRPC · <code>moon run bolt:bench-grpc</code></summary>

| Target | keep | 8 calls |
| --- | ---: | ---: |
| **bolt** | **182,223** | **1,480,733** |
| tonic 0.14.9 | 160,698 | 369,213 |
| grpc-go 1.85.0 | 139,181 | 432,483 |
| grpc-java 1.81.0 | 90,835 | 92,232 |
| kotlinx-rpc 0.11.0-grpc-190 | 53,282 | 52,144 |
| @grpc/grpc-js 1.14.7 | 40,616 | 76,288 |
| grpcio 1.86.0 | 12,552 | 13,595 |

Cleartext unary calls that return `grpc-status: 0`. `8 calls` is eight concurrent calls on each connection.

</details>

One run on one Mac is a sample, not a ranking. The load generator is `bolt-bench`, from this repository. Each command above builds the servers and measures them on your machine.

## Install

Zig 0.16.0.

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

## Usage

Middleware runs before every route. `.grpc = true` makes `req.body` the bytes of one message. `resp.setGrpcMessages` sends an ordered list and one trailer; a missing `grpc-status` is 0. `.tls = true` with `tls_cert_pem` and `tls_key_pem` serves TLS 1.3, and ALPN `h2` selects HTTP/2. `resp.setStream` writes the body in chunks. `resp.acceptWebSocket` completes an HTTP/1.1 upgrade. `http3_retry` answers the first Initial with Retry. A 0-RTT packet is delivered once after the handshake, and a new path waits for `PATH_RESPONSE`.

```zig
const bolt = @import("bolt");

fn auth(req: *const bolt.Request, resp: *bolt.Response, next: bolt.Next) void {
    if (req.header("authorization") == null) {
        resp.status = 401;
        return;
    }
    next(req, resp);
}

fn user(_: *const bolt.Request, resp: *bolt.Response, params: *const bolt.Params) void {
    const id = params.get("id") orelse "";
    resp.json(.{ .id = id }) catch {
        resp.status = 500;
        return;
    };
}

fn sayHello(_: *const bolt.Request, resp: *bolt.Response, _: *const bolt.Params) void {
    resp.body = "Hello, World!";
}

const Web = bolt.App(&.{auth}, &.{
    bolt.Route.get("/users/:id", user),
    bolt.Route.post("/Greeter/SayHello", sayHello),
});

pub fn main() !void {
    var server = bolt.Server.init("127.0.0.1", 8080, &Web.handler, .{ .grpc = true });
    try server.run();
}
```

The [guide](https://dbrrt.github.io/bolt/docs/) covers HTTP/3, protobuf, caching, and limits.

## Under the hood

The build links libc for sockets, kqueue, and pthreads. It links no C TLS or QUIC library. HTTP/3 and TLS on TCP use `std.crypto`: X25519, AES-128-GCM, ChaCha20-Poly1305, and an ECDSA P-256 certificate.

`Server` starts one worker per CPU, up to 128, and workers call the sockets directly. The backend is io_uring on Linux (poll if the ring does not open), kqueue on macOS, and poll elsewhere. TCP listeners set `SO_REUSEPORT`. Linux gives each worker its own HTTP/3 UDP socket. macOS keeps one and hands handshakes to other threads.

Each worker preallocates 512 connections, 16 KiB to read and 16 KiB to write, and doubles the count up to 16,384. HTTP/1.1 and HTTP/2 give the handler a 512-byte scratch. HTTP/3 gives it 2,048 bytes. `resp.json` writes into that scratch.

## Build from source

```bash
zig build run                                  # example server on 127.0.0.1:8080
curl -sS http://127.0.0.1:8080/plaintext       # Hello, World!
zig build test                                 # conformance suite
```

`-Doptimize=ReleaseFast` is the build the benchmarks run. moon 2.6.8 is optional.

| Task | Description |
| --- | --- |
| `moon run bolt:dev` | ReleaseFast server on 127.0.0.1:8080 |
| `moon run bolt:test` | Same result as `zig build test` |
| `moon run bolt:lint` | Lint `src/` and `build.zig` |

## License

[Apache-2.0](LICENSE). Contributions submitted for inclusion in bolt are licensed as Apache-2.0, with no additional terms.
