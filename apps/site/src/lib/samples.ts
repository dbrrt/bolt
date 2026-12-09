export const fetchCommand = "zig fetch --save git+https://github.com/dbrrt/bolt.git";

export const buildZig = `const bolt_dep = b.dependency("bolt", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("bolt", bolt_dep.module("bolt"));`;

export const pathDep = `.bolt = .{ .path = "../bolt" },`;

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

export const limitsSample = `var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{
    .max_body_len = 65_536,
    .allow_extended_methods = true,
});`;

export const h2Server = `var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{});
try server.run();`;

export const h2Client = `curl --http2-prior-knowledge -sS http://127.0.0.1:8080/plaintext`;

export const h3Limits = `// cert_pem and key_pem are caller-owned ECDSA P-256 PEM.
var server = bolt.Server.init("127.0.0.1", 8080, &handler, .{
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

Hello, World!`;

export const grpcRun = `zig build run -Doptimize=ReleaseFast -- --grpc`;
