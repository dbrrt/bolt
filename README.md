# bolt

[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)
[![Zig](https://img.shields.io/badge/zig-0.16.0-f7a41d.svg)](https://ziglang.org/)

`bolt` is an ergonomic, ultra-fast HTTP/1.1 server library for Zig.

## High-level features

- Zero-allocation hot path with borrowed request slices and preallocated connection slabs.
- Multi-worker `SO_REUSEPORT` event loop backed by `io_uring` (Linux), `kqueue` (macOS), and `poll`.
- SIMD-accelerated parsing with strict RFC 9110 / RFC 9112 framing and request-smuggling rejection.
- Full support for HTTP/1.1 keep-alive, request pipelining, `Chunked` transfer-coding, and `Expect: 100-continue`.
- Zero external dependencies.

## Usage example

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

## Quickstart

```sh
# Start the server in ReleaseFast mode on http://127.0.0.1:8080
just dev

# Run the RFC 9110 / RFC 9112 conformance & anti-smuggling test suite
zig build test

# Run the benchmark suite against C, C++, Rust (axum), and Node (Fastify)
just bench
```

## Performance

Local benchmark (`just bench` — 64 connections, 1s warmup, 3s measured, Apple Silicon 12-core):

| Target | `plaintext-keepalive` | `document-keepalive` | `plaintext-pipeline` | `document-pipeline` |
| :--- | ---: | ---: | ---: | ---: |
| **`bolt` (Zig 0.16)** | **206,608 req/s** | **207,515 req/s** | **1,620,096 req/s** | **1,638,301 req/s** |
| `cpp` (`-O3 -std=c++20`) | 184,427 req/s | 181,082 req/s | 1,433,843 req/s | 1,282,760 req/s |
| `c` (`-O3 -std=c11`) | 181,181 req/s | 183,045 req/s | 1,356,827 req/s | 1,364,779 req/s |
| `rust` (`axum` + `tokio`) | 163,269 req/s | 162,234 req/s | 770,016 req/s | 767,669 req/s |
| `fastify` (Node 24) | 126,195 req/s | 119,832 req/s | 187,019 req/s | 180,152 req/s |

## License

This project is licensed under the [Apache-2.0 license](LICENSE).

### Contribution

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in `bolt` by you shall be licensed as Apache-2.0, without any additional terms or conditions.
