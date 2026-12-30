//! Test-only HTTP/3 client. Not part of the public export list in `root.zig`.
const std = @import("std");
const posix = std.posix;
const conn = @import("conn.zig");
const h3 = @import("h3.zig");
const loadgen = @import("loadgen.zig");
const h3_fixture = @import("h3_fixture.zig");
const quic = @import("quic.zig");
const quic_loss = @import("quic_loss.zig");
const quic_tls = @import("quic_tls.zig");

pub const PipeMode = enum {
    reliable,
    lossy,
};

pub const Fetch = struct {
    status: u16,
    body: []const u8,
    /// Times the client gave up waiting and sent everything again.
    timeouts: usize = 0,
};

/// One GET on a private in-process QUIC v1 connection. `body_buf` receives the response body.
pub fn get(handler: conn.Handler, path: []const u8, authority: []const u8, body_buf: []u8) !Fetch {
    const id = try quic_tls.loadIdentity(h3_fixture.cert_pem, h3_fixture.key_pem);
    const local = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const original = [_]u8{ 8, 7, 6, 5, 4, 3, 2, 1 };
    const server_cid = [_]u8{ 9, 9, 9, 9, 9, 9, 9, 9 };
    var client = try quic_tls.Handshake.initClient([_]u8{0x11} ** 32, [_]u8{0x21} ** 32, local, original);
    var server = try quic_tls.Handshake.initServer(&id, [_]u8{0x22} ** 32, [_]u8{0x31} ** 32, server_cid);
    server.peer_cid = local;
    server.original_dcid = original;
    client.peer_cid = server_cid;
    try client.writeClientHello();
    const initial_keys = quic_tls.initialLevel(&original);

    var frame: [1200]u8 = undefined;
    var packet: [1500]u8 = undefined;
    var plain: [1400]u8 = undefined;
    const client_crypto = try quic.writeCrypto(&frame, client.initial_send[0..client.initial_send_len]);
    var pn = try quic.writeLongPacket(&packet, .initial, &original, &local, frame[0..client_crypto], initial_keys.client, 0, 1200);
    const opened = try quic.openLongPayload(packet[0..pn], initial_keys.client, &plain);
    var crypto_buf: [1200]u8 = undefined;
    const crypto_len = try quic.readCrypto(plain[0..opened.payload_len], &crypto_buf);
    try server.acceptInitial(crypto_buf[0..crypto_len]);

    const server_crypto = try quic.writeCrypto(&frame, server.initial_send[0..server.initial_send_len]);
    pn = try quic.writeLongPacket(&packet, .initial, &local, &server_cid, frame[0..server_crypto], initial_keys.server, 0, 0);
    const server_initial = try quic.openLongPayload(packet[0..pn], initial_keys.server, &plain);
    const server_hello_len = try quic.readCrypto(plain[0..server_initial.payload_len], &crypto_buf);
    try client.acceptInitial(crypto_buf[0..server_hello_len]);

    var hs_frame: [2400]u8 = undefined;
    var hs_packet: [2600]u8 = undefined;
    var hs_plain: [2400]u8 = undefined;
    const flight = try quic.writeCrypto(&hs_frame, server.handshake_send[0..server.handshake_send_len]);
    const hs_keys_s = quic_tls.quicKeys(server.server_hs_secret, server.suite);
    pn = try quic.writeLongPacket(&hs_packet, .handshake, &local, &server_cid, hs_frame[0..flight], hs_keys_s, 0, 0);
    const hs_open = try quic.openLongPayload(hs_packet[0..pn], hs_keys_s, &hs_plain);
    const flight_len = try quic.readCrypto(hs_plain[0..hs_open.payload_len], &hs_frame);
    try client.acceptHandshake(hs_frame[0..flight_len]);

    const client_fin = try quic.writeCrypto(&frame, client.handshake_send[0..client.handshake_send_len]);
    const hs_keys_c = quic_tls.quicKeys(client.client_hs_secret, client.suite);
    pn = try quic.writeLongPacket(&packet, .handshake, &server_cid, &local, frame[0..client_fin], hs_keys_c, 0, 0);
    const fin_open = try quic.openLongPayload(packet[0..pn], hs_keys_c, &plain);
    const fin_len = try quic.readCrypto(plain[0..fin_open.payload_len], &crypto_buf);
    try server.acceptHandshake(crypto_buf[0..fin_len]);
    if (!client.done or !server.done) return error.Crypto;

    var req: [512]u8 = undefined;
    const req_n = try h3.writeGet(&req, path, authority);
    const app_c = quic_tls.quicKeys(client.client_app_secret, client.suite);
    var app_packet: [1500]u8 = undefined;
    pn = try quic.writeShortPacket(&app_packet, &server_cid, req[0..req_n], app_c, 0);
    var app_plain: [1400]u8 = undefined;
    const app_open = try quic.openShortPayload(app_packet[0..pn], 8, app_c, &app_plain);
    var reply_frames: [1500]u8 = undefined;
    const reply_n = try h3.writeReply(.{ .max_head_len = 8192, .max_body_len = 1048576 }, app_plain[0..app_open.payload_len], handler, &reply_frames);
    const app_s = quic_tls.quicKeys(server.server_app_secret, server.suite);
    pn = try quic.writeShortPacket(&app_packet, &local, reply_frames[0..reply_n], app_s, 0);
    const resp_open = try quic.openShortPayload(app_packet[0..pn], 8, app_s, &app_plain);
    const reply = try h3.readReply(app_plain[0..resp_open.payload_len], body_buf);
    return .{ .status = reply.status, .body = body_buf[0..reply.body_len] };
}

