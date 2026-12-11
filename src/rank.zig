const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const posix = std.posix;

const bolt = @import("bolt");
const loadgen = bolt.loadgen;
const Workload = loadgen.Workload;
const RunMetric = loadgen.RunMetric;

const max_runs = 16;

const SummaryMetric = struct {
    median_rps: f64,
    spread_rps: f64,
    median_p50_ms: f64,
    median_p99_ms: f64,
    total_errors: u64,
};

const MemberKind = enum {
    bolt_proc,
    std_http_inproc,
    c_proc,
    cpp_proc,
    rust_proc,
    fastify_proc,

    fn label(k: MemberKind) []const u8 {
        return switch (k) {
            .bolt_proc => "bolt",
            .std_http_inproc => "std.http.Server",
            .c_proc => "c",
            .cpp_proc => "cpp",
            .rust_proc => "rust",
            .fastify_proc => "fastify",
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var runs: usize = 5;
    var connections: usize = 256;
    var warmup_s: u32 = 5;
    var duration_s: u32 = 30;
    var header_only = false;
    var protocol_h2 = false;
    var protocol_h3 = false;
    var set_connections = false;
    var set_warmup = false;
    var set_duration = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--runs") and i + 1 < args.len) {
            i += 1;
            runs = @min(max_runs, @max(1, try std.fmt.parseInt(usize, args[i], 10)));
        } else if (std.mem.eql(u8, arg, "--connections") and i + 1 < args.len) {
            i += 1;
            connections = try std.fmt.parseInt(usize, args[i], 10);
            set_connections = true;
        } else if (std.mem.eql(u8, arg, "--warmup") and i + 1 < args.len) {
            i += 1;
            warmup_s = try std.fmt.parseInt(u32, args[i], 10);
            set_warmup = true;
        } else if (std.mem.eql(u8, arg, "--duration") and i + 1 < args.len) {
            i += 1;
            duration_s = try std.fmt.parseInt(u32, args[i], 10);
            set_duration = true;
        } else if (std.mem.eql(u8, arg, "--protocol") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "h2")) {
                protocol_h2 = true;
            } else if (std.mem.eql(u8, args[i], "h3")) {
                protocol_h3 = true;
            } else return error.BadProtocol;
        } else if (std.mem.eql(u8, arg, "--header-only")) {
            header_only = true;
        }
    }

    var out_buf: [8192]u8 = undefined;
    var out_writer: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_writer.interface;

    if (protocol_h2) {
        if (!set_connections) connections = 64;
        if (!set_warmup) warmup_s = 1;
        if (!set_duration) duration_s = 3;
        return runH2Measurement(arena, gpa, io, connections, warmup_s, duration_s, out);
    }
    if (protocol_h3) {
        if (!set_connections) connections = 64;
        if (!set_warmup) warmup_s = 1;
        if (!set_duration) duration_s = 3;
        return runH3Measurement(arena, gpa, io, connections, warmup_s, duration_s, out);
    }

    if (builtin.os.tag != .linux) {
        try out.writeAll("platform: secondary\n");
    } else {
        try out.writeAll("platform: ranking\n");
    }

    const uts = posix.uname();
    const sysname = std.mem.sliceTo(&uts.sysname, 0);
    const machine = std.mem.sliceTo(&uts.machine, 0);
    const cores = std.Thread.getCpuCount() catch 1;
    const cpu_model = detectCpuModel(arena, io, machine);
    const platform_backend: bolt.Backend = switch (builtin.os.tag) {
        .macos => .kqueue,
        .linux => .io_uring,
        else => .poll,
    };

    try out.print("uname: {s} {s}\n", .{ sysname, machine });
    try out.print("cpu: {s}\n", .{cpu_model});
    try out.print("cores: {d}\n", .{cores});
    try out.print("bolt_backend_candidate: {s}\n", .{@tagName(platform_backend)});
    try out.print("runs: {d}\n", .{runs});
    try out.print("connections: {d}\n", .{connections});
    try out.print("warmup_s: {d}\n", .{warmup_s});
    try out.print("duration_s: {d}\n", .{duration_s});
    try out.writeAll("command: zig build rank\n\n");

    try out.writeAll("=== comparison-set ===\n");
    try out.writeAll("bolt: available (in-tree Zig 0.16.0)\n");
    try out.writeAll("std.http.Server: available (Zig 0.16.0 standard library, multi-worker)\n");

    const c_avail = ensureExternalTarget(gpa, io, .c_proc);
    const cpp_avail = ensureExternalTarget(gpa, io, .cpp_proc);
    const rust_avail = ensureExternalTarget(gpa, io, .rust_proc);
    const fastify_avail = ensureExternalTarget(gpa, io, .fastify_proc);

    try out.print("c: {s}\n", .{if (c_avail) "available (bench/c/server.c -O3 -std=c11)" else "unavailable (cc build failed)"});
    try out.print("cpp: {s}\n", .{if (cpp_avail) "available (bench/cpp/server.cpp -O3 -std=c++20)" else "unavailable (c++ build failed)"});
    try out.print("rust: {s}\n", .{if (rust_avail) "available (bench/rust axum + tokio --release)" else "unavailable (cargo build failed)"});
    try out.print("fastify: {s}\n", .{if (fastify_avail) "available (bench/fastify/server.mjs)" else "unavailable (node or server.mjs missing)"});
    try out.writeAll("http.zig: unavailable (pinned revision does not build on Zig 0.16.0: std.posix/std.Io socket API break)\n");
    try out.writeAll("zap: unavailable (pinned revision does not build on Zig 0.16.0: facil.io build.zig API break)\n\n");
    try out.flush();

    if (header_only) return;

    // Baseline Gate: platform backend (kqueue / io_uring) vs poll on plaintext-keepalive
    try out.writeAll("=== baseline-gate (plaintext-keepalive) ===\n");
    var poll_runs: [max_runs]RunMetric = undefined;
    var plat_runs: [max_runs]RunMetric = undefined;
    var port_cursor: u16 = 19100;

    for (0..runs) |r| {
        poll_runs[r] = try measureExternalProc(
            gpa,
            io,
            .bolt_proc,
            .poll,
            port_cursor,
            connections,
            warmup_s,
            duration_s,
            .plaintext_keepalive,
        );
        port_cursor += 1;
        plat_runs[r] = try measureExternalProc(
            gpa,
            io,
            .bolt_proc,
            platform_backend,
            port_cursor,
            connections,
            warmup_s,
            duration_s,
            .plaintext_keepalive,
        );
        port_cursor += 1;
    }

    const poll_sum = summarizeRuns(poll_runs[0..runs]);
    const plat_sum = summarizeRuns(plat_runs[0..runs]);

    try out.print(
        "poll             median {d:>10.0} req/s   spread {d:>8.0}   p50 {d:>6.2} ms   p99 {d:>6.2} ms\n",
        .{ poll_sum.median_rps, poll_sum.spread_rps, poll_sum.median_p50_ms, poll_sum.median_p99_ms },
    );
    try out.print(
        "{s:<16} median {d:>10.0} req/s   spread {d:>8.0}   p50 {d:>6.2} ms   p99 {d:>6.2} ms\n",
        .{ @tagName(platform_backend), plat_sum.median_rps, plat_sum.spread_rps, plat_sum.median_p50_ms, plat_sum.median_p99_ms },
    );

    const gate_lead = (plat_sum.median_rps - poll_sum.median_rps) > plat_sum.spread_rps;
    const chosen_backend: bolt.Backend = if (gate_lead)
        platform_backend
    else
        .poll;
    try out.print(
        "bolt_backend: {s} (gate_win_over_spread: {s})\n\n",
        .{ @tagName(chosen_backend), if (gate_lead) "true" else "false" },
    );
    try out.flush();

    var members_buf: [6]MemberKind = undefined;
    var members_len: usize = 0;
    members_buf[members_len] = .bolt_proc;
    members_len += 1;
    members_buf[members_len] = .std_http_inproc;
    members_len += 1;
    if (c_avail) {
        members_buf[members_len] = .c_proc;
        members_len += 1;
    }
    if (cpp_avail) {
        members_buf[members_len] = .cpp_proc;
        members_len += 1;
    }
    if (rust_avail) {
        members_buf[members_len] = .rust_proc;
        members_len += 1;
    }
    if (fastify_avail) {
        members_buf[members_len] = .fastify_proc;
        members_len += 1;
    }
    const members = members_buf[0..members_len];

    const workloads = [_]Workload{
        .plaintext_keepalive,
        .document_keepalive,
        .plaintext_pipeline,
        .document_pipeline,
    };

    for (workloads) |w| {
        try out.print("=== workload: {s} ===\n", .{w.name()});
        try out.flush();

        var summaries: [6]SummaryMetric = undefined;

        for (members, 0..) |m, m_idx| {
            var m_runs: [max_runs]RunMetric = undefined;
            for (0..runs) |r| {
                m_runs[r] = try measureMember(
                    gpa,
                    io,
                    m,
                    chosen_backend,
                    cores,
                    port_cursor,
                    connections,
                    warmup_s,
                    duration_s,
                    w,
                );
                port_cursor += 1;
                try out.print(
                    "  {s:<16} run {d}/{d}   {d:>10.0} req/s   p50 {d:>6.2} ms   p99 {d:>6.2} ms   errors {d}\n",
                    .{ m.label(), r + 1, runs, m_runs[r].rps, m_runs[r].p50_ms, m_runs[r].p99_ms, m_runs[r].errors },
                );
                try out.flush();
            }
            summaries[m_idx] = summarizeRuns(m_runs[0..runs]);
            try out.print(
                "  {s:<16} median    {d:>10.0} req/s   spread {d:>8.0}   p50 {d:>6.2} ms   p99 {d:>6.2} ms   errors {d}\n",
                .{
                    m.label(),
                    summaries[m_idx].median_rps,
                    summaries[m_idx].spread_rps,
                    summaries[m_idx].median_p50_ms,
                    summaries[m_idx].median_p99_ms,
                    summaries[m_idx].total_errors,
                },
            );
            try out.flush();
        }

        const bolt_sum = summaries[0];
        var best_rival_rps: f64 = 0;
        var best_rival_name: []const u8 = "none";
        var best_rival_p99: f64 = std.math.floatMax(f64);
        var best_p99_name: []const u8 = "none";

        for (members[1..], 1..) |m, idx| {
            if (summaries[idx].median_rps > best_rival_rps) {
                best_rival_rps = summaries[idx].median_rps;
                best_rival_name = m.label();
            }
            if (summaries[idx].median_p99_ms < best_rival_p99) {
                best_rival_p99 = summaries[idx].median_p99_ms;
                best_p99_name = m.label();
            }
        }

        const margin = bolt_sum.median_rps - best_rival_rps;
        if (margin > bolt_sum.spread_rps) {
            try out.print(
                "lead: {s} (+{d:.0} req/s over {s}, bolt spread {d:.0} req/s)\n",
                .{ w.name(), margin, best_rival_name, bolt_sum.spread_rps },
            );
        } else {
            try out.print(
                "tie: {s} (margin {d:.0} req/s vs {s} <= bolt spread {d:.0} req/s)\n",
                .{ w.name(), margin, best_rival_name, bolt_sum.spread_rps },
            );
        }

        if (bolt_sum.median_p99_ms <= best_rival_p99) {
            try out.print(
                "p99: pass ({s} bolt {d:.2} ms <= best rival {s} {d:.2} ms)\n\n",
                .{ w.name(), bolt_sum.median_p99_ms, best_p99_name, best_rival_p99 },
            );
        } else {
            try out.print(
                "p99: fail ({s} bolt {d:.2} ms > best rival {s} {d:.2} ms)\n\n",
                .{ w.name(), bolt_sum.median_p99_ms, best_p99_name, best_rival_p99 },
            );
        }
        try out.flush();
    }
}

