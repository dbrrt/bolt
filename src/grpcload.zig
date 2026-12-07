const std = @import("std");
const Io = std.Io;
const posix = std.posix;

const conn = @import("conn.zig");
const h2 = @import("h2.zig");
const hpack = @import("hpack.zig");
const loadgen = @import("loadgen.zig");

const Slot = struct {
    id: u31 = 0,
    status_ok: bool = false,
    trailer_ok: bool = false,
    overflow: bool = false,
    body_len: usize = 0,
    body: [24]u8 = undefined,
    done: bool = false,
};

const LoadResult = struct {
    completed: u64 = 0,
    failed: u64 = 0,
    hist: loadgen.LatencyHistogram = .{},
};

/// Cleartext prior-knowledge unary gRPC load. A sample counts when the trailer
/// `grpc-status` is `0` and the message is `Hello, World!`. Not a public client.
pub fn run(
    gpa: std.mem.Allocator,
    io: Io,
    addr: posix.sockaddr.in,
    connections: usize,
    warmup_s: u32,
    duration_s: u32,
    depth: usize,
) !loadgen.RunMetric {
    const results = try gpa.alloc(LoadResult, connections);
    defer gpa.free(results);
    for (results) |*r| r.* = .{};

    const start = Io.Clock.awake.now(io);
    const measure_from = start.addDuration(.{ .nanoseconds = @as(i96, warmup_s) * std.time.ns_per_s });
    const stop_at = measure_from.addDuration(.{ .nanoseconds = @as(i96, duration_s) * std.time.ns_per_s });

    const threads = try gpa.alloc(std.Thread, connections);
    defer gpa.free(threads);
    var spawned: usize = 0;
    for (results, 0..) |*slot, idx| {
        threads[idx] = try std.Thread.spawn(.{}, connection, .{
            io, addr, depth, measure_from, stop_at, slot,
        });
        spawned += 1;
    }
    for (threads[0..spawned]) |t| t.join();

    var completed: u64 = 0;
    var failed: u64 = 0;
    var merged = loadgen.LatencyHistogram{};
    for (results) |*r| {
        completed += r.completed;
        failed += r.failed;
        merged.mergeFrom(&r.hist);
    }
    const seconds: f64 = @floatFromInt(duration_s);
    return .{
        .rps = if (seconds == 0) 0 else @as(f64, @floatFromInt(completed)) / seconds,
        .p50_ms = merged.percentileMs(50),
        .p99_ms = merged.percentileMs(99),
        .errors = failed,
    };
}

/// `POST /Greeter/SayHello` with `content-type: application/grpc` and `te: trailers`.
pub fn encodeCall(dst: []u8) usize {
    var n: usize = 0;
    n += hpack.writeIndexed(dst[n..], 3);
    n += hpack.writeIndexed(dst[n..], 6);
    n += hpack.writeLiteral(dst[n..], 4, "", "/Greeter/SayHello");
    n += hpack.writeLiteral(dst[n..], 1, "", "127.0.0.1");
    n += hpack.writeLiteral(dst[n..], hpack.staticNameIndex("content-type"), "", "application/grpc");
    n += hpack.writeLiteral(dst[n..], null, "te", "trailers");
    return n;
}