pub const BatchStats = struct {
    matched: usize = 0,
    dropped: u64 = 0,
    duplicated: u64 = 0,
    reordered: u64 = 0,
    cwnd: u64 = 0,
};

/// `nbatches` rounds of three GETs on one connection. `.lossy` drops, reorders, and duplicates that round.
pub fn runBatches(handler: conn.Handler, nbatches: usize, mode: PipeMode) !BatchStats {
    const qconn = quic.create(std.heap.page_allocator) catch return error.NoSpace;
    defer quic.destroy(std.heap.page_allocator, qconn);
    qconn.used = true;
    var stats = BatchStats{};
    var recovery = quic.Recovery{};
    if (mode == .reliable) {
        var first: u64 = 0;
        for (0..nbatches) |batch| {
            try oneBatch(qconn, handler, first, batch == 0, &stats);
            h3.releaseAnswered(qconn);
            first += 12;
        }
    } else {
        try lossyBatch(qconn, handler, &recovery, &stats);
    }
    stats.cwnd = recovery.cwnd;
    return stats;
}

fn oneBatch(qconn: *quic.QuicConn, handler: conn.Handler, first: u64, controls: bool, stats: *BatchStats) !void {
    const paths = [_][]const u8{ "/a", "/b", "/c" };
    var req: [1024]u8 = undefined;
    const rn = try h3.writeGets(&req, &paths, "localhost", first, controls);
    var resp: [2048]u8 = undefined;
    const sn = try h3.serve(qconn, .{}, req[0..rn], handler, &resp);
    var body: [32]u8 = undefined;
    for (paths, 0..) |path, i| {
        const reply = try h3.readReplyOn(resp[0..sn], first + @as(u64, @intCast(i)) * 4, &body);
        if (reply.status != 200 or !std.mem.eql(u8, body[0..reply.body_len], path)) return error.BadBody;
        stats.matched += 1;
    }
}

fn lossyBatch(qconn: *quic.QuicConn, handler: conn.Handler, recovery: *quic.Recovery, stats: *BatchStats) !void {
    const paths = [_][]const u8{ "/a", "/b", "/c" };
    var req: [1024]u8 = undefined;
    const rn = try h3.writeGets(&req, &paths, "localhost", 0, true);
    var pipe = quic.LossyPipe{};
    var cached: [2048]u8 = undefined;
    var cached_len: usize = 0;
    var have = [3]bool{ false, false, false };
    const ops = [_]quic.PipeOp{ .drop, .hold, .deliver };
    for (ops, 0..) |op, step| {
        quic.onPacketSent(recovery, rn);
        var primary: [2048]u8 = undefined;
        var secondary: [2048]u8 = undefined;
        const d = pipe.push(op, req[0..rn], &primary, &secondary);
        if (op == .drop) quic.onLoss(recovery, rn);
        if (d.first == 0 and d.second == 0) continue;
        quic.onAck(recovery, @intCast(d.first));
        const response = try answerFrames(qconn, handler, primary[0..d.first], &cached, &cached_len);
        if (d.second != 0) _ = try answerFrames(qconn, handler, secondary[0..d.second], &cached, &cached_len);
        const back = pipe.push(if (step == 2) .duplicate else .deliver, response, &primary, &secondary);
        if (back.first != 0) try takeBodies(primary[0..back.first], &have);
        if (back.second != 0) try takeBodies(secondary[0..back.second], &have);
    }
    if (pipe.held_len != 0) {
        var late: [2048]u8 = undefined;
        const n = pipe.release(&late);
        if (n != 0) {
            const response = try answerFrames(qconn, handler, late[0..n], &cached, &cached_len);
            try takeBodies(response, &have);
        }
    }
    for (paths, 0..) |path, i| {
        if (!have[i]) return error.BadBody;
        _ = path;
    }
    stats.matched += 3;
    stats.dropped = pipe.dropped;
    stats.duplicated = pipe.duplicated;
    stats.reordered = pipe.reordered;
}

