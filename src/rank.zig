const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const posix = std.posix;

const bolt = @import("bolt");

const plaintext_req = "GET /plaintext HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
const document_req = "GET /document HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
const document_expected = "{\"message\":\"Hello, World!\"}";

const max_samples_per_conn = 8192;

const Workload = enum {
    plaintext_keepalive,
    document_keepalive,
    plaintext_pipeline,
    document_pipeline,

    fn name(w: Workload) []const u8 {
        return switch (w) {
            .plaintext_keepalive => "plaintext-keepalive",
            .document_keepalive => "document-keepalive",
            .plaintext_pipeline => "plaintext-pipeline",
            .document_pipeline => "document-pipeline",
        };
    }

    fn requestBytes(w: Workload) []const u8 {
        return switch (w) {
            .plaintext_keepalive, .plaintext_pipeline => plaintext_req,
            .document_keepalive, .document_pipeline => document_req,
        };
    }

    fn expectedBody(w: Workload) []const u8 {
        return switch (w) {
            .plaintext_keepalive, .plaintext_pipeline => bolt.plaintext_body,
            .document_keepalive, .document_pipeline => document_expected,
        };
    }

    fn pipelineDepth(w: Workload) usize {
        return switch (w) {
            .plaintext_keepalive, .document_keepalive => 1,
            .plaintext_pipeline, .document_pipeline => 8,
        };
    }
};

const RunMetric = struct {
    rps: f64,
    p50_ms: f64,
    p99_ms: f64,
    errors: u64,
};

const WorkerResult = struct {
    completed: u64 = 0,
    failed: u64 = 0,
    samples: std.ArrayList(u64) = .empty,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var runs: usize = 5;
    var connections: usize = 64;
    var warmup_s: u32 = 1;
    var duration_s: u32 = 3;
    var header_only = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--runs") and i + 1 < args.len) {
            i += 1;
            runs = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--connections") and i + 1 < args.len) {
            i += 1;
            connections = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--warmup") and i + 1 < args.len) {
            i += 1;
            warmup_s = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--duration") and i + 1 < args.len) {
            i += 1;
            duration_s = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--header-only")) {
            header_only = true;
        }
    }

    var out_buf: [8192]u8 = undefined;
    var out_writer: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_writer.interface;

    if (builtin.os.tag != .linux) {
        try out.writeAll("platform: secondary\n");
    } else {
        try out.writeAll("platform: ranking\n");
    }

    const uts = posix.uname();
    const sysname = std.mem.sliceTo(&uts.sysname, 0);
    const machine = std.mem.sliceTo(&uts.machine, 0);
    const cores = std.Thread.getCpuCount() catch 1;
    const platform_backend: bolt.Backend = switch (builtin.os.tag) {
        .macos => .kqueue,
        .linux => .io_uring,
        else => .poll,
    };

    try out.print("uname: {s} {s}\n", .{ sysname, machine });
    try out.print("cores: {d}\n", .{cores});
    try out.print("bolt_backend: {s}\n", .{@tagName(platform_backend)});
    try out.print("runs: {d}\n", .{runs});
    try out.writeAll("command: zig build rank\n\n");
    try out.flush();

    if (header_only) return;

    // Baseline Gate: platform backend (kqueue / io_uring) vs poll on plaintext-keepalive
    try out.writeAll("=== baseline-gate (plaintext-keepalive) ===\n");
    const gate_poll = try measureInProcessBolt(gpa, io, .poll, 19081, connections, warmup_s, duration_s, .plaintext_keepalive);
    const gate_plat = try measureInProcessBolt(gpa, io, platform_backend, 19082, connections, warmup_s, duration_s, .plaintext_keepalive);
    try out.print(
        "poll             {d:>10.0} req/s   p50 {d:>6.2} ms   p99 {d:>6.2} ms\n",
        .{ gate_poll.rps, gate_poll.p50_ms, gate_poll.p99_ms },
    );
    try out.print(
        "{s:<16} {d:>10.0} req/s   p50 {d:>6.2} ms   p99 {d:>6.2} ms\n\n",
        .{ @tagName(platform_backend), gate_plat.rps, gate_plat.p50_ms, gate_plat.p99_ms },
    );
    try out.flush();
}