fn connection(
    io: Io,
    addr: posix.sockaddr.in,
    depth: usize,
    measure_from: Io.Timestamp,
    stop_at: Io.Timestamp,
    result: *LoadResult,
) void {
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

    var block: [160]u8 = undefined;
    const bn = encodeCall(&block);
    var open_buf: [80]u8 = undefined;
    var op: usize = 0;
    @memcpy(open_buf[0..h2.preface.len], h2.preface);
    op = h2.preface.len;
    h2.appendFrame(&open_buf, &op, .settings, 0, 0, &.{});
    var grant = [_]u8{ 0x00, 0x10, 0x00, 0x00 };
    h2.appendFrame(&open_buf, &op, .window_update, 0, 0, &grant);
    if (!writeAllFd(fd, open_buf[0..op])) {
        result.failed += 1;
        return;
    }

    const empty = [_]u8{ 0, 0, 0, 0, 0 };
    var next_id: u32 = 1;
    var rbuf: [32768]u8 = undefined;
    var rlen: usize = 0;
    var pending_window: u32 = 0;
    var table = hpack.DynamicTable{};
    while (true) {
        const t0 = Io.Clock.awake.now(io);
        if (t0.nanoseconds >= stop_at.nanoseconds) break;
        if (next_id > std.math.maxInt(u31) - 16) break;

        var slots: [8]Slot = undefined;
        var batch: [2048]u8 = undefined;
        var pos: usize = 0;
        if (pending_window > 0) {
            var win: [4]u8 = undefined;
            std.mem.writeInt(u32, &win, pending_window, .big);
            h2.appendFrame(&batch, &pos, .window_update, 0, 0, &win);
            pending_window = 0;
        }
        const nstream = @min(depth, slots.len);
        for (0..nstream) |i| {
            const id: u31 = @intCast(next_id);
            next_id += 2;
            slots[i] = .{ .id = id };
            h2.appendFrame(&batch, &pos, .headers, 0x4, id, block[0..bn]);
            h2.appendFrame(&batch, &pos, .data, 0x1, id, &empty);
        }
        if (!writeAllFd(fd, batch[0..pos])) {
            result.failed += 1;
            return;
        }

        var cursor: usize = 0;
        var done: usize = 0;
        var good: usize = 0;
        while (done < nstream) {
            var i = cursor;
            if (h2.nextFrame(rbuf[0..rlen], &i)) |fr| {
                cursor = i;
                noteFrame(fd, fr, slots[0..nstream], &done, &good, &pending_window, &table);
                continue;
            }
            if (cursor > 0) {
                const remain = rlen - cursor;
                if (remain > 0) std.mem.copyForwards(u8, rbuf[0..remain], rbuf[cursor..rlen]);
                rlen = remain;
                cursor = 0;
            }
            if (rlen == rbuf.len) {
                result.failed += 1;
                return;
            }
            var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
            const ready = posix.poll(&pfd, 2000) catch {
                result.failed += 1;
                return;
            };
            if (ready == 0) {
                result.failed += nstream - done;
                return;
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
        if (cursor > 0) {
            const remain = rlen - cursor;
            if (remain > 0) std.mem.copyForwards(u8, rbuf[0..remain], rbuf[cursor..rlen]);
            rlen = remain;
        }
        const t1 = Io.Clock.awake.now(io);
        if (t0.nanoseconds >= measure_from.nanoseconds and t1.nanoseconds <= stop_at.nanoseconds) {
            result.completed += good;
            result.failed += nstream - good;
            if (good == nstream) {
                const elapsed: u64 = @intCast(@max(@as(i96, 0), t1.nanoseconds - t0.nanoseconds));
                result.hist.recordNs(elapsed);
            }
        }
    }
}

fn noteFrame(
    fd: posix.fd_t,
    fr: h2.Parsed,
    slots: []Slot,
    done: *usize,
    good: *usize,
    pending_window: *u32,
    table: *hpack.DynamicTable,
) void {
    if (fr.kind == .settings and (fr.flags & 0x1) == 0) {
        var frame: [9]u8 = undefined;
        var n: usize = 0;
        h2.appendFrame(&frame, &n, .settings, 0x1, 0, &.{});
        _ = writeAllFd(fd, frame[0..n]);
    }
    if (fr.kind == .data and fr.payload.len > 0) pending_window.* +|= @intCast(fr.payload.len);
    var slot: ?*Slot = null;
    for (slots) |*s| {
        if (s.id == fr.stream_id and !s.done) {
            slot = s;
            break;
        }
    }
    const s = slot orelse return;
    const end = (fr.flags & 0x1) != 0 and (fr.kind == .data or fr.kind == .headers);
    if (fr.kind == .headers) {
        if (end) s.trailer_ok = grpcStatus0(table, fr.payload) else {
            _ = grpcStatus0(table, fr.payload);
            if (statusIs200(fr.payload)) s.status_ok = true;
        }
    }
    if (fr.kind == .data) {
        const room = s.body.len - s.body_len;
        const n = @min(room, fr.payload.len);
        @memcpy(s.body[s.body_len..][0..n], fr.payload[0..n]);
        s.body_len += n;
        if (fr.payload.len > room) s.overflow = true;
    }
    if (!end) return;
    s.done = true;
    done.* += 1;
    if (s.status_ok and s.trailer_ok and !s.overflow and messageOk(s.body[0..s.body_len])) good.* += 1;
}

fn messageOk(bytes: []const u8) bool {
    if (bytes.len < 5 or bytes[0] != 0) return false;
    const n: usize = std.mem.readInt(u32, bytes[1..5], .big);
    if (n != conn.plaintext_body.len or bytes.len != 5 + n) return false;
    return std.mem.eql(u8, bytes[5..], conn.plaintext_body);
}

fn grpcStatus0(table: *hpack.DynamicTable, payload: []const u8) bool {
    var headers: [32]hpack.Header = undefined;
    var arena: [2048]u8 = undefined;
    const decoded = hpack.decode(table, payload, &headers, &arena) catch return false;
    for (headers[0..decoded.headers]) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "grpc-status")) return std.mem.eql(u8, h.value, "0");
    }
    return false;
}

fn statusIs200(payload: []const u8) bool {
    if (std.mem.indexOfScalar(u8, payload, 0x88) != null) return true;
    if (std.mem.indexOf(u8, payload, "200") != null) return true;
    return std.mem.indexOf(u8, payload, &[_]u8{ 0x08, 0x82, 0x10, 0x01 }) != null;
}

fn writeAllFd(fd: posix.fd_t, bytes: []const u8) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        const wrc = posix.system.write(fd, bytes[off..].ptr, bytes.len - off);
        switch (posix.errno(wrc)) {
            .SUCCESS => off += @intCast(wrc),
            .INTR => continue,
            else => return false,
        }
    }
    return true;
}

test "benchmark SayHello is one unary call" {
    var block: [160]u8 = undefined;
    const bn = encodeCall(&block);
    var req: [512]u8 = undefined;
    var pos: usize = 0;
    @memcpy(req[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(&req, &pos, .settings, 0, 0, &.{});
    h2.appendFrame(&req, &pos, .headers, 0x4, 1, block[0..bn]);
    const empty = [_]u8{ 0, 0, 0, 0, 0 };
    h2.appendFrame(&req, &pos, .data, 0x1, 1, &empty);

    var out: [2048]u8 = undefined;
    var body: [64]u8 = undefined;
    const got = try h2.serveBuffer(std.testing.allocator, req[0..pos], .{ .grpc = true }, conn.benchmarkHandler, &out, &body);
    try std.testing.expect(got.keep_open);
    try std.testing.expectEqual(@as(usize, 1), got.handler_calls);
    try std.testing.expect(std.mem.indexOf(u8, got.written, conn.plaintext_body) != null);
    try std.testing.expect(std.mem.indexOf(u8, got.written, "grpc-status") != null);
}