fn answerFrames(qconn: *quic.QuicConn, handler: conn.Handler, request: []const u8, cached: []u8, cached_len: *usize) ![]const u8 {
    var resp: [2048]u8 = undefined;
    const sn = try h3.serve(qconn, .{}, request, handler, &resp);
    if (sn == 0) {
        if (cached_len.* == 0) return error.BadBody;
        return cached[0..cached_len.*];
    }
    if (sn > cached.len) return error.NoSpace;
    @memcpy(cached[0..sn], resp[0..sn]);
    cached_len.* = sn;
    return cached[0..cached_len.*];
}

fn takeBodies(payload: []const u8, have: *[3]bool) !void {
    var body: [32]u8 = undefined;
    const paths = [_][]const u8{ "/a", "/b", "/c" };
    for (paths, 0..) |path, i| {
        const reply = h3.readReplyOn(payload, @as(u64, @intCast(i)) * 4, &body) catch continue;
        if (reply.body_len != path.len or !std.mem.eql(u8, body[0..reply.body_len], path)) return error.BadBody;
        have[i] = true;
    }
}

/// One GET against an HTTP/3 server already listening on `127.0.0.1:port`.
pub fn fetch(port: u16, path: []const u8, authority: []const u8, body_buf: []u8) !Fetch {
    return fetchWith("127.0.0.1", port, path, authority, body_buf, true, null, null, "", patience_ms);
}

/// `fetch` by a client that waits `wait_ms` in silence before it repeats anything.
pub fn fetchPatient(port: u16, path: []const u8, body_buf: []u8, wait_ms: i32) !Fetch {
    return fetchWith("127.0.0.1", port, path, "localhost", body_buf, true, null, null, "", wait_ms);
}

/// One request to `host`:`port`. `expect_der` is the certificate the handshake must present.
pub fn fetchPublic(host: []const u8, port: u16, path: []const u8, authority: []const u8, body_buf: []u8, expect_der: []const u8) !Fetch {
    return fetchWith(host, port, path, authority, body_buf, true, null, null, expect_der, patience_ms);
}

/// Handshake with `alpn`, send `frames` as one 1-RTT packet, and return the server's 1-RTT payload.
pub fn fetchFrames(port: u16, alpn: []const u8, frames: []const u8, out: []u8) ![]const u8 {
    const got = try fetchWith("127.0.0.1", port, "/", "localhost", out, false, alpn, frames, "", patience_ms);
    return got.body;
}