fn serverThreadMain(srv: *bolt.Server) void {
    srv.run() catch {};
}

fn measureInProcessBolt(
    gpa: std.mem.Allocator,
    io: Io,
    backend: bolt.Backend,
    port: u16,
    connections: usize,
    warmup_s: u32,
    duration_s: u32,
    workload: Workload,
) !RunMetric {
    var srv = bolt.Server.init("127.0.0.1", port, &bolt.benchmarkHandler, .{ .workers = 1 });
    srv.backend = backend;

    const th = try std.Thread.spawn(.{}, serverThreadMain, .{&srv});
    Io.sleep(io, .fromMilliseconds(100), .awake) catch {};

    const ip4 = try Io.net.Ip4Address.parse("127.0.0.1", port);
    const addr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = @bitCast(ip4.bytes),
    };

    const metric = try runLoad(
        gpa,
        io,
        addr,
        connections,
        @as(i96, warmup_s) * std.time.ns_per_s,
        @as(i96, duration_s) * std.time.ns_per_s,
        @floatFromInt(duration_s),
        workload,
    );

    srv.stop();
    // Wake the listener so `stop_flag` is observed immediately
    const wake_rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    if (posix.errno(wake_rc) == .SUCCESS) {
        const wfd: posix.fd_t = @intCast(wake_rc);
        _ = posix.system.connect(wfd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
        _ = posix.system.close(wfd);
    }
    th.join();
    return metric;
}

fn runLoad(
    gpa: std.mem.Allocator,
    io: Io,
    addr: posix.sockaddr.in,
    connections: usize,
    warmup_ns: i96,
    duration_ns: i96,
    duration_s: f64,
    workload: Workload,
) !RunMetric {
    const results = try gpa.alloc(WorkerResult, connections);
    defer {
        for (results) |*r| r.samples.deinit(gpa);
        gpa.free(results);
    }
    for (results) |*r| r.* = .{};

    const start = Io.Clock.awake.now(io);
    const measure_from = start.addDuration(.{ .nanoseconds = warmup_ns });
    const stop_at = measure_from.addDuration(.{ .nanoseconds = duration_ns });

    const threads = try gpa.alloc(std.Thread, connections);
    defer gpa.free(threads);

    var spawned: usize = 0;
    for (results, 0..) |*slot, idx| {
        threads[idx] = try std.Thread.spawn(.{}, runConnection, .{
            gpa,
            io,
            addr,
            workload,
            measure_from,
            stop_at,
            slot,
        });
        spawned += 1;
    }
    for (threads[0..spawned]) |th| th.join();

    var completed: u64 = 0;
    var failed: u64 = 0;
    var sample_count: usize = 0;
    for (results) |r| {
        completed += r.completed;
        failed += r.failed;
        sample_count += r.samples.items.len;
    }

    const all_samples = try gpa.alloc(u64, sample_count);
    defer gpa.free(all_samples);
    var cursor: usize = 0;
    for (results) |r| {
        @memcpy(all_samples[cursor..][0..r.samples.items.len], r.samples.items);
        cursor += r.samples.items.len;
    }
    std.mem.sortUnstable(u64, all_samples, {}, std.sort.asc(u64));

    return .{
        .rps = @as(f64, @floatFromInt(completed)) / duration_s,
        .p50_ms = percentileMs(all_samples, 50),
        .p99_ms = percentileMs(all_samples, 99),
        .errors = failed,
    };
}

fn percentileMs(sorted_ns: []const u64, pct: usize) f64 {
    if (sorted_ns.len == 0) return 0;
    const idx = @min(sorted_ns.len - 1, (sorted_ns.len * pct) / 100);
    return @as(f64, @floatFromInt(sorted_ns[idx])) / @as(f64, std.time.ns_per_ms);
}

