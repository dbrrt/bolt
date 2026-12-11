const std = @import("std");
const Io = std.Io;
const posix = std.posix;

const bolt = @import("bolt");
const loadgen = bolt.loadgen;
const Workload = loadgen.Workload;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var name: []const u8 = "target";
    var address_text: []const u8 = "127.0.0.1";
    var port: u16 = 8080;
    var connections: usize = 64;
    var warmup_s: u32 = 1;
    var duration_s: u32 = 3;
    var protocol_h2 = false;
    var protocol_h3 = false;
    var protocol_h3_reuse = false;
    var protocol_grpc = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--name")) {
            i += 1;
            if (i >= args.len) return error.MissingName;
            name = args[i];
        } else if (std.mem.eql(u8, arg, "--address")) {
            i += 1;
            if (i >= args.len) return error.MissingAddress;
            address_text = args[i];
        } else if (std.mem.eql(u8, arg, "--port")) {
            i += 1;
            if (i >= args.len) return error.MissingPort;
            port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--connections")) {
            i += 1;
            if (i >= args.len) return error.MissingConnections;
            connections = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--warmup")) {
            i += 1;
            if (i >= args.len) return error.MissingWarmup;
            warmup_s = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--duration")) {
            i += 1;
            if (i >= args.len) return error.MissingDuration;
            duration_s = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--protocol")) {
            i += 1;
            if (i >= args.len) return error.MissingProtocol;
            if (std.mem.eql(u8, args[i], "h2")) {
                protocol_h2 = true;
            } else if (std.mem.eql(u8, args[i], "h3")) {
                protocol_h3 = true;
            } else if (std.mem.eql(u8, args[i], "h3-reuse")) {
                protocol_h3_reuse = true;
            } else if (std.mem.eql(u8, args[i], "grpc")) {
                protocol_grpc = true;
            } else return error.BadProtocol;
        } else {
            std.log.err("unknown argument: {s}", .{arg});
            return error.BadArgument;
        }
    }

    const ip4 = try Io.net.Ip4Address.parse(address_text, port);
    const addr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = @bitCast(ip4.bytes),
    };

    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_writer.interface;

    if (protocol_h3) {
        const m = try bolt.runH3HandshakeLoad(gpa, port, connections, warmup_s, duration_s);
        try out.print(
            "{s:<16} {s:<24} {d:>10.0} req/s   p50 {d:>6.2} ms   p99 {d:>6.2} ms   errors {d}\n",
            .{ name, "h3-plaintext-handshake", m.rps, m.p50_ms, m.p99_ms, m.errors },
        );
        try out.flush();
        return;
    }

    if (protocol_h3_reuse) {
        // One QUIC connection per client thread, many requests on it. The handshake is not measured.
        const workloads_h3 = [_]struct { name: []const u8, depth: usize }{
            .{ .name = "h3-plaintext-keepalive", .depth = 1 },
            .{ .name = "h3-plaintext-multiplex", .depth = 8 },
        };
        for (workloads_h3) |w| {
            const m = try bolt.runH3Load(gpa, port, connections, warmup_s, duration_s, w.depth);
            try out.print(
                "{s:<16} {s:<24} {d:>10.0} req/s   p50 {d:>6.2} ms   p99 {d:>6.2} ms   errors {d}\n",
                .{ name, w.name, m.rps, m.p50_ms, m.p99_ms, m.errors },
            );
            try out.flush();
        }
        return;
    }

    if (protocol_grpc) {
        const workloads_grpc = [_]struct { name: []const u8, depth: usize }{
            .{ .name = "grpc-unary-keepalive", .depth = 1 },
            .{ .name = "grpc-unary-multiplex", .depth = 8 },
        };
        for (workloads_grpc) |w| {
            const m = try bolt.grpcload.run(gpa, io, addr, connections, warmup_s, duration_s, w.depth);
            try out.print(
                "{s:<16} {s:<24} {d:>10.0} req/s   p50 {d:>6.2} ms   p99 {d:>6.2} ms   errors {d}\n",
                .{ name, w.name, m.rps, m.p50_ms, m.p99_ms, m.errors },
            );
            try out.flush();
        }
        return;
    }

    if (protocol_h2) {
        const workloads_h2 = [_]struct { name: []const u8, depth: usize }{
            .{ .name = "h2-plaintext-keepalive", .depth = 1 },
            .{ .name = "h2-plaintext-multiplex", .depth = 8 },
        };
        for (workloads_h2) |w| {
            const m = try bolt.h2load.run(gpa, io, addr, connections, warmup_s, duration_s, w.depth);
            try out.print(
                "{s:<16} {s:<24} {d:>10.0} req/s   p50 {d:>6.2} ms   p99 {d:>6.2} ms   errors {d}\n",
                .{ name, w.name, m.rps, m.p50_ms, m.p99_ms, m.errors },
            );
            try out.flush();
        }
        return;
    }

    const workloads = [_]Workload{
        .plaintext_keepalive,
        .document_keepalive,
        .plaintext_pipeline,
        .document_pipeline,
    };

    for (workloads) |w| {
        const m = try loadgen.runLoad(
            gpa,
            io,
            addr,
            connections,
            @as(i96, warmup_s) * std.time.ns_per_s,
            @as(i96, duration_s) * std.time.ns_per_s,
            @floatFromInt(duration_s),
            w,
        );
        try out.print(
            "{s:<16} {s:<20} {d:>10.0} req/s   p50 {d:>6.2} ms   p99 {d:>6.2} ms   errors {d}\n",
            .{ name, w.name(), m.rps, m.p50_ms, m.p99_ms, m.errors },
        );
        try out.flush();
    }
}
