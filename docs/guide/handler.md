---
title: Handler
description: run listens until stop. The handler writes the response.
icon: file-code
order: 30
---

`run` listens until you stop it. A bad address, or a port already in use, keeps the server from starting. `stop`, from another thread, makes `run` return.

```zig main.zig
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

```bash
moon run bolt:dev
curl -sS http://127.0.0.1:8080/plaintext
curl -sS http://127.0.0.1:8080/document
```

`GET /plaintext` returns `Hello, World!`. `GET /document` returns `{"message":"Hello, World!"}`. Any other path is 404.

The same server, without moon: `zig build run -Doptimize=ReleaseFast -- --address 127.0.0.1 --port 8080`.
