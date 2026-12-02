const std = @import("std");
const Io = std.Io;

const bolt = @import("bolt");

const plaintext_req =
    "GET /plaintext HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
const document_req =
    "GET /document HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
const document_expected = "{\"message\":\"Hello, World!\"}";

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

const Config = struct {
    name: []const u8 = "target",
    address: Io.net.IpAddress,
    connections: usize = 64,
    warmup_ns: i96 = 1 * std.time.ns_per_s,
    duration_ns: i96 = 3 * std.time.ns_per_s,
    duration_s: f64 = 3.0,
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

    var name: []const u8 = "target";
    var address_text: []const u8 = "127.0.0.1";
    var port: u16 = 8080;
    var connections: usize = 64;
    var warmup_s: u32 = 1;
    var duration_s: u32 = 3;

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
        } else {
            std.log.err("unknown argument: {s}", .{arg});
            return error.BadArgument;
        }
    }

    const address = try Io.net.IpAddress.parse(address_text, port);
    const cfg: Config = .{
        .name = name,
        .address = address,
        .connections = connections,
        .warmup_ns = @as(i96, warmup_s) * std.time.ns_per_s,
        .duration_ns = @as(i96, duration_s) * std.time.ns_per_s,
        .duration_s = @floatFromInt(duration_s),
    };

    var out_buf: [4096]u8 = undefined;
    var out_writer: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_writer.interface;

    const workloads = [_]Workload{
        .plaintext_keepalive,
        .document_keepalive,
        .plaintext_pipeline,
        .document_pipeline,
    };

    for (workloads) |w| {
        try runWorkload(gpa, io, out, cfg, w);
        try out.flush();
    }
}

fn runWorkload(
    gpa: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    cfg: Config,
    workload: Workload,
) !void {
    const results = try gpa.alloc(WorkerResult, cfg.connections);
    defer {
        for (results) |*r| r.samples.deinit(gpa);
        gpa.free(results);
    }
    for (results) |*r| r.* = .{};

    const start = Io.Clock.awake.now(io);
    const measure_from = start.addDuration(.{ .nanoseconds = cfg.warmup_ns });
    const stop_at = measure_from.addDuration(.{ .nanoseconds = cfg.duration_ns });

    var group: Io.Group = .init;
    for (results) |*slot| {
        try group.concurrent(io, runConnection, .{
            gpa,
            io,
            cfg.address,
            workload,
            measure_from,
            stop_at,
            slot,
        });
    }
    try group.await(io);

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

    const rps = @as(f64, @floatFromInt(completed)) / cfg.duration_s;
    const p50_ms = percentileMs(all_samples, 50);
    const p99_ms = percentileMs(all_samples, 99);

    try out.print(
        "{s:<16} {s:<20} {d:>10.0} req/s   p50 {d:>6.2} ms   p99 {d:>6.2} ms   errors {d}\n",
        .{ cfg.name, workload.name(), rps, p50_ms, p99_ms, failed },
    );
}

fn percentileMs(sorted_ns: []const u64, pct: usize) f64 {
    if (sorted_ns.len == 0) return 0;
    const idx = @min(sorted_ns.len - 1, (sorted_ns.len * pct) / 100);
    return @as(f64, @floatFromInt(sorted_ns[idx])) / @as(f64, std.time.ns_per_ms);
}

fn runConnection(
    gpa: std.mem.Allocator,
    io: Io,
    address: Io.net.IpAddress,
    workload: Workload,
    measure_from: Io.Timestamp,
    stop_at: Io.Timestamp,
    result: *WorkerResult,
) Io.Cancelable!void {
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

    const stream = address.connect(io, .{ .mode = .stream }) catch {
        result.failed += 1;
        return;
    };
    defer stream.close(io);

    var recv_buf: [16384]u8 = undefined;
    var send_buf: [1024]u8 = undefined;
    var conn_reader = stream.reader(io, &recv_buf);
    var conn_writer = stream.writer(io, &send_buf);
    const in = &conn_reader.interface;
    const out = &conn_writer.interface;

    while (true) {
        const t0 = Io.Clock.awake.now(io);
        if (t0.nanoseconds >= stop_at.nanoseconds) break;

        out.writeAll(batch) catch {
            result.failed += 1;
            return;
        };
        out.flush() catch {
            result.failed += 1;
            return;
        };

        for (0..depth) |_| {
            readOneResponse(in, expected) catch {
                result.failed += 1;
                return;
            };
        }

        const t1 = Io.Clock.awake.now(io);
        if (t0.nanoseconds >= measure_from.nanoseconds and t1.nanoseconds <= stop_at.nanoseconds) {
            result.completed += depth;
            const elapsed: u64 = @intCast(@max(0, t1.nanoseconds - t0.nanoseconds));
            result.samples.append(gpa, elapsed) catch {};
        }
    }
}

fn readOneResponse(in: *Io.Reader, expected_body: []const u8) !void {
    var content_length: ?usize = null;
    var line_idx: usize = 0;
    while (true) : (line_idx += 1) {
        const raw = try in.takeDelimiterExclusive('\n');
        in.toss(1);
        const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
        if (line.len == 0) break;
        if (line_idx == 0) {
            if (!std.mem.startsWith(u8, line, "HTTP/1.1 200")) return error.BadStatus;
            continue;
        }
        if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
            const rest = std.mem.trim(u8, line["content-length:".len..], " \t");
            content_length = try std.fmt.parseInt(usize, rest, 10);
        }
    }

    const len = content_length orelse return error.MissingContentLength;
    if (len != expected_body.len) return error.UnexpectedLength;
    const body = try in.take(len);
    if (!std.mem.eql(u8, body, expected_body)) return error.BadBody;
}
