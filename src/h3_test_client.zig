//! Test-only HTTP/3 client. Not part of the public export list in `root.zig`.
const std = @import("std");
const posix = std.posix;
const conn = @import("conn.zig");
const h3 = @import("h3.zig");
const h3_fixture = @import("h3_fixture.zig");
const quic = @import("quic.zig");
const quic_tls = @import("quic_tls.zig");

pub const PipeMode = enum {
    reliable,
    lossy,
};

pub const Fetch = struct {
    status: u16,
    body: []const u8,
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

/// One GET against an HTTP/3 server already listening on `127.0.0.1:port`.
pub fn fetch(port: u16, path: []const u8, authority: []const u8, body_buf: []u8) !Fetch {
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
    try client.writeClientHello();

    var frame: [1200]u8 = undefined;
    var packet: [1500]u8 = undefined;
    const client_crypto = try quic.writeCrypto(&frame, client.initial_send[0..client.initial_send_len]);
    const initial_keys = quic_tls.initialLevel(&original);
    const pn = try quic.writeLongPacket(&packet, .initial, &original, &local, frame[0..client_crypto], initial_keys.client, 0, 1200);
    try sendUdp(fd, port, packet[0..pn]);

    var recv_buf: [4096]u8 = undefined;
    var plain: [4096]u8 = undefined;
    var server_cid: [8]u8 = [_]u8{0} ** 8;
    var have_server = false;
    var sent_fin = false;
    var sent_get = false;
    var initial_re: CryptoReasm = .{};
    var hs_re: CryptoReasm = .{};
    var resp_re: StreamReasm = .{};

    var attempt: usize = 0;
    while (attempt < 16) : (attempt += 1) {
        const got = recvUdp(fd, &recv_buf) catch |err| {
            if (err == error.Timeout and !sent_fin) {
                try sendUdp(fd, port, packet[0..pn]);
                continue;
            }
            return err;
        };
        if ((got[0] & 0x80) != 0) {
            try ingestServer(&client, &server_cid, &have_server, &initial_re, &hs_re, got, &plain);
            if (client.done and have_server and !sent_fin) {
                const fin_crypto = try quic.writeCrypto(&frame, client.handshake_send[0..client.handshake_send_len]);
                const hs_keys = quic_tls.quicKeys(client.client_hs_secret, client.suite);
                const fin_n = try quic.writeLongPacket(&packet, .handshake, &server_cid, &local, frame[0..fin_crypto], hs_keys, 0, 0);
                try sendUdp(fd, port, packet[0..fin_n]);
                sent_fin = true;
            }
            if (sent_fin and !sent_get) {
                var req: [512]u8 = undefined;
                const req_n = try h3.writeGet(&req, path, authority);
                const app_c = quic_tls.quicKeys(client.client_app_secret, client.suite);
                const app_n = try quic.writeShortPacket(&packet, &server_cid, req[0..req_n], app_c, 0);
                try sendUdp(fd, port, packet[0..app_n]);
                sent_get = true;
            }
            continue;
        }
        if (!sent_get or !client.app_keys_ready) return error.Packet;
        const app_s = quic_tls.quicKeys(client.server_app_secret, client.suite);
        const opened = try quic.openShortPayload(got, 8, app_s, &plain);
        if (!try pushStream0(&resp_re, plain[0..opened.payload_len])) continue;
        var wrapped: [4096]u8 = undefined;
        const wn = try wrapStream(&wrapped, resp_re.buf[0..resp_re.have]);
        const reply = try h3.readReply(wrapped[0..wn], body_buf);
        return .{ .status = reply.status, .body = body_buf[0..reply.body_len] };
    }
    return error.Timeout;
}

const CryptoReasm = struct {
    buf: [8192]u8 = undefined,
    contig: usize = 0,
    fed: usize = 0,
};

const StreamReasm = struct {
    buf: [4096]u8 = undefined,
    have: usize = 0,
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
        const got = fetch(w.port, "/plaintext", "localhost", &body) catch |err| {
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

fn pushStream0(re: *StreamReasm, payload: []const u8) !bool {
    var pos: usize = 0;
    var fin = false;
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
            if (frame_fin) fin = true;
        }
        pos += n;
    }
    return fin;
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

fn sendUdp(fd: posix.fd_t, port: u16, bytes: []const u8) !void {
    const ip4 = std.Io.net.Ip4Address.parse("127.0.0.1", port) catch return error.Socket;
    const addr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = @bitCast(ip4.bytes),
    };
    const rc = posix.system.sendto(fd, bytes.ptr, bytes.len, 0, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
    if (posix.errno(rc) != .SUCCESS) return error.Socket;
}

fn recvUdp(fd: posix.fd_t, buf: []u8) ![]u8 {
    var pfd = [1]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const ready = posix.poll(&pfd, 500) catch return error.Socket;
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