/// `fetch`, with the choice of checking the certificate's own signature. Load generators turn it off
/// so the measurement is the server's handshake and not a second P-256 verification in the client.
fn fetchWith(
    host: []const u8,
    port: u16,
    path: []const u8,
    authority: []const u8,
    body_buf: []u8,
    verify_cert: bool,
    alpn: ?[]const u8,
    raw: ?[]const u8,
    expect_der: []const u8,
    wait_ms: i32,
) !Fetch {
    const fd = try udpSocket();
    defer _ = posix.system.close(fd);

    var seed: [32]u8 = undefined;
    var random_bytes: [32]u8 = undefined;
    var local: [8]u8 = undefined;
    var original: [8]u8 = undefined;
    quic.randomBytes(&seed);
    quic.randomBytes(&random_bytes);
    quic.randomBytes(&local);
    quic.randomBytes(&original);
    var client = try quic_tls.Handshake.initClient(seed, random_bytes, local, original);
    client.verify_cert_signature = verify_cert;
    client.expect_der = expect_der;
    if (alpn) |name| try client.setAlpn(&.{name});
    try client.writeClientHello();

    var frame: [1200]u8 = undefined;
    var packet: [1500]u8 = undefined;
    const client_crypto = try quic.writeCrypto(&frame, client.initial_send[0..client.initial_send_len]);
    const initial_keys = quic_tls.initialLevel(&original);
    const pn = try quic.writeLongPacket(&packet, .initial, &original, &local, frame[0..client_crypto], initial_keys.client, 0, 1200);
    try sendUdp(fd, host, port, packet[0..pn]);

    var recv_buf: [4096]u8 = undefined;
    var plain: [4096]u8 = undefined;
    var server_cid: [8]u8 = [_]u8{0} ** 8;
    var have_server = false;
    var initial_re: CryptoReasm = .{};
    var hs_re: CryptoReasm = .{};
    var resp_re: StreamReasm = .{};
    var app: App = .{ .fd = fd, .host = host, .port = port, .server_cid = &server_cid };
    var hs_pn: u64 = 0;
    var req: [512]u8 = undefined;
    const req_bytes = if (raw) |frames| frames else req[0..try h3.writeGet(&req, path, authority)];

    // Each timeout is `wait_ms` without a datagram. Everything unanswered is sent again.
    var timeouts: usize = 0;
    while (timeouts < 16) {
        const received: ?[]u8 = recvUdpFor(fd, &recv_buf, wait_ms) catch |err| blk: {
            if (err != error.Timeout) return err;
            timeouts += 1;
            break :blk null;
        };
        const long = if (received) |got| (got[0] & 0x80) != 0 else false;
        if (long) try ingestServer(&client, &server_cid, &have_server, &initial_re, &hs_re, received.?, &plain);
        if (!(client.done and have_server)) {
            if (received == null) try sendUdp(fd, host, port, packet[0..pn]);
            continue;
        }
        if (long or received == null) {
            // The first flight, a repeated one because Finished was lost, or silence.
            app.send_keys = quic_tls.quicKeys(client.client_app_secret, client.suite);
            const fin_crypto = try quic.writeCrypto(&frame, client.handshake_send[0..client.handshake_send_len]);
            const hs_keys = quic_tls.quicKeys(client.client_hs_secret, client.suite);
            var fin: [1500]u8 = undefined;
            const fin_n = try quic.writeLongPacket(&fin, .handshake, &server_cid, &local, frame[0..fin_crypto], hs_keys, hs_pn, 0);
            hs_pn += 1;
            try sendUdp(fd, host, port, fin[0..fin_n]);
            try app.send(req_bytes);
            continue;
        }
        const app_s = quic_tls.quicKeys(client.server_app_secret, client.suite);
        const opened = quic.openShortPayload(received.?, 8, app_s, &plain) catch continue;
        const payload = plain[0..opened.payload_len];
        app.note(opened.packet_number, payload);
        if (raw != null) {
            if (!hasStream(payload)) continue;
            if (payload.len > body_buf.len) return error.NoSpace;
            @memcpy(body_buf[0..payload.len], payload);
            app.send(&close_frame) catch {};
            return .{ .status = 200, .body = body_buf[0..payload.len] };
        }
        if (!try pushStream0(&resp_re, payload)) {
            try app.acknowledge();
            continue;
        }
        var wrapped: [4096]u8 = undefined;
        const wn = try wrapStream(&wrapped, resp_re.buf[0..resp_re.have]);
        const reply = try h3.readReply(wrapped[0..wn], body_buf);
        app.send(&close_frame) catch {};
        return .{ .status = reply.status, .body = body_buf[0..reply.body_len], .timeouts = timeouts };
    }
    return error.Timeout;
}

/// How long the client waits for a datagram.
const patience_ms = 500;

const close_frame = [_]u8{ 0x1c, 0x00, 0x00, 0x00 };

/// The client's 1-RTT packet number space.
const App = struct {
    fd: posix.fd_t,
    host: []const u8,
    port: u16,
    server_cid: *const [8]u8,
    send_keys: quic_tls.DirectionalKeys = .{},
    pn: u64 = 0,
    recv: quic_loss.RecvSpace = .{},

    fn note(self: *App, pn: u64, payload: []const u8) void {
        _ = self.recv.add(pn);
        if (quic_loss.needsAck(payload)) self.recv.ack_due = true;
    }

    /// One packet: an ACK frame when anything was received, then `frames`.
    fn send(self: *App, frames: []const u8) !void {
        var plain: [4096]u8 = undefined;
        var n = self.recv.writeAck(plain[0..quic_loss.max_ack_len]);
        if (n + frames.len > plain.len) return error.NoSpace;
        @memcpy(plain[n..][0..frames.len], frames);
        n += frames.len;
        var packet: [4200]u8 = undefined;
        const len = try quic.writeShortPacket(&packet, self.server_cid, plain[0..n], self.send_keys, self.pn);
        self.pn += 1;
        self.recv.ack_due = false;
        try sendUdp(self.fd, self.host, self.port, packet[0..len]);
    }

    fn acknowledge(self: *App) !void {
        if (self.recv.ack_due) try self.send(&.{});
    }
};

fn hasStream(payload: []const u8) bool {
    const Seen = struct {
        fn visit(ctx: *anyopaque, _: quic.StreamSlice) void {
            const seen: *bool = @ptrCast(ctx);
            seen.* = true;
        }
    };
    var seen = false;
    quic.readStreams(payload, &seen, Seen.visit);
    return seen;
}

const CryptoReasm = struct {
    buf: [8192]u8 = undefined,
    contig: usize = 0,
    fed: usize = 0,
};

const StreamReasm = struct {
    buf: [4096]u8 = undefined,
    have: usize = 0,
    got: std.StaticBitSet(4096) = .initEmpty(),
    /// Stream length. Known once a frame with FIN arrives.
    end: ?usize = null,
};