fn summarizeRuns(metrics: []const RunMetric) SummaryMetric {
    var rps_arr: [max_runs]f64 = undefined;
    var p50_arr: [max_runs]f64 = undefined;
    var p99_arr: [max_runs]f64 = undefined;
    var min_rps: f64 = std.math.floatMax(f64);
    var max_rps: f64 = 0;
    var total_err: u64 = 0;

    for (metrics, 0..) |m, idx| {
        rps_arr[idx] = m.rps;
        p50_arr[idx] = m.p50_ms;
        p99_arr[idx] = m.p99_ms;
        if (m.rps < min_rps) min_rps = m.rps;
        if (m.rps > max_rps) max_rps = m.rps;
        total_err += m.errors;
    }

    const n = metrics.len;
    std.mem.sortUnstable(f64, rps_arr[0..n], {}, std.sort.asc(f64));
    std.mem.sortUnstable(f64, p50_arr[0..n], {}, std.sort.asc(f64));
    std.mem.sortUnstable(f64, p99_arr[0..n], {}, std.sort.asc(f64));

    const mid = n / 2;
    return .{
        .median_rps = rps_arr[mid],
        .spread_rps = if (n > 1) (max_rps - min_rps) else 0,
        .median_p50_ms = p50_arr[mid],
        .median_p99_ms = p99_arr[mid],
        .total_errors = total_err,
    };
}

