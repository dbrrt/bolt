---
title: Protocols
description: HTTP/1.1 and HTTP/2 share the server. HTTP/3 and gRPC stay off until you turn them on.
icon: network
order: 70
---

## HTTP/1

The handler in the guide is the HTTP/1.1 server. `moon run bolt:dev` listens on `127.0.0.1:8080`. `moon run bolt:bench` is the local sample.

```bash
curl -sS http://127.0.0.1:8080/plaintext
curl -sS http://127.0.0.1:8080/document
```

## HTTP/2

The same server answers HTTP/2. There is no extra flag.

```bash
curl --http2-prior-knowledge -sS http://127.0.0.1:8080/plaintext
```

The body is still `Hello, World!`. The local sample is `moon run bolt:bench-h2`.

## TLS

Pass a certificate and a key, and TLS 1.3 answers on the TCP port, for HTTP/1.1 and HTTP/2. A client that does not start TLS is closed without a response. A missing or mismatched certificate keeps the server from starting.

```zig
var server = bolt.Server.init("127.0.0.1", 8443, &handler, .{
    .tls = true,
    .tls_cert_pem = cert_pem,
    .tls_key_pem = key_pem,
});
try server.run();
```

## Stream

`resp.setStream` sends the chunks you pass. HTTP/1.1 uses chunked encoding. HTTP/2 and HTTP/3 write one DATA frame per chunk.

```zig
try resp.setStream(&.{ "one", "two" });
```

## WebSocket

`resp.acceptWebSocket` completes the upgrade. Pass the `Sec-WebSocket-Key` header. Later frames on that connection call the same handler.

```zig
if (req.header("upgrade")) |upgrade| {
    if (std.ascii.eqlIgnoreCase(upgrade, "websocket")) {
        try resp.acceptWebSocket(req.header("sec-websocket-key") orelse return);
        return;
    }
}
```

## HTTP/3

Pass a certificate and a key, and HTTP/3 answers on that port. HTTP/1.1 and HTTP/2 stay available. A missing or mismatched certificate keeps the server from starting. `.http3_retry = true` answers an empty-token Initial with Retry.

```zig
var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{
    .http3 = true,
    .http3_cert_pem = cert_pem,
    .http3_key_pem = key_pem,
    .http3_retry = true,
});
try server.run();
```

The included binary reads `src/fixtures/http3_cert.pem` and `src/fixtures/http3_key.pem` when you pass `--http3`.

```bash
zig build run -Doptimize=ReleaseFast -- --http3
```

`moon run bolt:bench-h3` is the local HTTP/3 sample. Each stack uses its own client. `zig build rank -- --protocol h3` prints a measurement.

## gRPC

Turn gRPC on and one call answers at `POST /Service/Method`. You write the reply. The same call answers on HTTP/3 when that is on too.

```zig
fn handler(req: *const bolt.Request, resp: *bolt.Response) void {
    if (req.method == .POST and std.mem.eql(u8, req.target, "/Greeter/SayHello")) {
        resp.body = "Hello, World!";
        return;
    }

    resp.status = 404;
    resp.body = "not found\n";
}

pub fn main() !void {
    var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{ .grpc = true });
    try server.run();
}
```

```bash
zig build run -Doptimize=ReleaseFast -- --grpc
```

The local sample is `moon run bolt:bench-grpc`. It answers `Hello, World!`.

## Protobuf

Name the message in a `.proto` file, or on the struct. The handler decodes the request, reads the fields, and encodes the reply.

<CodeGroup>

```proto hello.proto
syntax = "proto3";

service Greeter {
    rpc SayHello (Hello) returns (Hello);
}

message Hello {
    string name = 1;
}
```

```zig hello.zig
pub const Hello = struct {
    name: []const u8 = "",
    pub const proto = .{
        bolt.protobuf.string("name", 1),
    };
};
```

```zig handler.zig
const Hello = @import("hello.zig").Hello;

fn handler(req: *const bolt.Request, resp: *bolt.Response) void {
    if (req.method != .POST or !std.mem.eql(u8, req.target, "/Greeter/SayHello")) {
        resp.status = 404;
        resp.body = "not found\n";
        return;
    }
    var incoming: Hello = .{};
    bolt.protobuf.decode(Hello, req.body, &incoming) catch {
        resp.status = 400;
        return;
    };
    var greeting: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&greeting, "Hello, {s}!", .{incoming.name}) catch {
        resp.status = 500;
        return;
    };
    var reply: Hello = .{ .name = text };
    const n = bolt.protobuf.encode(Hello, &reply, resp.scratch) catch {
        resp.status = 500;
        return;
    };
    resp.body = resp.scratch[0..n];
}
```

</CodeGroup>

The same message can live in `handler.zig` instead. Replace the import with the struct.

```zig handler.zig
const Hello = struct {
    name: []const u8 = "",
    pub const proto = .{
        bolt.protobuf.string("name", 1),
    };
};
```

The request and the reply on the wire:

```text
1: bolt
0a 04 62 6f 6c 74

1: Hello, bolt!
0a 0c 48 65 6c 6c 6f 2c 20 62 6f 6c 74 21
```
