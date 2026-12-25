export const fetchCommand = "zig fetch --save git+https://github.com/dbrrt/bolt.git";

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

export const h3Wire = `:status: 200
content-type: text/plain; charset=utf-8

Hello, World!`;

export const grpcWire = `POST /Greeter/SayHello
grpc-status: 0

Hello, bolt!`;