fn detectCpuModel(arena: std.mem.Allocator, io: Io, fallback: []const u8) []const u8 {
    if (builtin.os.tag == .macos) {
        const res = std.process.run(arena, io, .{
            .argv = &.{ "sysctl", "-n", "machdep.cpu.brand_string" },
        }) catch return fallback;
        if (res.term == .exited and res.term.exited == 0) {
            const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
            if (trimmed.len > 0) return trimmed;
        }
    } else if (builtin.os.tag == .linux) {
        const res = std.process.run(arena, io, .{
            .argv = &.{ "sh", "-c", "awk -F: '/model name|Hardware|Processor/ {gsub(/^[ \t]+/, \"\", $2); print $2; exit}' /proc/cpuinfo" },
        }) catch return fallback;
        if (res.term == .exited and res.term.exited == 0) {
            const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
            if (trimmed.len > 0) return trimmed;
        }
    }
    return fallback;
}

fn ensureExternalTarget(gpa: std.mem.Allocator, io: Io, kind: MemberKind) bool {
    switch (kind) {
        .c_proc => {
            const res = std.process.run(gpa, io, .{
                .argv = &.{ "cc", "-O3", "-std=c11", "-pthread", "bench/c/server.c", "-o", "bench/c/bolt-bench-c" },
            }) catch return false;
            defer gpa.free(res.stdout);
            defer gpa.free(res.stderr);
            return res.term == .exited and res.term.exited == 0;
        },
        .cpp_proc => {
            const res = std.process.run(gpa, io, .{
                .argv = &.{ "c++", "-O3", "-std=c++20", "-pthread", "bench/cpp/server.cpp", "-o", "bench/cpp/bolt-bench-cpp" },
            }) catch return false;
            defer gpa.free(res.stdout);
            defer gpa.free(res.stderr);
            return res.term == .exited and res.term.exited == 0;
        },
        .rust_proc => {
            const check = std.process.run(gpa, io, .{
                .argv = &.{ "test", "-x", "bench/rust/target/release/bolt-bench-rust" },
            }) catch return false;
            defer gpa.free(check.stdout);
            defer gpa.free(check.stderr);
            if (check.term == .exited and check.term.exited == 0) return true;

            const build = std.process.run(gpa, io, .{
                .argv = &.{ "cargo", "build", "--release", "--quiet", "--manifest-path", "bench/rust/Cargo.toml", "--target-dir", "bench/rust/target" },
            }) catch return false;
            defer gpa.free(build.stdout);
            defer gpa.free(build.stderr);
            return build.term == .exited and build.term.exited == 0;
        },
        .fastify_proc => {
            const check = std.process.run(gpa, io, .{
                .argv = &.{ "node", "-e", "process.exit(0)" },
            }) catch return false;
            defer gpa.free(check.stdout);
            defer gpa.free(check.stderr);
            return check.term == .exited and check.term.exited == 0;
        },
        .bolt_proc, .std_http_inproc => return true,
    }
}