pub const LoadResult = struct {
    requests: u64,
    errors: u64,
    rps: f64,
    p50_ms: f64,
    p99_ms: f64,
};

/// Full handshake and one GET per sample. `connections` threads share the measured window.
pub fn runLoad(
    allocator: std.mem.Allocator,
    port: u16,
    connections: usize,
    warmup_s: u32,
    duration_s: u32,
) !LoadResult {
    const nconn = @max(connections, 1);
    const cap: usize = 65536;
    const samples = try allocator.alloc(u64, nconn * cap);
    defer allocator.free(samples);
    const workers = try allocator.alloc(LoadWorker, nconn);
    defer allocator.free(workers);

    const start = monoNs();
    const warmup_ns = start + @as(i128, warmup_s) * std.time.ns_per_s;
    const end_ns = warmup_ns + @as(i128, duration_s) * std.time.ns_per_s;
    var threads = try allocator.alloc(std.Thread, nconn);
    defer allocator.free(threads);

    for (workers, 0..) |*w, i| {
        w.* = .{
            .port = port,
            .warmup_ns = warmup_ns,
            .end_ns = end_ns,
            .samples = samples[i * cap ..][0..cap],
        };
        threads[i] = try std.Thread.spawn(.{}, loadWorker, .{w});
    }
    for (threads) |th| th.join();

    var requests: u64 = 0;
    var errors: u64 = 0;
    var total: usize = 0;
    for (workers) |*w| {
        requests += w.requests;
        errors += w.errors;
        total += w.n;
    }
    var flat = try allocator.alloc(u64, total);
    defer allocator.free(flat);
    var at: usize = 0;
    for (workers) |*w| {
        @memcpy(flat[at..][0..w.n], w.samples[0..w.n]);
        at += w.n;
    }
    std.mem.sort(u64, flat, {}, std.sort.asc(u64));
    const p50 = percentile(flat, 50);
    const p99 = percentile(flat, 99);
    const seconds: f64 = @floatFromInt(@max(duration_s, 1));
    return .{
        .requests = requests,
        .errors = errors,
        .rps = @as(f64, @floatFromInt(requests)) / seconds,
        .p50_ms = @as(f64, @floatFromInt(p50)) / 1000.0,
        .p99_ms = @as(f64, @floatFromInt(p99)) / 1000.0,
    };
}

const LoadWorker = struct {
    port: u16,
    warmup_ns: i128,
    end_ns: i128,
    samples: []u64,
    n: usize = 0,
    requests: u64 = 0,
    errors: u64 = 0,
};

fn loadWorker(w: *LoadWorker) void {
    var body: [64]u8 = undefined;
    while (monoNs() < w.end_ns) {
        const t0 = monoNs();
        const got = fetchWith("127.0.0.1", w.port, "/plaintext", "localhost", &body, false, null, null, "", patience_ms) catch |err| {
            if (monoNs() >= w.warmup_ns) {
                if (w.errors == 0) std.log.err("h3 fetch: {s}", .{@errorName(err)});
                w.errors += 1;
            }
            continue;
        };
        const t1 = monoNs();
        if (t1 < w.warmup_ns) continue;
        if (got.status != 200 or !std.mem.eql(u8, got.body, conn.plaintext_body)) {
            w.errors += 1;
            continue;
        }
        w.requests += 1;
        if (w.n < w.samples.len) {
            const us: u64 = @intCast(@divTrunc(t1 - t0, 1000));
            w.samples[w.n] = us;
            w.n += 1;
        }
    }
}

fn monoNs() i128 {
    var ts: posix.timespec = undefined;
    switch (posix.errno(posix.system.clock_gettime(.MONOTONIC, &ts))) {
        .SUCCESS => return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec,
        else => return 0,
    }
}

fn percentile(sorted: []const u64, pct: usize) u64 {
    if (sorted.len == 0) return 0;
    const idx = @min(sorted.len - 1, sorted.len * pct / 100);
    return sorted[idx];
}

const Session = struct {
    fd: posix.fd_t,
    port: u16,
    client: quic_tls.Handshake,
    server_cid: [8]u8,
    recv: quic_loss.RecvSpace = .{},
    pn: u64 = 0,
    next_id: u64 = 0,

    /// Seal and send `frames` with an ACK frame for everything received so far.
    fn send(self: *Session, frames: []const u8) !void {
        var app: App = .{
            .fd = self.fd,
            .host = "127.0.0.1",
            .port = self.port,
            .server_cid = &self.server_cid,
            .send_keys = quic_tls.quicKeys(self.client.client_app_secret, self.client.suite),
            .pn = self.pn,
            .recv = self.recv,
        };
        try app.send(frames);
        self.pn = app.pn;
    }
};

