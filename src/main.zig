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
    var http3 = false;
    var grpc_on = false;
    var tls_on = false;
    var http3_retry = false;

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
        } else if (std.mem.eql(u8, arg, "--http3")) {
            http3 = true;
        } else if (std.mem.eql(u8, arg, "--grpc")) {
            grpc_on = true;
        } else if (std.mem.eql(u8, arg, "--tls")) {
            tls_on = true;
        } else if (std.mem.eql(u8, arg, "--http3-retry")) {
            http3_retry = true;
        } else if (std.mem.eql(u8, arg, "--help")) {
            std.log.info(
                "usage: bolt [--address {s}] [--port {d}] [--backend auto|poll|kqueue|io_uring] [--http3] [--grpc] [--tls] [--http3-retry]",
                .{ default_address, default_port },
            );
            return;
        } else {
            std.log.err("unknown argument: {s}", .{arg});
            return error.BadArgument;
        }
    }

    var limits: bolt.Limits = .{};
    if (http3) {
        limits.http3 = true;
        limits.http3_cert_pem = try readPem(arena, init.io, "src/fixtures/http3_cert.pem");
        limits.http3_key_pem = try readPem(arena, init.io, "src/fixtures/http3_key.pem");
        limits.http3_retry = http3_retry;
    }
    if (tls_on) {
        limits.tls = true;
        limits.tls_cert_pem = try readPem(arena, init.io, "src/fixtures/http3_cert.pem");
        limits.tls_key_pem = try readPem(arena, init.io, "src/fixtures/http3_key.pem");
    }
    limits.grpc = grpc_on;
    var srv = bolt.Server.init(address_text, port, &bolt.benchmarkHandler, limits);
    srv.backend = backend;

    if (http3 and grpc_on) {
        std.log.info(
            "benchmark server on https://{s}:{d}/  HTTP/3  gRPC  GET /plaintext  GET /document",
            .{ address_text, port },
        );
    } else if (http3) {
        std.log.info(
            "benchmark server on https://{s}:{d}/  HTTP/3  GET /plaintext  GET /document",
            .{ address_text, port },
        );
    } else if (grpc_on) {
        std.log.info(
            "benchmark server on http://{s}:{d}/  gRPC  GET /plaintext  GET /document",
            .{ address_text, port },
        );
    } else {
        std.log.info(
            "benchmark server on http://{s}:{d}/  GET /plaintext  GET /document",
            .{ address_text, port },
        );
    }
    try srv.run();
}

fn readPem(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const buf = try arena.alloc(u8, 4096);
    const n = try file.readPositionalAll(io, buf, 0);
    if (n == 0 or n == buf.len) return error.Crypto;
    return buf[0..n];
}
