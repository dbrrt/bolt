export const fetchCommand = "zig fetch --save git+https://github.com/dbrrt/bolt.git";

export const buildZig = `const bolt_dep = b.dependency("bolt", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("bolt", bolt_dep.module("bolt"));`;

export const pathDep = `.bolt = .{ .path = "../bolt" },`;

export const cacheSample = `fn handler(req: *const bolt.Request, resp: *bolt.Response) void {
    resp.cache("public, max-age=60") catch return;
    if (resp.notModified(req.header("if-none-match"), "\\"v1\\"") catch return) return;
    resp.body = "Hello, World!";
}`;

export const handler = `const std = @import("std");
const bolt = @import("bolt");

fn handler(req: *const bolt.Request, resp: *bolt.Response) void {
    if (std.mem.eql(u8, req.target, "/plaintext")) {
        resp.setHeader("content-type", "text/plain; charset=utf-8") catch {};
        resp.body = "Hello, World!";
        return;
    }

    if (std.mem.eql(u8, req.target, "/document")) {
        resp.setHeader("content-type", "application/json") catch {};
        resp.body = resp.formatBody("{{\\"message\\":\\"{s}\\"}}", .{"Hello, World!"});
        return;
    }

    resp.status = 404;
    resp.body = "not found\\n";
}

pub fn main() !void {
    var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{});
    try server.run();
}`;

export const heroHandler = `fn handler(
    req: *const bolt.Request,
    resp: *bolt.Response,
) void {
    const plain = std.mem.eql(
        u8,
        req.target,
        "/plaintext",
    );
    if (!plain) {
        resp.status = 404;
        return;
    }
    resp.setHeader(
        "content-type",
        "text/plain; charset=utf-8",
    ) catch {};
    resp.body = "Hello, World!";
}`;

export const heroH2Server = `var server = bolt.Server.init(
    "127.0.0.1",
    8080,
    &handler,
    .{},
);
try server.run();`;

export const heroH2Client = `curl --http2-prior-knowledge \\
  -sS http://127.0.0.1:8080/plaintext`;

export const heroH3Limits = `var server = bolt.Server.init(
    "127.0.0.1",
    8080,
    &handler,
    .{
        .http3 = true,
        .http3_cert_pem = cert_pem,
        .http3_key_pem = key_pem,
    },
);
try server.run();`;

export const heroProto = `syntax = "proto3";

service Greeter {
    rpc SayHello (Hello) returns (Hello);
}

message Hello {
    string name = 1;
}`;

export const heroHello = `pub const Hello = struct {
    name: []const u8 = "",
    pub const proto = .{
        bolt.protobuf.string("name", 1),
    };
};`;

export const heroGrpc = `const Hello = @import("hello.zig").Hello;

fn handler(
    req: *const bolt.Request,
    resp: *bolt.Response,
) void {
    var msg: Hello = .{};
    bolt.protobuf.decode(
        Hello,
        req.body,
        &msg,
    ) catch {
        resp.status = 400;
        return;
    };
    var text: [64]u8 = undefined;
    const reply = std.fmt.bufPrint(
        &text,
        "Hello, {s}!",
        .{msg.name},
    ) catch {
        resp.status = 500;
        return;
    };
    var out: Hello = .{ .name = reply };
    const n = bolt.protobuf.encode(
        Hello,
        &out,
        resp.scratch,
    ) catch {
        resp.status = 500;
        return;
    };
    resp.body = resp.scratch[0..n];
}`;

export const heroGrpcMain = `var server = bolt.Server.init(
    "127.0.0.1",
    8080,
    &handler,
    .{ .grpc = true },
);
try server.run();`;

export const plaintextWire = `HTTP/1.1 200 OK
content-type: text/plain; charset=utf-8
content-length: 13

Hello, World!`;

export const routerSample = `const Routes = bolt.Router(&.{
    bolt.Route.get("/users/:id", getUser),
    bolt.Route.get("/files/*path", getFile),
});

fn getUser(req: *const bolt.Request, resp: *bolt.Response, params: *const bolt.Params) void {
    _ = req;
    const id = params.get("id") orelse "missing";
    _ = resp.formatBody("user:{s}", .{id});
}`;

export const webSample = `fn home(req: *const bolt.Request, resp: *bolt.Response, params: *const bolt.Params) void {
    _ = req;
    _ = params;
    resp.html("<p>Hello</p>") catch {};
}

const Web = bolt.App(&.{}, &.{
    bolt.Route.get("/", home),
});

var server = bolt.Server.init("127.0.0.1", 8080, &Web.handler, .{});`;