fn measureMember(
    gpa: std.mem.Allocator,
    io: Io,
    kind: MemberKind,
    backend: bolt.Backend,
    workers: usize,
    port: u16,
    connections: usize,
    warmup_s: u32,
    duration_s: u32,
    workload: Workload,
) !RunMetric {
    return switch (kind) {
        .std_http_inproc => measureInProcessStdHttp(gpa, io, workers, port, connections, warmup_s, duration_s, workload),
        .bolt_proc, .c_proc, .cpp_proc, .rust_proc, .fastify_proc => measureExternalProc(gpa, io, kind, backend, port, connections, warmup_s, duration_s, workload),
    };
}

const StdHttpServerCtx = struct {
    addr: posix.sockaddr.in,
    port: u16,
    io: Io,
    stop_flag: std.atomic.Value(bool) = .init(false),
};

const StdHttpConn = struct {
    fd: posix.fd_t = -1,
    rlen: usize = 0,
    rbuf: [16384]u8 = undefined,
    wbuf: [16384]u8 = undefined,
};

fn stdHttpStepConn(c: *StdHttpConn) bool {
    var consumed: usize = 0;
    var writer = Io.Writer.fixed(&c.wbuf);

    while (consumed < c.rlen) {
        const unread = c.rbuf[consumed..c.rlen];
        const hdr_end = bolt.parse.findHeaderEnd(unread) orelse break;
        const msg_len = hdr_end + 4;

        var reader = Io.Reader.fixed(unread[0..msg_len]);
        var http_srv = std.http.Server.init(&reader, &writer);
        var req = http_srv.receiveHead() catch return false;
        const keep_alive = req.head.keep_alive;

        if (std.mem.eql(u8, req.head.target, "/plaintext")) {
            req.respondUnflushed(bolt.plaintext_body, .{
                .keep_alive = keep_alive,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
            }) catch return false;
        } else if (std.mem.eql(u8, req.head.target, "/document")) {
            var doc_buf: [64]u8 = undefined;
            const body = bolt.documentBody(&doc_buf);
            req.respondUnflushed(body, .{
                .keep_alive = keep_alive,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            }) catch return false;
        } else {
            req.respondUnflushed("not found\n", .{
                .status = .not_found,
                .keep_alive = keep_alive,
            }) catch return false;
        }
        consumed += msg_len;
        if (!keep_alive) {
            c.rlen = 0;
            const out_bytes = writer.buffered();
            var woff: usize = 0;
            while (woff < out_bytes.len) {
                const rc = posix.system.write(c.fd, out_bytes[woff..].ptr, out_bytes.len - woff);
                if (posix.errno(rc) != .SUCCESS) break;
                woff += @intCast(rc);
            }
            return false;
        }
    }

    if (consumed > 0) {
        const remain = c.rlen - consumed;
        if (remain > 0) {
            std.mem.copyForwards(u8, c.rbuf[0..remain], c.rbuf[consumed..c.rlen]);
        }
        c.rlen = remain;
    }

    const out_bytes = writer.buffered();
    var woff: usize = 0;
    while (woff < out_bytes.len) {
        const rc = posix.system.write(c.fd, out_bytes[woff..].ptr, out_bytes.len - woff);
        switch (posix.errno(rc)) {
            .SUCCESS => woff += @intCast(rc),
            .INTR => continue,
            else => return false,
        }
    }
    return true;
}

