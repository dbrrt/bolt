const std = @import("std");
const bolt = @import("bolt");

const default_address = "127.0.0.1";
const default_port: u16 = 8080;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var address_text: []const u8 = default_address;
    var port: u16 = default_port;
    var backend: bolt.Backend = .auto;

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
        } else if (std.mem.eql(u8, arg, "--backend")) {
            i += 1;
            if (i >= args.len) return error.MissingBackend;
            if (std.mem.eql(u8, args[i], "poll")) {
                backend = .poll;
            } else if (std.mem.eql(u8, args[i], "kqueue")) {
                backend = .kqueue;
            } else if (std.mem.eql(u8, args[i], "io_uring")) {
                backend = .io_uring;
            } else {
                return error.BadBackend;
            }
        } else if (std.mem.eql(u8, arg, "--help")) {
            std.log.info(
                "usage: bolt [--address {s}] [--port {d}] [--backend auto|poll|kqueue|io_uring]",
                .{ default_address, default_port },
            );
            return;
        } else {
            std.log.err("unknown argument: {s}", .{arg});
            return error.BadArgument;
        }
    }

    var srv = bolt.Server.init(address_text, port, &bolt.benchmarkHandler, .{});
    srv.backend = backend;

    std.log.info(
        "benchmark server on http://{s}:{d}/  GET /plaintext  GET /document",
        .{ address_text, port },
    );
    try srv.run();
}