/// One handshake, then one stream and eight streams on that connection.
/// Counts a response only when the status is 200 and the body is `Hello, World!`.
pub fn probeReuse(port: u16) !struct { one: usize, eight: usize } {
    var session = try openSession(port);
    defer closeSession(&session);
    var body: [64]u8 = undefined;
    return .{
        .one = try exchange(&session, 1, &body),
        .eight = try exchange(&session, 8, &body),
    };
}

/// Reused-connection HTTP/3 load. Depth 1 is one stream at a time. Depth 8 is eight
/// streams in one datagram. A sample counts only when `:status` is 200 and the body
/// is `Hello, World!`. This is the measurement client, not a public client.
pub fn run(
    allocator: std.mem.Allocator,
    port: u16,
    connections: usize,
    warmup_s: u32,
    duration_s: u32,
    depth: usize,
) !loadgen.RunMetric {
    const nconn = @max(connections, 1);
    const results = try allocator.alloc(H3Result, nconn);
    defer allocator.free(results);
    for (results) |*r| r.* = .{};

    const start = monoNs();
    const warmup_ns = start + @as(i128, warmup_s) * std.time.ns_per_s;
    const end_ns = warmup_ns + @as(i128, duration_s) * std.time.ns_per_s;
    const threads = try allocator.alloc(std.Thread, nconn);
    defer allocator.free(threads);

    var spawned: usize = 0;
    errdefer for (threads[0..spawned]) |th| th.join();
    for (results) |*slot| {
        threads[spawned] = try std.Thread.spawn(.{}, h3Connection, .{
            port, depth, warmup_ns, end_ns, slot,
        });
        spawned += 1;
    }
    for (threads[0..spawned]) |th| th.join();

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

const H3Result = struct {
    completed: u64 = 0,
    failed: u64 = 0,
    hist: loadgen.LatencyHistogram = .{},
};

fn h3Connection(port: u16, depth: usize, warmup_ns: i128, end_ns: i128, result: *H3Result) void {
    var session = openSession(port) catch {
        result.failed += 1;
        return;
    };
    defer closeSession(&session);
    const nstream = @min(@max(depth, 1), 8);
    var body: [64]u8 = undefined;
    while (monoNs() < end_ns) {
        const t0 = monoNs();
        const good = exchange(&session, nstream, &body) catch {
            result.failed += nstream;
            return;
        };
        const t1 = monoNs();
        if (t0 < warmup_ns or t1 > end_ns) continue;
        result.completed += good;
        if (good < nstream) result.failed += nstream - good;
        if (good == nstream) {
            const elapsed: u64 = @intCast(@max(@as(i128, 0), t1 - t0));
            result.hist.recordNs(elapsed);
        }
    }
}

fn openSession(port: u16) !Session {
    const fd = try udpSocket();
    errdefer _ = posix.system.close(fd);

    var seed: [32]u8 = undefined;
    var random_bytes: [32]u8 = undefined;
    var local: [8]u8 = undefined;
    var original: [8]u8 = undefined;
    quic.randomBytes(&seed);
    quic.randomBytes(&random_bytes);
    quic.randomBytes(&local);
    quic.randomBytes(&original);
    var client = try quic_tls.Handshake.initClient(seed, random_bytes, local, original);
    client.verify_cert_signature = false;
    try client.writeClientHello();

    var frame: [1200]u8 = undefined;
    var packet: [1500]u8 = undefined;
    const client_crypto = try quic.writeCrypto(&frame, client.initial_send[0..client.initial_send_len]);
    const initial_keys = quic_tls.initialLevel(&original);
    const initial_n = try quic.writeLongPacket(&packet, .initial, &original, &local, frame[0..client_crypto], initial_keys.client, 0, 1200);
    try sendUdp(fd, "127.0.0.1", port, packet[0..initial_n]);

    var recv_buf: [4096]u8 = undefined;
    var plain: [4096]u8 = undefined;
    var server_cid = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 };
    var have_server = false;
    var initial_re: CryptoReasm = .{};
    var hs_re: CryptoReasm = .{};

    var attempt: usize = 0;
    while (attempt < 16) : (attempt += 1) {
        const got = recvUdp(fd, &recv_buf) catch |err| {
            if (err == error.Timeout) {
                try sendUdp(fd, "127.0.0.1", port, packet[0..initial_n]);
                continue;
            }
            return err;
        };
        if ((got[0] & 0x80) == 0) continue;
        try ingestServer(&client, &server_cid, &have_server, &initial_re, &hs_re, got, &plain);
        if (!(client.done and have_server and client.app_keys_ready)) continue;
        const fin_crypto = try quic.writeCrypto(&frame, client.handshake_send[0..client.handshake_send_len]);
        const hs_keys = quic_tls.quicKeys(client.client_hs_secret, client.suite);
        const fin_n = try quic.writeLongPacket(&packet, .handshake, &server_cid, &local, frame[0..fin_crypto], hs_keys, 0, 0);
        try sendUdp(fd, "127.0.0.1", port, packet[0..fin_n]);
        return .{
            .fd = fd,
            .port = port,
            .client = client,
            .server_cid = server_cid,
        };
    }
    return error.Timeout;
}