fn stdHttpAcceptWorker(ctx: *StdHttpServerCtx) void {
    const lfd = bolt.server.bindListener(ctx.addr) orelse return;
    defer _ = posix.system.close(lfd);

    const max_c = 512;
    const gpa = std.heap.page_allocator;
    const conns = gpa.alloc(StdHttpConn, max_c) catch return;
    defer gpa.free(conns);
    var pfds: [max_c + 1]posix.pollfd = undefined;
    pfds[0] = .{ .fd = lfd, .events = posix.POLL.IN, .revents = 0 };
    var count: usize = 0;
    defer {
        for (0..count) |idx| {
            if (conns[idx].fd >= 0) _ = posix.system.close(conns[idx].fd);
        }
    }

    while (!ctx.stop_flag.load(.acquire)) {
        for (0..count) |idx| {
            pfds[idx + 1] = .{ .fd = conns[idx].fd, .events = posix.POLL.IN, .revents = 0 };
        }
        pfds[0].revents = 0;

        _ = posix.poll(pfds[0 .. count + 1], 20) catch continue;

        if ((pfds[0].revents & posix.POLL.IN) != 0) {
            while (count < max_c) {
                const rc = posix.system.accept(lfd, null, null);
                if (posix.errno(rc) != .SUCCESS) break;
                const cfd: posix.fd_t = @intCast(rc);
                const one: c_int = 1;
                posix.setsockopt(cfd, posix.IPPROTO.TCP, posix.TCP.NODELAY, std.mem.asBytes(&one)) catch {};
                if (@hasDecl(posix.SO, "NOSIGPIPE")) {
                    posix.setsockopt(cfd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, std.mem.asBytes(&one)) catch {};
                }
                const fl = posix.system.fcntl(cfd, posix.F.GETFL, @as(usize, 0));
                const nonblock_bit: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");
                _ = posix.system.fcntl(cfd, posix.F.SETFL, @as(usize, @intCast(fl)) | nonblock_bit);

                conns[count] = .{ .fd = cfd };
                pfds[count + 1] = .{ .fd = cfd, .events = posix.POLL.IN, .revents = 0 };
                count += 1;
            }
        }

        var idx: usize = 0;
        while (idx < count) {
            const rev = pfds[idx + 1].revents;
            const c = &conns[idx];
            var dead = (rev & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL)) != 0;

            if (!dead and (rev & posix.POLL.IN) != 0) {
                while (c.rlen < c.rbuf.len) {
                    const rc = posix.system.read(c.fd, c.rbuf[c.rlen..].ptr, c.rbuf.len - c.rlen);
                    switch (posix.errno(rc)) {
                        .SUCCESS => {
                            const n: usize = @intCast(rc);
                            if (n == 0) {
                                dead = true;
                                break;
                            }
                            c.rlen += n;
                        },
                        .INTR => continue,
                        .AGAIN => break,
                        else => {
                            dead = true;
                            break;
                        },
                    }
                }
                if (!dead and !stdHttpStepConn(c)) dead = true;
            }

            if (dead) {
                _ = posix.system.close(c.fd);
                const last = count - 1;
                if (idx != last) {
                    conns[idx] = conns[last];
                    pfds[idx + 1] = pfds[last + 1];
                }
                count -= 1;
                continue;
            }
            idx += 1;
        }
    }
}

