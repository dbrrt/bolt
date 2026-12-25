---
title: Authentication
description: Read a bearer token and ask the identity provider who it is.
icon: lock
order: 50
---

Read `authorization` on the request. No header, a value that does not start with `Bearer `, or an empty token is 401.

```zig handler.zig
fn handler(
    req: *const bolt.Request,
    resp: *bolt.Response,
) void {
    const auth = req.header("authorization") orelse {
        resp.status = 401;
        resp.body = "unauthorized\n";
        return;
    };
    if (!std.mem.startsWith(u8, auth, "Bearer ")) {
        resp.status = 401;
        resp.body = "unauthorized\n";
        return;
    }
    const token = auth["Bearer ".len..];
    if (token.len == 0) {
        resp.status = 401;
        resp.body = "unauthorized\n";
        return;
    }
}
```

Start one runtime before the server. The identity provider call uses it.

```zig main.zig
var io_state: std.Io.Threaded = undefined;

pub fn main() !void {
    io_state = .init(std.heap.page_allocator, .{});
    defer io_state.deinit();
    var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{});
    try server.run();
}
```

Send the token to your identity provider. A rejected token is 401. Any other failure is 502. The reply is `sub`, and `name` and `email` when the provider sends them.

```zig user.zig
fn userInfo(resp: *bolt.Response, token: []const u8) void {
    const Profile = struct {
        sub: []const u8,
        name: ?[]const u8 = null,
        email: ?[]const u8 = null,
    };
    const allocator = std.heap.page_allocator;
    var client: std.http.Client = .{
        .allocator = allocator,
        .io = io_state.io(),
    };
    defer client.deinit();

    const authorization = std.fmt.allocPrint(
        allocator,
        "Bearer {s}",
        .{token},
    ) catch {
        resp.status = 500;
        return;
    };
    defer allocator.free(authorization);

    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();

    const result = client.fetch(.{
        .location = .{
            .url = "https://idp.example/userinfo",
        },
        .headers = .{
            .authorization = .{ .override = authorization },
        },
        .response_writer = &body.writer,
    }) catch {
        resp.status = 502;
        return;
    };
    if (result.status != .ok) {
        const rejected = result.status == .unauthorized;
        resp.status = if (rejected) 401 else 502;
        return;
    }

    const profile = std.json.parseFromSlice(
        Profile,
        allocator,
        body.written(),
        .{ .ignore_unknown_fields = true },
    ) catch {
        resp.status = 502;
        return;
    };
    defer profile.deinit();

    const who = profile.value.name orelse "";
    const email = profile.value.email orelse "";
    resp.body = resp.formatBody("{s} {s} {s}", .{
        profile.value.sub,
        who,
        email,
    });
}
```
