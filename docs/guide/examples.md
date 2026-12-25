---
title: Examples
description: Pages, JSON, benchmarks, middleware, caching, and a custom router.
icon: layout-grid
order: 40
---

## Web applications

`resp.html` sets the page. Keep that text alive until the response is copied.

```zig web.zig
fn home(req: *const bolt.Request, resp: *bolt.Response, params: *const bolt.Params) void {
    _ = req;
    _ = params;
    resp.html("<p>Hello</p>") catch {};
}

const Web = bolt.App(&.{}, &.{
    bolt.Route.get("/", home),
});

var server = bolt.Server.init("127.0.0.1", 8080, &Web.handler, .{});
```

## APIs

`Route.post` reads the body. `resp.json` writes the value. A value that does not fit returns `error.NoSpaceLeft` and the body stays empty.

```zig api.zig
fn note(req: *const bolt.Request, resp: *bolt.Response, params: *const bolt.Params) void {
    _ = params;
    resp.json(.{ .len = req.body.len }) catch {
        resp.status = 500;
        return;
    };
}

const Api = bolt.App(&.{}, &.{
    bolt.Route.post("/notes", note),
});

var server = bolt.Server.init("127.0.0.1", 8080, &Api.handler, .{});
```

## Performance

Pass this handler and the samples time it.

```zig handler.zig
const std = @import("std");
const bolt = @import("bolt");

fn handler(req: *const bolt.Request, resp: *bolt.Response) void {
    if (!std.mem.eql(u8, req.target, "/plaintext")) {
        resp.status = 404;
        return;
    }
    resp.body = "Hello, World!";
}
```

```bash
moon run bolt:bench-h2
moon run bolt:bench-grpc
```

## Middleware

Middleware runs in the order you list it. Call `next` to reach the route. Return without calling it to answer now.

```zig middleware.zig
fn auth(req: *const bolt.Request, resp: *bolt.Response, next: bolt.Next) void {
    if (req.header("authorization") == null) {
        resp.status = 401;
        return;
    }
    next(req, resp);
}

fn home(req: *const bolt.Request, resp: *bolt.Response, params: *const bolt.Params) void {
    _ = req;
    _ = params;
    resp.body = "ok";
}

const Web = bolt.App(&.{auth}, &.{
    bolt.Route.get("/", home),
});
```

## Request caching

`cache` sets `cache-control`. `notModified` answers 304 when the tag matches.

```zig handler.zig
fn handler(req: *const bolt.Request, resp: *bolt.Response) void {
    resp.cache("public, max-age=60") catch return;
    if (resp.notModified(req.header("if-none-match"), "\"v1\"") catch return) return;
    resp.body = "Hello, World!";
}
```

## Custom router

`Router` matches a static segment, then `:param`, then a trailing `*wildcard`. `HEAD` on a `GET` route runs the `GET` handler. An unknown path is 404. A known path with the wrong method is 405.

```zig routes.zig
const Routes = bolt.Router(&.{
    bolt.Route.get("/users/:id", getUser),
    bolt.Route.get("/files/*path", getFile),
});

fn getUser(req: *const bolt.Request, resp: *bolt.Response, params: *const bolt.Params) void {
    _ = req;
    const id = params.get("id") orelse "missing";
    _ = resp.formatBody("user:{s}", .{id});
}
```