fn runConnection(
    gpa: std.mem.Allocator,
    io: Io,
    addr: posix.sockaddr.in,
    workload: Workload,
    measure_from: Io.Timestamp,
    stop_at: Io.Timestamp,
    result: *WorkerResult,
) void {
    const depth = workload.pipelineDepth();
    const single_req = workload.requestBytes();
    const expected = workload.expectedBody();

    var batch_buf: [512]u8 = undefined;
    var batch_len: usize = 0;
    for (0..depth) |_| {
        @memcpy(batch_buf[batch_len..][0..single_req.len], single_req);
        batch_len += single_req.len;
    }
    const batch = batch_buf[0..batch_len];

    const rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    if (posix.errno(rc) != .SUCCESS) {
        result.failed += 1;
        return;
    }
    const fd: posix.fd_t = @intCast(rc);
    defer _ = posix.system.close(fd);

    const one: c_int = 1;
    posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.NODELAY, std.mem.asBytes(&one)) catch {};
    if (@hasDecl(posix.SO, "NOSIGPIPE")) {
        posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, std.mem.asBytes(&one)) catch {};
    }

    if (posix.errno(posix.system.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in))) != .SUCCESS) {
        result.failed += 1;
        return;
    }

    var rbuf: [8192]u8 = undefined;
    var rcursor: usize = 0;
    var rlen: usize = 0;

    while (true) {
        const t0 = Io.Clock.awake.now(io);
        if (t0.nanoseconds >= stop_at.nanoseconds) break;

        var woff: usize = 0;
        while (woff < batch.len) {
            const wrc = posix.system.write(fd, batch[woff..].ptr, batch.len - woff);
            switch (posix.errno(wrc)) {
                .SUCCESS => woff += @intCast(wrc),
                .INTR => continue,
                else => {
                    result.failed += 1;
                    return;
                },
            }
        }

        var done: usize = 0;
        while (done < depth) {
            if (consumeOneResponse(rbuf[rcursor..rlen], expected)) |consumed| {
                rcursor += consumed;
                if (rcursor == rlen) {
                    rcursor = 0;
                    rlen = 0;
                }
                done += 1;
                continue;
            }
            if (rcursor > 0) {
                const remain = rlen - rcursor;
                if (remain > 0) {
                    std.mem.copyForwards(u8, rbuf[0..remain], rbuf[rcursor..rlen]);
                }
                rlen = remain;
                rcursor = 0;
            }
            const rrc = posix.system.read(fd, rbuf[rlen..].ptr, rbuf.len - rlen);
            switch (posix.errno(rrc)) {
                .SUCCESS => {
                    const got: usize = @intCast(rrc);
                    if (got == 0) {
                        result.failed += 1;
                        return;
                    }
                    rlen += got;
                },
                .INTR => continue,
                else => {
                    result.failed += 1;
                    return;
                },
            }
        }

        const t1 = Io.Clock.awake.now(io);
        if (t0.nanoseconds >= measure_from.nanoseconds and t1.nanoseconds <= stop_at.nanoseconds) {
            result.completed += depth;
            if (result.samples.items.len < max_samples_per_conn) {
                const elapsed: u64 = @intCast(@max(0, t1.nanoseconds - t0.nanoseconds));
                result.samples.append(gpa, elapsed) catch {};
            }
        }
    }
}

fn consumeOneResponse(buf: []const u8, expected_body: []const u8) ?usize {
    const hdr_end = bolt.parse.findHeaderEnd(buf) orelse return null;
    const body_start = hdr_end + 4;
    if (buf.len < body_start + expected_body.len) return null;
    if (!std.mem.startsWith(u8, buf, "HTTP/1.1 200")) return null;
    const body = buf[body_start .. body_start + expected_body.len];
    if (!std.mem.eql(u8, body, expected_body)) return null;
    return body_start + expected_body.len;
}