fn closeSession(session: *Session) void {
    if (session.fd >= 0) {
        session.send(&close_frame) catch {};
        _ = posix.system.close(session.fd);
    }
    session.fd = -1;
}

fn exchange(session: *Session, depth: usize, body: []u8) !usize {
    const nstream = @min(@max(depth, 1), 8);
    if (session.pn > quic.short_pn_max) return error.Packet;
    var paths: [8][]const u8 = .{
        "/plaintext", "/plaintext", "/plaintext", "/plaintext",
        "/plaintext", "/plaintext", "/plaintext", "/plaintext",
    };
    var req: [2048]u8 = undefined;
    const req_n = try h3.writeGets(req[0..], paths[0..nstream], "localhost", session.next_id, session.next_id == 0);
    try session.send(req[0..req_n]);

    var seen = [_]bool{ false, false, false, false, false, false, false, false };
    var good: usize = 0;
    var spins: usize = 0;
    while (good < nstream and spins < 8) : (spins += 1) {
        var recv_buf: [4096]u8 = undefined;
        var plain: [8192]u8 = undefined;
        const got = recvUdp(session.fd, &recv_buf) catch |err| {
            if (err == error.Timeout) return error.Timeout;
            return err;
        };
        if ((got[0] & 0x80) != 0) continue;
        const app_s = quic_tls.quicKeys(session.client.server_app_secret, session.client.suite);
        const opened = quic_tls.openShortAfter(got, 8, app_s, &plain, session.recv.largest()) catch return error.Packet;
        _ = session.recv.add(opened.packet_number);
        var j: usize = 0;
        while (j < nstream) : (j += 1) {
            if (seen[j]) continue;
            const id = session.next_id + @as(u64, j) * 4;
            const reply = h3.readReplyOn(plain[0..opened.payload_len], id, body) catch continue;
            seen[j] = true;
            if (reply.status == 200 and std.mem.eql(u8, body[0..reply.body_len], conn.plaintext_body)) good += 1;
        }
    }
    session.next_id += @as(u64, nstream) * 4;
    if (good < nstream) return error.Timeout;
    return good;
}

fn ingestServer(
    client: *quic_tls.Handshake,
    server_cid: *[8]u8,
    have_server: *bool,
    initial_re: *CryptoReasm,
    hs_re: *CryptoReasm,
    datagram: []u8,
    plain: []u8,
) !void {
    var offset: usize = 0;
    while (offset < datagram.len and (datagram[offset] & 0x80) != 0) {
        const hdr = try quic.peekLong(datagram[offset..]);
        if (hdr.version != quic.version_1) return error.Packet;
        if (hdr.kind != .initial and hdr.kind != .handshake) return error.Packet;
        const packet_len = hdr.pn_offset + @as(usize, @intCast(hdr.length));
        if (packet_len == 0 or offset + packet_len > datagram.len) return error.Packet;
        if (hdr.scid.len == 8) {
            @memcpy(server_cid, hdr.scid[0..8]);
            client.peer_cid = server_cid.*;
            have_server.* = true;
        }
        const packet = datagram[offset .. offset + packet_len];
        if (hdr.kind == .initial) {
            const keys = quic_tls.initialLevel(&client.original_dcid);
            const opened = try quic.openLongPayload(packet, keys.server, plain);
            const fresh = try feedCrypto(initial_re, plain[0..opened.payload_len]);
            if (fresh.len != 0) try client.acceptInitial(fresh);
        } else {
            if (!client.hs_keys_ready) return error.Crypto;
            const keys = quic_tls.quicKeys(client.server_hs_secret, client.suite);
            const opened = try quic.openLongPayload(packet, keys, plain);
            const fresh = try feedCrypto(hs_re, plain[0..opened.payload_len]);
            if (fresh.len != 0) try client.acceptHandshake(fresh);
        }
        offset += packet_len;
    }
}

