---
title: bolt
sidebarTitle: Overview
description: HTTP/1.1, HTTP/2, HTTP/3, and gRPC from one handler, in Zig.
icon: zap
lang: Zig
order: 0
---

```bash
zig fetch --save git+https://github.com/dbrrt/bolt.git
```

```zig main.zig
const bolt = @import("bolt");

fn handler(_: *const bolt.Request, resp: *bolt.Response) void {
    resp.body = "Hello, World!";
}

pub fn main() !void {
    var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{});
    try server.run();
}
```

## Start here

<Columns cols={2}>
  <Card title="Install" icon="download" href="/guide/install">
    Zig 0.16.0, a fetch, and a build.zig import.
  </Card>
  <Card title="Handler" icon="file-code" href="/guide/handler">
    Read the request and write the response.
  </Card>
  <Card title="Examples" icon="layout-grid" href="/guide/examples">
    Pages, JSON, middleware, caching, and a router.
  </Card>
  <Card title="Protocols" icon="network" href="/guide/protocols">
    Turn on HTTP/3 and gRPC when you need them.
  </Card>
</Columns>

The [reference](/reference/server) lists the types the handler uses.