export const apiSample = `fn note(req: *const bolt.Request, resp: *bolt.Response, params: *const bolt.Params) void {
    _ = params;
    resp.json(.{ .len = req.body.len }) catch {
        resp.status = 500;
        return;
    };
}

const Api = bolt.App(&.{}, &.{
    bolt.Route.post("/notes", note),
});

var server = bolt.Server.init("127.0.0.1", 8080, &Api.handler, .{});`;

export const perfSample = `const std = @import("std");
const bolt = @import("bolt");

fn handler(req: *const bolt.Request, resp: *bolt.Response) void {
    if (!std.mem.eql(u8, req.target, "/plaintext")) {
        resp.status = 404;
        return;
    }
    resp.body = "Hello, World!";
}`;

export const perfCommands = `moon run bolt:bench-h2
moon run bolt:bench-grpc`;

export const middlewareSample = `fn auth(req: *const bolt.Request, resp: *bolt.Response, next: bolt.Next) void {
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
});`;

export const limitsSample = `var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{
    .max_body_len = 65_536,
    .allow_extended_methods = true,
});`;

export const h2Server = `var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{});
try server.run();`;

export const h2Client = `curl --http2-prior-knowledge -sS http://127.0.0.1:8080/plaintext`;

export const h3Limits = `var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{
    .http3 = true,
    .http3_cert_pem = cert_pem,
    .http3_key_pem = key_pem,
});
try server.run();`;

export const h3Run = `zig build run -Doptimize=ReleaseFast -- --http3`;

export const h3Wire = `:status: 200
content-type: text/plain; charset=utf-8

Hello, World!`;

export const grpcHandler = `fn handler(req: *const bolt.Request, resp: *bolt.Response) void {
    if (req.method == .POST and std.mem.eql(u8, req.target, "/Greeter/SayHello")) {
        resp.body = "Hello, World!";
        return;
    }

    resp.status = 404;
    resp.body = "not found\\n";
}

pub fn main() !void {
    var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{ .grpc = true });
    try server.run();
}`;

export const grpcWire = `POST /Greeter/SayHello
grpc-status: 0

Hello, bolt!`;

export const grpcRun = `zig build run -Doptimize=ReleaseFast -- --grpc`;

export const authRuntime = `var io_state: std.Io.Threaded = undefined;

pub fn main() !void {
    io_state = .init(std.heap.page_allocator, .{});
    defer io_state.deinit();
    var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{});
    try server.run();
}`;
export const userInfo = `fn userInfo(resp: *bolt.Response, token: []const u8) void {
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
}`;

export const authHandler = `fn handler(
    req: *const bolt.Request,
    resp: *bolt.Response,
) void {
    const auth = req.header("authorization") orelse {
        resp.status = 401;
        resp.body = "unauthorized\\n";
        return;
    };
    if (!std.mem.startsWith(u8, auth, "Bearer ")) {
        resp.status = 401;
        resp.body = "unauthorized\\n";
        return;
    }
    const token = auth["Bearer ".len..];
    if (token.len == 0) {
        resp.status = 401;
        resp.body = "unauthorized\\n";
        return;
    }
}`;

export const protobufFromFile = `const Hello = @import("hello.zig").Hello;

fn handler(req: *const bolt.Request, resp: *bolt.Response) void {
    if (req.method != .POST or !std.mem.eql(u8, req.target, "/Greeter/SayHello")) {
        resp.status = 404;
        resp.body = "not found\\n";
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
}`;

export const protobufSample = `const Hello = struct {
    name: []const u8 = "",
    pub const proto = .{
        bolt.protobuf.string("name", 1),
    };
};

fn handler(req: *const bolt.Request, resp: *bolt.Response) void {
    if (req.method != .POST or !std.mem.eql(u8, req.target, "/Greeter/SayHello")) {
        resp.status = 404;
        resp.body = "not found\\n";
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
}`;

export const protoDefine = `const Hello = struct {
    name: []const u8 = "",
    id: i32 = 0,
    pub const proto = .{
        bolt.protobuf.string("name", 1),
        bolt.protobuf.int32("id", 2),
    };
};

var msg: Hello = .{};
try bolt.protobuf.decode(Hello, body, &msg);
const n = try bolt.protobuf.encode(Hello, &msg, buf);`;

export const protobufWire = `1: bolt
0a 04 62 6f 6c 74

1: Hello, bolt!
0a 0c 48 65 6c 6c 6f 2c 20 62 6f 6c 74 21`;
