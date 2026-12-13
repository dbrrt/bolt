const std = @import("std");
const httpx = @import("httpx");

const plaintext_body = "Hello, World!";
const document_body = "{\"message\":\"Hello, World!\"}";

fn plaintext(_: *httpx.router.Context) anyerror!httpx.router.Response {
    return .{
        .status = 200,
        .body = plaintext_body,
        .contentType = "text/plain; charset=utf-8",
    };
}

fn document(_: *httpx.router.Context) anyerror!httpx.router.Response {
    return .{
        .status = 200,
        .body = document_body,
        .contentType = "application/json",
    };
}

pub fn main(init: std.process.Init) !void {
    var port: u16 = 18102;
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--port")) {
            const value = args.next() orelse return error.MissingPort;
            port = std.fmt.parseInt(u16, value, 10) catch return error.BadPort;
        } else {
            return error.UnknownArgument;
        }
    }

    var server = try httpx.Server.init(init.gpa, init.io, .{
        .host = "127.0.0.1",
        .port = port,
        .portStrategy = .strict,
        // The sample reuses each connection. Keep-alive is off unless asked.
        .keepAlive = true,
        // The default cap is 1000 requests, which closes the socket during the sample.
        .maxRequestsPerConn = 100_000_000,
    });
    defer server.deinit();

    try server.router.add(.GET, "/plaintext", plaintext, .{});
    try server.router.add(.GET, "/document", document, .{});
    server.run();
}