fn measureInProcessStdHttp(
    gpa: std.mem.Allocator,
    io: Io,
    workers: usize,
    port: u16,
    connections: usize,
    warmup_s: u32,
    duration_s: u32,
    workload: Workload,
) !RunMetric {
    const ip4 = try Io.net.Ip4Address.parse("127.0.0.1", port);
    const addr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = @bitCast(ip4.bytes),
    };

    var ctx: StdHttpServerCtx = .{
        .addr = addr,
        .port = port,
        .io = io,
    };

    const threads = try gpa.alloc(std.Thread, workers);
    defer gpa.free(threads);
    for (threads) |*th| {
        th.* = try std.Thread.spawn(.{}, stdHttpAcceptWorker, .{&ctx});
    }
    Io.sleep(io, .fromMilliseconds(80), .awake) catch {};

    const metric = try loadgen.runLoad(
        gpa,
        io,
        addr,
        connections,
        @as(i96, warmup_s) * std.time.ns_per_s,
        @as(i96, duration_s) * std.time.ns_per_s,
        @floatFromInt(duration_s),
        workload,
    );

    ctx.stop_flag.store(true, .release);
    for (threads) |th| th.join();
    return metric;
}

fn measureExternalProc(
    gpa: std.mem.Allocator,
    io: Io,
    kind: MemberKind,
    backend: bolt.Backend,
    port: u16,
    connections: usize,
    warmup_s: u32,
    duration_s: u32,
    workload: Workload,
) !RunMetric {
    var port_buf: [16]u8 = undefined;
    const port_str = try std.fmt.bufPrint(&port_buf, "{d}", .{port});

    const argv: []const []const u8 = switch (kind) {
        .bolt_proc => &.{ "./zig-out/bin/bolt", "--port", port_str, "--backend", @tagName(backend) },
        .c_proc => &.{ "./bench/c/bolt-bench-c", "--port", port_str },
        .cpp_proc => &.{ "./bench/cpp/bolt-bench-cpp", "--port", port_str },
        .rust_proc => &.{ "./bench/rust/target/release/bolt-bench-rust", "--port", port_str },
        .fastify_proc => &.{ "node", "bench/fastify/server.mjs", "--port", port_str },
        .std_http_inproc => unreachable,
    };

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);

    const ip4 = try Io.net.Ip4Address.parse("127.0.0.1", port);
    const addr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = @bitCast(ip4.bytes),
    };

    // Wait until listening socket accepts a connection
    var ready = false;
    for (0..60) |_| {
        const s_rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
        if (posix.errno(s_rc) == .SUCCESS) {
            const sfd: posix.fd_t = @intCast(s_rc);
            if (posix.errno(posix.system.connect(sfd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in))) == .SUCCESS) {
                _ = posix.system.close(sfd);
                ready = true;
                break;
            }
            _ = posix.system.close(sfd);
        }
        Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) {
        return .{ .rps = 0, .p50_ms = 0, .p99_ms = 0, .errors = connections };
    }

    return try loadgen.runLoad(
        gpa,
        io,
        addr,
        connections,
        @as(i96, warmup_s) * std.time.ns_per_s,
        @as(i96, duration_s) * std.time.ns_per_s,
        @floatFromInt(duration_s),
        workload,
    );
}