fn feedCrypto(re: *CryptoReasm, payload: []const u8) ![]const u8 {
    var pos: usize = 0;
    while (pos < payload.len) {
        if (try quic.skipAuxFrame(payload, &pos)) continue;
        if (pos >= payload.len or payload[pos] != 0x06) return error.Packet;
        pos += 1;
        const off = try quic.readVarint(payload, &pos);
        const len = try quic.readVarint(payload, &pos);
        if (pos + len > payload.len) return error.Packet;
        const start: usize = @intCast(off);
        const n: usize = @intCast(len);
        if (start > re.contig or start + n > re.buf.len) return error.Packet;
        @memcpy(re.buf[start..][0..n], payload[pos..][0..n]);
        if (start + n > re.contig) re.contig = start + n;
        pos += n;
    }
    const out = re.buf[re.fed..re.contig];
    re.fed = re.contig;
    return out;
}

/// True once every byte of stream 0 up to its FIN has arrived.
fn pushStream0(re: *StreamReasm, payload: []const u8) !bool {
    var pos: usize = 0;
    while (pos < payload.len) {
        if (try quic.skipAuxFrame(payload, &pos)) continue;
        if (pos >= payload.len) break;
        const b = payload[pos];
        if (b & 0xf8 != 0x08) return error.Packet;
        const frame_fin = (b & 0x01) != 0;
        pos += 1;
        const sid = try quic.readVarint(payload, &pos);
        const off: u64 = if ((b & 0x04) != 0) try quic.readVarint(payload, &pos) else 0;
        const rest = payload.len - pos;
        const len: u64 = if ((b & 0x02) != 0) try quic.readVarint(payload, &pos) else rest;
        if (pos + len > payload.len) return error.Packet;
        const n: usize = @intCast(len);
        if (sid == 0) {
            const start: usize = @intCast(off);
            if (start + n > re.buf.len) return error.NoSpace;
            @memcpy(re.buf[start..][0..n], payload[pos..][0..n]);
            re.have = @max(re.have, start + n);
            re.got.setRangeValue(.{ .start = start, .end = start + n }, true);
            if (frame_fin) re.end = start + n;
        }
        pos += n;
    }
    const end = re.end orelse return false;
    return re.got.count() == end;
}

fn wrapStream(dst: []u8, data: []const u8) !usize {
    if (dst.len < 4 + data.len) return error.NoSpace;
    dst[0] = 0x0a;
    var n: usize = 1;
    n += try quic.writeVarint(dst[n..], 0);
    n += try quic.writeVarint(dst[n..], data.len);
    @memcpy(dst[n..][0..data.len], data);
    return n + data.len;
}

fn udpSocket() !posix.fd_t {
    const rc = posix.system.socket(posix.AF.INET, posix.SOCK.DGRAM, 0);
    if (posix.errno(rc) != .SUCCESS) return error.Socket;
    const fd: posix.fd_t = @intCast(rc);
    _ = posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
    const fl = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
    if (posix.errno(fl) != .SUCCESS) {
        _ = posix.system.close(fd);
        return error.Socket;
    }
    const nonblock_bit: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");
    const set = posix.system.fcntl(fd, posix.F.SETFL, @as(usize, @intCast(fl)) | nonblock_bit);
    if (posix.errno(set) != .SUCCESS) {
        _ = posix.system.close(fd);
        return error.Socket;
    }
    return fd;
}

fn sendUdp(fd: posix.fd_t, host: []const u8, port: u16, bytes: []const u8) !void {
    const ip4 = std.Io.net.Ip4Address.parse(host, port) catch return error.Socket;
    const addr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = @bitCast(ip4.bytes),
    };
    const rc = posix.system.sendto(fd, bytes.ptr, bytes.len, 0, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
    if (posix.errno(rc) != .SUCCESS) return error.Socket;
}

fn recvUdp(fd: posix.fd_t, buf: []u8) ![]u8 {
    return recvUdpFor(fd, buf, patience_ms);
}

fn recvUdpFor(fd: posix.fd_t, buf: []u8, wait_ms: i32) ![]u8 {
    var pfd = [1]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const ready = posix.poll(&pfd, wait_ms) catch return error.Socket;
    if (ready == 0) return error.Timeout;
    var src: posix.sockaddr.in = undefined;
    var slen: posix.socklen_t = @sizeOf(posix.sockaddr.in);
    const rc = posix.system.recvfrom(fd, buf.ptr, buf.len, 0, @ptrCast(&src), &slen);
    if (posix.errno(rc) != .SUCCESS) return error.Socket;
    const n: usize = @intCast(rc);
    if (n == 0) return error.Socket;
    return buf[0..n];
}

test {
    try std.testing.expectEqual(PipeMode.reliable, .reliable);
}

test "in-process get returns the handler body" {
    var body: [64]u8 = undefined;
    const got = try get(conn.benchmarkHandler, "/plaintext", "localhost", &body);
    try std.testing.expectEqual(@as(u16, 200), got.status);
    try std.testing.expectEqualStrings(conn.plaintext_body, got.body);
}
