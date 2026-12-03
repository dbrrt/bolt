const std = @import("std");
const Io = std.Io;
const posix = std.posix;

const parse = @import("parse.zig");
const conn = @import("conn.zig");

pub const plaintext_req = "GET /plaintext HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
pub const document_req = "GET /document HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
pub const document_expected = "{\"message\":\"Hello, World!\"}";

pub const Workload = enum {
    plaintext_keepalive,
    document_keepalive,
    plaintext_pipeline,
    document_pipeline,

    pub fn name(w: Workload) []const u8 {
        return switch (w) {
            .plaintext_keepalive => "plaintext-keepalive",
            .document_keepalive => "document-keepalive",
            .plaintext_pipeline => "plaintext-pipeline",
            .document_pipeline => "document-pipeline",
        };
    }

    pub fn requestBytes(w: Workload) []const u8 {
        return switch (w) {
            .plaintext_keepalive, .plaintext_pipeline => plaintext_req,
            .document_keepalive, .document_pipeline => document_req,
        };
    }

    pub fn expectedBody(w: Workload) []const u8 {
        return switch (w) {
            .plaintext_keepalive, .plaintext_pipeline => conn.plaintext_body,
            .document_keepalive, .document_pipeline => document_expected,
        };
    }

    pub fn pipelineDepth(w: Workload) usize {
        return switch (w) {
            .plaintext_keepalive, .document_keepalive => 1,
            .plaintext_pipeline, .document_pipeline => 8,
        };
    }
};

pub const RunMetric = struct {
    rps: f64,
    p50_ms: f64,
    p99_ms: f64,
    errors: u64,
};

/// Zero-allocation latency histogram recording 100% of measured batches across
/// the full benchmark window in a compact 4 KiB per-thread footprint:
/// - Buckets `0..512`: 10 µs resolution (`0.00 ms .. 5.12 ms`)
/// - Buckets `512..1023`: 200 µs resolution (`5.12 ms .. 107.32 ms`)
/// - Bucket `1023`: overflow (`>= 107.32 ms`)
pub const LatencyHistogram = struct {
    pub const fine_buckets = 512;
    pub const coarse_buckets = 511;
    pub const total_buckets = fine_buckets + coarse_buckets + 1; // 1024

    counts: [total_buckets]u32 = [_]u32{0} ** total_buckets,
    total_samples: u64 = 0,

    pub inline fn recordNs(self: *LatencyHistogram, elapsed_ns: u64) void {
        const ten_us = elapsed_ns / 10_000;
        const idx: usize = if (ten_us < fine_buckets)
            @intCast(ten_us)
        else blk: {
            const coarse_idx = (ten_us - fine_buckets) / 20;
            break :blk if (coarse_idx < coarse_buckets)
                fine_buckets + @as(usize, @intCast(coarse_idx))
            else
                total_buckets - 1;
        };
        self.counts[idx] +|= 1;
        self.total_samples += 1;
    }

    pub fn mergeFrom(self: *LatencyHistogram, other: *const LatencyHistogram) void {
        for (&self.counts, other.counts) |*dst, src| {
            dst.* +|= src;
        }
        self.total_samples += other.total_samples;
    }

    pub fn percentileMs(self: *const LatencyHistogram, pct: usize) f64 {
        if (self.total_samples == 0) return 0;
        const target = @max(@as(u64, 1), (self.total_samples * @as(u64, pct)) / 100);
        var cumulative: u64 = 0;
        for (self.counts, 0..) |c, idx| {
            cumulative += c;
            if (cumulative >= target) {
                if (idx < fine_buckets) {
                    return @as(f64, @floatFromInt(idx)) * 0.01;
                } else if (idx < fine_buckets + coarse_buckets) {
                    const coarse_offset = idx - fine_buckets;
                    return 5.12 + (@as(f64, @floatFromInt(coarse_offset)) * 0.2);
                } else {
                    return 107.32;
                }
            }
        }
        return 107.32;
    }
};

const WorkerResult = struct {
    completed: u64 = 0,
    failed: u64 = 0,
    hist: LatencyHistogram = .{},
};

pub fn runLoad(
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
    defer gpa.free(results);
    for (results) |*r| r.* = .{};

    const start = Io.Clock.awake.now(io);
    const measure_from = start.addDuration(.{ .nanoseconds = warmup_ns });
    const stop_at = measure_from.addDuration(.{ .nanoseconds = duration_ns });

    const threads = try gpa.alloc(std.Thread, connections);
    defer gpa.free(threads);

    var spawned: usize = 0;
    for (results, 0..) |*slot, idx| {
        threads[idx] = try std.Thread.spawn(.{}, runConnection, .{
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
    var merged = try gpa.create(LatencyHistogram);
    defer gpa.destroy(merged);
    merged.* = .{};

    for (results) |*r| {
        completed += r.completed;
        failed += r.failed;
        merged.mergeFrom(&r.hist);
    }

    return .{
        .rps = @as(f64, @floatFromInt(completed)) / duration_s,
        .p50_ms = merged.percentileMs(50),
        .p99_ms = merged.percentileMs(99),
        .errors = failed,
    };
}

fn runConnection(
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
            const elapsed: u64 = @intCast(@max(0, t1.nanoseconds - t0.nanoseconds));
            result.hist.recordNs(elapsed);
        }
    }
}

pub fn consumeOneResponse(buf: []const u8, expected_body: []const u8) ?usize {
    const hdr_end = parse.findHeaderEnd(buf) orelse return null;
    const body_start = hdr_end + 4;
    if (buf.len < body_start + expected_body.len) return null;
    if (!std.mem.startsWith(u8, buf, "HTTP/1.1 200")) return null;
    const body = buf[body_start .. body_start + expected_body.len];
    if (!std.mem.eql(u8, body, expected_body)) return null;
    return body_start + expected_body.len;
}

test "LatencyHistogram records and computes percentiles without allocation" {
    var h: LatencyHistogram = .{};
    for (0..99) |_| h.recordNs(250_000); // 0.25 ms
    h.recordNs(1_500_000); // 1.50 ms
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), h.percentileMs(50), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), h.percentileMs(99), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 1.50), h.percentileMs(100), 0.001);
}