fn runH2Server(srv: *bolt.Server) void {
    srv.run() catch {};
}

/// Cleartext HTTP/2 measurement client. Not a public client API.
fn runH2Measurement(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: Io,
    connections: usize,
    warmup_s: u32,
    duration_s: u32,
    out: *Io.Writer,
) !void {
    const cores = std.Thread.getCpuCount() catch 1;
    const port: u16 = 18081;
    var srv = bolt.Server.init("127.0.0.1", port, &bolt.benchmarkHandler, .{ .workers = cores });
    try srv.listen();
    const th = try std.Thread.spawn(.{}, runH2Server, .{&srv});
    defer {
        srv.stop();
        th.join();
    }

    const ip4 = try Io.net.Ip4Address.parse("127.0.0.1", port);
    const addr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = @bitCast(ip4.bytes),
    };
    var ready = false;
    for (0..60) |_| {
        const s_rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
        if (posix.errno(s_rc) == .SUCCESS) {
            const sfd: posix.fd_t = @intCast(s_rc);
            if (posix.errno(posix.system.connect(sfd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in))) == .SUCCESS) {
                _ = posix.system.close(sfd);
                ready = true;
                break;
            }
            _ = posix.system.close(sfd);
        }
        Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.NotListening;

    const uts = posix.uname();
    const machine_name = std.mem.sliceTo(&uts.machine, 0);
    const cpu_model = detectCpuModel(arena, io, machine_name);
    var machine_buf: [256]u8 = undefined;
    const machine = std.fmt.bufPrint(&machine_buf, "{s}, {d} cores, {s}", .{
        cpu_model, cores, @tagName(builtin.os.tag),
    }) catch cpu_model;
    var command_buf: [160]u8 = undefined;
    const command = std.fmt.bufPrint(&command_buf, "zig build rank -- --protocol h2 --connections {d} --warmup {d} --duration {d}", .{
        connections, warmup_s, duration_s,
    }) catch "zig build rank -- --protocol h2";

    const workloads = [_]struct { name: []const u8, depth: usize }{
        .{ .name = "h2-plaintext-keepalive", .depth = 1 },
        .{ .name = "h2-plaintext-multiplex", .depth = 8 },
    };
    var rows: [2]bolt.h2.H2Row = undefined;
    for (workloads, 0..) |w, idx| {
        const metric = try bolt.h2load.run(gpa, io, addr, connections, warmup_s, duration_s, w.depth);
        rows[idx] = .{
            .workload = w.name,
            .rps = metric.rps,
            .p50_ms = metric.p50_ms,
            .p99_ms = metric.p99_ms,
        };
    }
    var text: [1024]u8 = undefined;
    const rendered = bolt.h2.formatH2Measurement(&text, machine, command, &rows);
    try out.writeAll(rendered);
    try out.flush();
}

