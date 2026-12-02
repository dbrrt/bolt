const std = @import("std");
const Io = std.Io;

const bolt = @import("bolt");

const default_address = "127.0.0.1";
const default_port: u16 = 8080;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var address_text: []const u8 = default_address;
    var port: u16 = default_port;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--address")) {
            i += 1;
            if (i >= args.len) return error.MissingAddress;
            address_text = args[i];
        } else if (std.mem.eql(u8, arg, "--port")) {
            i += 1;
            if (i >= args.len) return error.MissingPort;
            port = std.fmt.parseInt(u16, args[i], 10) catch return error.BadPort;
        } else if (std.mem.eql(u8, arg, "--help")) {
            std.log.info("usage: bolt [--address {s}] [--port {d}]", .{ default_address, default_port });
            return;
        } else {
            std.log.err("unknown argument: {s}", .{arg});
            return error.BadArgument;
        }
    }

    const address = Io.net.IpAddress.parse(address_text, port) catch return error.BadAddress;
    var listener = try address.listen(io, .{
        .reuse_address = true,
    });
    defer listener.deinit(io);

    std.log.info(
        "benchmark server on http://{s}:{d}/  GET /plaintext  GET /document",
        .{ address_text, port },
    );

    var group: Io.Group = .init;
    defer group.cancel(io);

    while (true) {
        const stream = try listener.accept(io);
        group.async(io, serveConnection, .{ io, stream });
    }
}

fn serveConnection(io: Io, stream: Io.net.Stream) void {
    defer stream.close(io);

    var recv_buffer: [8192]u8 = undefined;
    var send_buffer: [4096]u8 = undefined;
    var conn_reader = stream.reader(io, &recv_buffer);
    var conn_writer = stream.writer(io, &send_buffer);
    var server = std.http.Server.init(&conn_reader.interface, &conn_writer.interface);

    while (server.reader.state == .ready) {
        var request = server.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing => return,
            else => return,
        };
        serveRequest(&request) catch return;
    }
}

fn serveRequest(request: *std.http.Server.Request) !void {
    const target = request.head.target;
    if (std.mem.eql(u8, target, "/plaintext")) {
        try request.respond(bolt.plaintext_body, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
            },
        });
        return;
    }
    if (std.mem.eql(u8, target, "/document")) {
        var doc_buf: [64]u8 = undefined;
        const body = bolt.documentBody(&doc_buf);
        try request.respond(body, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = "application/json" },
            },
        });
        return;
    }
    try request.respond("not found\n", .{
        .status = .not_found,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
        },
    });
}