const http3_cert_pem = @embedFile("fixtures/http3_cert.pem");
const http3_key_pem = @embedFile("fixtures/http3_key.pem");

fn runH3Server(srv: *bolt.Server) void {
    srv.run() catch {};
}

/// HTTP/3 measurement. Not a public client API and not a speed claim.
fn runH3Measurement(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: Io,
    connections: usize,
    warmup_s: u32,
    duration_s: u32,
    out: *Io.Writer,
) !void {
    const cores = std.Thread.getCpuCount() catch 1;
    const port: u16 = 18087;
    var srv = bolt.Server.init("127.0.0.1", port, &bolt.benchmarkHandler, .{
        .workers = cores,
        .http3 = true,
        .http3_cert_pem = http3_cert_pem,
        .http3_key_pem = http3_key_pem,
    });
    try srv.listen();
    const th = try std.Thread.spawn(.{}, runH3Server, .{&srv});
    defer {
        srv.stop();
        th.join();
    }

    const ip4 = try Io.net.Ip4Address.parse("127.0.0.1", port);
    const addr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = @bitCast(ip4.bytes),
    };
    var ready = false;
    for (0..60) |_| {
        const s_rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
        if (posix.errno(s_rc) == .SUCCESS) {
            const sfd: posix.fd_t = @intCast(s_rc);
            if (posix.errno(posix.system.connect(sfd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in))) == .SUCCESS) {
                _ = posix.system.close(sfd);
                ready = true;
                break;
            }
            _ = posix.system.close(sfd);
        }
        Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.NotListening;

    const uts = posix.uname();
    const machine_name = std.mem.sliceTo(&uts.machine, 0);
    const cpu_model = detectCpuModel(arena, io, machine_name);
    var machine_buf: [256]u8 = undefined;
    const machine = std.fmt.bufPrint(&machine_buf, "{s}, {d} cores, {s}", .{
        cpu_model, cores, @tagName(builtin.os.tag),
    }) catch cpu_model;
    var command_buf: [160]u8 = undefined;
    const command = std.fmt.bufPrint(&command_buf, "zig build rank -- --protocol h3 --connections {d} --warmup {d} --duration {d}", .{
        connections, warmup_s, duration_s,
    }) catch "zig build rank -- --protocol h3";

    const workloads = [_]struct { name: []const u8, depth: usize }{
        .{ .name = "h3-plaintext-keepalive", .depth = 1 },
        .{ .name = "h3-plaintext-multiplex", .depth = 8 },
    };
    var rows: [2]bolt.h3.H3Row = undefined;
    for (workloads, 0..) |w, idx| {
        const metric = try bolt.runH3Load(gpa, port, connections, warmup_s, duration_s, w.depth);
        rows[idx] = .{
            .workload = w.name,
            .rps = metric.rps,
            .p50_ms = metric.p50_ms,
            .p99_ms = metric.p99_ms,
        };
    }
    var text: [1024]u8 = undefined;
    const rendered = bolt.h3.formatH3Measurement(&text, machine, command, &rows);
    try out.writeAll(rendered);
    try out.flush();
}
