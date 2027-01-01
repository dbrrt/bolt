const builtin = @import("builtin");
const std = @import("std");
const posix = std.posix;
const quic_tls = @import("quic_tls.zig");
const quic_link = @import("quic_link.zig");

pub const Error = error{
    Packet,
    Version,
    Closed,
    Amplification,
    FlowControl,
    Protocol,
    NoSpace,
    State,
};

pub const version_1: u32 = 0x00000001;

pub const Cid = struct {
    len: u8 = 0,
    bytes: [20]u8 = [_]u8{0} ** 20,

    pub fn slice(self: *const Cid) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Path = struct {
    addr: u32 = 0,
    port: u16 = 0,
    verified: bool = false,
};

pub const PnSpace = struct {
    next_send: u64 = 0,
    largest_recv: u64 = 0,
    recv_seen: bool = false,
    ack_eliciting_recv: bool = false,
};

pub const Recovery = struct {
    bytes_in_flight: u64 = 0,
    cwnd: u64 = 12000,
    ssthresh: u64 = std.math.maxInt(u64),
    min_rtt_ms: i64 = 0,
    smoothed_rtt_ms: i64 = 333,
    rttvar_ms: i64 = 166,
    /// The round-trip fields hold a measurement and not the starting estimate.
    sampled: bool = false,
    loss_time_ms: i64 = 0,
    pto_count: u8 = 0,
};

pub const StreamSlot = struct {
    id: u64 = 0,
    active: bool = false,
    unidirectional: bool = false,
    recv_off: u64 = 0,
    send_off: u64 = 0,
    recv_max: u64 = 0,
    send_max: u64 = 0,
};

pub const max_streams = 132;
pub const no_slot: u16 = 0xffff;

/// One QUIC connection. Heap-allocated from the worker freelist. Not embedded in `ConnMeta`.
pub const QuicConn = struct {
    used: bool = false,
    role_server: bool = true,
    local_cid: [8]u8 = [_]u8{0} ** 8,
    peer_cids: [4]Cid = [_]Cid{.{}} ** 4,
    peer_cid_count: u8 = 0,
    original_dcid: Cid = .{},
    path: Path = .{},
    spaces: [3]PnSpace = [_]PnSpace{.{}} ** 3,
    levels: [3]quic_tls.LevelKeys = [_]quic_tls.LevelKeys{.{}} ** 3,
    recovery: Recovery = .{},
    amp_recv: u64 = 0,
    amp_sent: u64 = 0,
    handshake_done: bool = false,
    /// When the handshake flight was last sent, in monotonic milliseconds. 0 before that.
    flight_ms: i64 = 0,
    flight_tries: u8 = 0,
    /// The peer is missing the handshake flight, so the next write repeats it.
    flight_due: bool = false,
    streams: [max_streams]StreamSlot = [_]StreamSlot{.{}} ** max_streams,
    stream_count: u16 = 0,
    header_arena: [64 * 1024]u8 = undefined,
    header_arena_used: usize = 0,
    idle_deadline_ms: i64 = 0,
    last_progress_ms: i64 = 0,
    closed: bool = false,
    /// The slot must be freed. A later datagram is not this request.
    discard: bool = false,
    /// A request was answered or refused. Idle no longer treats the slot as unfinished.
    request_done: bool = false,
    /// Index in the owning worker's connection table, or `no_slot`. The worker sets it and `wipe` leaves it alone.
    slot: u16 = no_slot,
    hs: quic_tls.Handshake = .{},
    probe_addr: u32 = 0,
    probe_port: u16 = 0,
    probe_data: [8]u8 = [_]u8{0} ** 8,
    probe_pending: bool = false,
    extra_cid: [8]u8 = [_]u8{0} ** 8,
    extra_cid_set: bool = false,
    cid_announced: bool = false,
    early_packet: [1200]u8 = undefined,
    early_len: u16 = 0,
    early_plain: [1200]u8 = undefined,
    early_plain_len: u16 = 0,
    early_delivered: bool = false,
    early_keys: quic_tls.DirectionalKeys = .{},
    early_keys_ready: bool = false,
    want_retry: bool = false,
    retry_done: bool = false,
    retry_sent: bool = false,
    /// Selected ALPN. Empty means the peer has not finished the handshake; HTTP/3 treats that as `h3`.
    alpn: [quic_tls.max_alpn_len]u8 = [_]u8{0} ** quic_tls.max_alpn_len,
    alpn_len: u8 = 0,
    /// Frames an application queued for the next 1-RTT packet. `queueFrames` sets `want_send`.
    send_buf: [1200]u8 = undefined,
    send_len: u16 = 0,
    want_send: bool = false,
    /// HTTP/3 stream delivery. The server turns it on after the handshake; in-process callers leave it off.
    link: quic_link.Link = .{},

    pub fn wipe(self: *QuicConn) void {
        self.levels = [_]quic_tls.LevelKeys{.{}} ** 3;
        self.spaces = [_]PnSpace{.{}} ** 3;
        self.header_arena_used = 0;
        self.used = false;
        self.handshake_done = false;
        self.flight_ms = 0;
        self.flight_tries = 0;
        self.flight_due = false;
        self.closed = false;
        self.discard = false;
        self.request_done = false;
        self.idle_deadline_ms = 0;
        self.last_progress_ms = 0;
        self.amp_recv = 0;
        self.amp_sent = 0;
        self.peer_cid_count = 0;
        self.peer_cids = [_]Cid{.{}} ** 4;
        self.original_dcid = .{};
        self.local_cid = [_]u8{0} ** 8;
        self.stream_count = 0;
        self.path = .{};
        self.recovery = .{};
        self.hs = .{};
        self.probe_addr = 0;
        self.probe_port = 0;
        self.probe_data = [_]u8{0} ** 8;
        self.probe_pending = false;
        self.extra_cid = [_]u8{0} ** 8;
        self.extra_cid_set = false;
        self.cid_announced = false;
        self.early_len = 0;
        self.early_plain_len = 0;
        self.early_delivered = false;
        self.early_keys = .{};
        self.early_keys_ready = false;
        self.want_retry = false;
        self.retry_done = false;
        self.retry_sent = false;
        self.alpn_len = 0;
        self.send_len = 0;
        self.want_send = false;
        self.link.reset();
    }

    pub fn negotiatedAlpn(self: *const QuicConn) []const u8 {
        return self.alpn[0..self.alpn_len];
    }

    pub fn isHttp3(self: *const QuicConn) bool {
        const name = self.negotiatedAlpn();
        return name.len == 0 or std.mem.eql(u8, name, "h3");
    }
};

pub const Source = struct {
    addr: u32 = 0,
    port: u16 = 0,
    /// Idle timer reset after a packet that belongs to this connection. `0` disables the update.
    idle_timeout_ms: u64 = 60_000,
};

/// Fill `buf` from the platform CSPRNG. A counter is the fallback.
var fallback_nonce: std.atomic.Value(u64) = .init(1);

pub fn randomBytes(buf: []u8) void {
    if (@hasDecl(posix.system, "arc4random_buf") and @TypeOf(posix.system.arc4random_buf) != void) {
        posix.system.arc4random_buf(buf.ptr, buf.len);
        return;
    }
    if (builtin.os.tag == .linux) {
        const rc = std.os.linux.getrandom(buf.ptr, buf.len, 0);
        if (std.os.linux.errno(rc) == .SUCCESS and rc == buf.len) return;
    }
    const n = fallback_nonce.fetchAdd(1, .monotonic);
    var x: u64 = n +% 0x9E3779B97F4A7C15;
    for (buf) |*b| {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        b.* = @truncate(x);
    }
}

pub fn create(gpa: std.mem.Allocator) !*QuicConn {
    const conn = try gpa.create(QuicConn);
    conn.* = .{};
    return conn;
}

pub fn destroy(gpa: std.mem.Allocator, conn: *QuicConn) void {
    conn.wipe();
    gpa.destroy(conn);
}

/// Install 0-RTT packet keys. `installKeys` does not do this.
pub fn installEarlyKeys(conn: *QuicConn, secret: [32]u8, suite: quic_tls.Suite) void {
    conn.early_keys = quic_tls.quicKeys(secret, suite);
    conn.early_keys_ready = true;
}

/// Copy Initial, Handshake, and Application keys onto the slot. 0-RTT keys are not installed.
pub fn installKeys(conn: *QuicConn, hs: *const quic_tls.Handshake) void {
    if (!conn.levels[0].installed) conn.levels[0] = quic_tls.initialLevel(&hs.original_dcid);
    if (hs.hs_keys_ready and !conn.levels[1].installed) {
        conn.levels[1] = .{
            .client = quic_tls.quicKeys(hs.client_hs_secret, hs.suite),
            .server = quic_tls.quicKeys(hs.server_hs_secret, hs.suite),
            .installed = true,
        };
    }
    if (hs.app_keys_ready and !conn.levels[2].installed) {
        conn.levels[2] = .{
            .client = quic_tls.quicKeys(hs.client_app_secret, hs.suite),
            .server = quic_tls.quicKeys(hs.server_app_secret, hs.suite),
            .installed = true,
        };
    }
}

/// Choose the slot's 8-byte connection id and start the server handshake. The id does not change until `wipe`.
pub fn startServer(
    conn: *QuicConn,
    identity: *const quic_tls.Identity,
    local_cid: [8]u8,
    seed: [32]u8,
    random_bytes: [32]u8,
) Error!void {
    conn.wipe();
    conn.used = true;
    conn.role_server = true;
    conn.local_cid = local_cid;
    conn.hs = quic_tls.Handshake.initServer(identity, seed, random_bytes, local_cid) catch |e| return mapTls(e);
    conn.recovery = .{};
}

/// One datagram. 0-RTT is kept and opened after the handshake when early keys were installed.
/// A verified path change after the handshake draws `PATH_CHALLENGE` instead of closing.
/// `want_retry` answers the first empty-token Initial with Retry.
pub fn recvDatagram(conn: *QuicConn, source: Source, datagram: []const u8, out: []u8) Error!usize {
    if (!conn.used or conn.discard or datagram.len == 0) return 0;
    conn.amp_recv +|= datagram.len;
    if (idleExpired(conn)) {
        conn.discard = true;
        conn.closed = true;
        conn.handshake_done = false;
        return 0;
    }
    const moved = conn.path.verified and (source.addr != conn.path.addr or source.port != conn.path.port);
    if (moved and !conn.handshake_done) {
        conn.discard = true;
        conn.closed = true;
        return writeTransportClose(conn, out);
    }
    if (negotiateVersion(datagram, out)) |n| {
        if (n == 0 or !clampSend(conn, n)) return 0;
        return n;
    }
    if (conn.want_retry and !conn.retry_done and !conn.hs.got_ch) {
        switch (try considerRetry(conn, source, datagram, out)) {
            .reply => |n| {
                noteProgress(conn, source);
                return n;
            },
            .drop => return 0,
            .proceed => {},
        }
    }
    var offset: usize = 0;
    while (offset < datagram.len) {
        if (datagram[offset] & 0x80 == 0) break;
        const hdr = peekLong(datagram[offset..]) catch break;
        if (hdr.kind == .version_negotiation or hdr.kind == .retry) break;
        if (hdr.version != version_1) break;
        const packet_len = hdr.pn_offset + @as(usize, @intCast(hdr.length));
        if (packet_len == 0 or offset + packet_len > datagram.len) break;
        if (hdr.kind == .zero_rtt) {
            stashEarly(conn, datagram[offset .. offset + packet_len]);
            offset += packet_len;
            continue;
        }
        if (hdr.kind != .initial and hdr.kind != .handshake) break;
        ingestLong(conn, source, hdr, datagram[offset .. offset + packet_len]) catch |e| switch (e) {
            error.Protocol => {
                conn.hs.abandon();
                conn.discard = true;
                conn.closed = true;
                conn.handshake_done = false;
                return writeTransportClose(conn, out);
            },
            else => return e,
        };
        offset += packet_len;
    }
    if (offset < datagram.len and datagram[offset] & 0x80 == 0 and conn.handshake_done) {
        ingestShort(conn, source, datagram[offset..]);
    }
    if (conn.handshake_done) deliverEarly(conn);
    noteProgress(conn, source);
    var n = try writeFlight(conn, out);
    const still_moved = conn.handshake_done and conn.path.verified and (source.addr != conn.path.addr or source.port != conn.path.port);
    if (still_moved and !conn.discard) n += try writeProbe(conn, source, out[n..]);
    return n;
}

fn monotonicMs() i64 {
    var ts: posix.timespec = undefined;
    switch (posix.errno(posix.system.clock_gettime(.MONOTONIC, &ts))) {
        .SUCCESS => return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000),
        else => return 0,
    }
}

fn idleExpired(conn: *const QuicConn) bool {
    if (conn.idle_deadline_ms == 0) return false;
    if (monotonicMs() < conn.idle_deadline_ms) return false;
    return !conn.handshake_done or !conn.request_done;
}

/// True once the idle timer has run out, whatever state the connection is in. `recvDatagram`
/// spares a connection that answered its request, so a client that simply disappears is only
/// freed by a sweep that asks this.
pub fn idleReapable(conn: *const QuicConn, now_ms: i64) bool {
    return conn.used and conn.idle_deadline_ms != 0 and now_ms >= conn.idle_deadline_ms;
}

fn noteProgress(conn: *QuicConn, source: Source) void {
    if (source.idle_timeout_ms == 0) return;
    const now = monotonicMs();
    conn.last_progress_ms = now;
    const timeout: i64 = @intCast(@min(source.idle_timeout_ms, @as(u64, std.math.maxInt(i64))));
    conn.idle_deadline_ms = now +| timeout;
}

/// Version Negotiation for a long header whose version is neither 0 nor `0x00000001`.
/// `null` means the datagram is not that case. `0` means the 3× cap cannot hold the reply.
pub fn negotiateVersion(datagram: []const u8, out: []u8) ?usize {
    if (datagram.len == 0 or datagram[0] & 0x80 == 0) return null;
    const hdr = peekLong(datagram) catch return null;
    if (hdr.version == 0 or hdr.version == version_1) return null;
    const n = writeVersionNegotiation(out, hdr.scid, hdr.dcid) catch return 0;
    if (n > datagram.len *| 3) return 0;
    return n;
}

fn writeTransportClose(conn: *QuicConn, out: []u8) Error!usize {
    const frame = [_]u8{ 0x1c, 0x0a, 0x00, 0x00 };
    if (conn.peer_cid_count == 0) return 0;
    const peer = conn.peer_cids[0].slice();
    if (conn.levels[2].installed) {
        const pn = conn.spaces[2].next_send;
        const n = try writeShortPacket(out, peer, &frame, conn.levels[2].server, pn);
        if (!clampSend(conn, n)) return 0;
        conn.spaces[2].next_send = pn + 1;
        return n;
    }
    if (conn.levels[1].installed) {
        const pn = conn.spaces[1].next_send;
        const n = try writeLongPacket(out, .handshake, peer, &conn.local_cid, &frame, conn.levels[1].server, pn, 0);
        if (!clampSend(conn, n)) return 0;
        conn.spaces[1].next_send = pn + 1;
        return n;
    }
    if (conn.original_dcid.len != 8) return 0;
    const keys = quic_tls.initialLevel(conn.original_dcid.slice());
    const pn = conn.spaces[0].next_send;
    const n = try writeLongPacket(out, .initial, peer, &conn.local_cid, &frame, keys.server, pn, 0);
    if (!clampSend(conn, n)) return 0;
    conn.spaces[0].next_send = pn + 1;
    return n;
}

fn ingestLong(conn: *QuicConn, source: Source, hdr: Header, packet: []const u8) Error!void {
    var dcid_buf: [20]u8 = undefined;
    var scid_buf: [20]u8 = undefined;
    if (hdr.dcid.len > 20 or hdr.scid.len > 20) return error.Packet;
    @memcpy(dcid_buf[0..hdr.dcid.len], hdr.dcid);
    @memcpy(scid_buf[0..hdr.scid.len], hdr.scid);
    const dcid = dcid_buf[0..hdr.dcid.len];
    const scid = scid_buf[0..hdr.scid.len];

    if (hdr.kind == .initial) {
        if (conn.original_dcid.len == 0) {
            if (dcid.len != 8 or scid.len != 8) return error.Packet;
            conn.original_dcid.len = 8;
            @memcpy(conn.original_dcid.bytes[0..8], dcid);
            conn.hs.original_dcid = dcid_buf[0..8].*;
            conn.hs.peer_cid = scid_buf[0..8].*;
            rememberPeer(conn, scid);
        } else if (!addressedTo(conn, dcid)) {
            return;
        } else rememberPeer(conn, scid);
    } else if (dcid.len != 8 or !std.mem.eql(u8, dcid, &conn.local_cid)) {
        return;
    } else if (scid.len != 0) {
        rememberPeer(conn, scid);
    }

    if (packet.len > 2048) return error.Packet;
    var copy: [2048]u8 = undefined;
    @memcpy(copy[0..packet.len], packet);
    var plain: [2048]u8 = undefined;
    const opened = if (hdr.kind == .initial) blk: {
        if (!conn.levels[0].installed) {
            const cid = if (conn.retry_done) conn.local_cid[0..8] else conn.original_dcid.slice();
            conn.levels[0] = quic_tls.initialLevel(cid);
        }
        break :blk try openLongPayload(copy[0..packet.len], conn.levels[0].client, &plain);
    } else blk: {
        if (!conn.levels[1].installed) return error.State;
        break :blk try openLongPayload(copy[0..packet.len], conn.levels[1].client, &plain);
    };
    var crypto_buf: [2048]u8 = undefined;
    const n = try readCrypto(plain[0..opened.payload_len], &crypto_buf);
    const space = &conn.spaces[if (hdr.kind == .initial) 0 else 1];
    space.largest_recv = @max(space.largest_recv, opened.packet_number);
    space.recv_seen = true;
    // A repeated flight goes back here. It counts against the amplification cap until the path is verified.
    if (!conn.path.verified) conn.path = .{ .addr = source.addr, .port = source.port };
    if (hdr.kind == .initial) {
        if (conn.hs.got_ch) {
            // A client that repeats its ClientHello did not get the answer.
            if (n != 0 and !conn.handshake_done) conn.flight_due = true;
            return;
        }
        conn.hs.acceptInitial(crypto_buf[0..n]) catch return error.Protocol;
    } else {
        // A copy of the client's Finished. HANDSHAKE_DONE is what stops them.
        if (conn.handshake_done) return;
        conn.hs.acceptHandshake(crypto_buf[0..n]) catch return error.Protocol;
        if (conn.hs.done) {
            conn.handshake_done = true;
            // A flight that was sent twice does not say which copy was answered.
            if (conn.spaces[1].next_send == 1) onRtt(&conn.link.rec, monotonicMs() - conn.flight_ms);
            conn.path = .{ .addr = source.addr, .port = source.port, .verified = true };
            conn.alpn_len = conn.hs.chosen_len;
            if (conn.hs.chosen_len != 0) {
                @memcpy(conn.alpn[0..conn.hs.chosen_len], conn.hs.chosen[0..conn.hs.chosen_len]);
            }
            if (!conn.isHttp3()) conn.request_done = true;
        }
    }
    installConnKeys(conn);
}

fn installConnKeys(conn: *QuicConn) void {
    installKeys(conn, &conn.hs);
}

fn addressedTo(conn: *const QuicConn, dcid: []const u8) bool {
    if (dcid.len == 8 and std.mem.eql(u8, dcid, &conn.local_cid)) return true;
    if (conn.extra_cid_set and dcid.len == 8 and std.mem.eql(u8, dcid, &conn.extra_cid)) return true;
    return conn.original_dcid.len == dcid.len and std.mem.eql(u8, conn.original_dcid.slice(), dcid);
}

fn rememberPeer(conn: *QuicConn, cid: []const u8) void {
    if (cid.len == 0 or cid.len > 20) return;
    var i: usize = 0;
    while (i < conn.peer_cid_count) : (i += 1) {
        const have = conn.peer_cids[i];
        if (have.len == cid.len and std.mem.eql(u8, have.slice(), cid)) return;
    }
    if (conn.peer_cid_count >= conn.peer_cids.len) return;
    conn.peer_cids[conn.peer_cid_count] = .{ .len = @intCast(cid.len) };
    @memcpy(conn.peer_cids[conn.peer_cid_count].bytes[0..cid.len], cid);
    conn.peer_cid_count += 1;
}

/// The server's Initial and Handshake packets, once, and again when `flight_due` is set.
fn writeFlight(conn: *QuicConn, out: []u8) Error!usize {
    if (conn.handshake_done) return 0;
    const again = conn.flight_due;
    conn.flight_due = false;
    var n: usize = 0;
    if ((again or conn.spaces[0].next_send == 0) and conn.hs.initial_send_len > 0) {
        n += try sealFlight(conn, 0, .initial, conn.hs.initial_send[0..conn.hs.initial_send_len], out[n..]);
    }
    if ((again or conn.spaces[1].next_send == 0) and conn.hs.handshake_send_len > 0 and conn.levels[1].installed) {
        n += try sealFlight(conn, 1, .handshake, conn.hs.handshake_send[0..conn.hs.handshake_send_len], out[n..]);
    }
    if (n != 0) conn.flight_ms = monotonicMs();
    return n;
}

const max_flight_tries = 6;

/// When `repeatFlight` has work, in monotonic milliseconds. 0 when no flight waits for an answer.
pub fn flightDeadline(conn: *const QuicConn) i64 {
    if (conn.handshake_done or conn.flight_ms == 0 or conn.flight_tries >= max_flight_tries) return 0;
    return conn.flight_ms + (probeTimeout(conn.link.rec) << @intCast(conn.flight_tries));
}

/// The handshake flight again, for `conn.path`, once the client was silent for a probe timeout. RFC 9002 section 6.2.
pub fn repeatFlight(conn: *QuicConn, now_ms: i64, out: []u8) usize {
    const at = flightDeadline(conn);
    if (at == 0 or now_ms < at) return 0;
    conn.flight_tries += 1;
    conn.flight_due = true;
    const n = writeFlight(conn, out) catch 0;
    conn.flight_ms = now_ms;
    return n;
}

fn sealFlight(conn: *QuicConn, space: usize, kind: LongKind, crypto: []const u8, out: []u8) Error!usize {
    if (conn.peer_cid_count == 0) return 0;
    var frame: [3072]u8 = undefined;
    var flen: usize = 0;
    if (conn.spaces[space].recv_seen) {
        // The newest packet is enough: the handshake messages fit in one.
        frame[0] = 0x02;
        flen = 1 + try writeVarint(frame[1..], conn.spaces[space].largest_recv);
        @memset(frame[flen..][0..3], 0);
        flen += 3;
    }
    flen += try writeCrypto(frame[flen..], crypto);
    var sealed: [4096]u8 = undefined;
    const keys = if (space == 0) conn.levels[0].server else conn.levels[1].server;
    const peer = conn.peer_cids[0].slice();
    const pn = conn.spaces[space].next_send;
    const n = try writeLongPacket(&sealed, kind, peer, &conn.local_cid, frame[0..flen], keys, pn, 0);
    if (n > out.len) return error.NoSpace;
    if (!clampSend(conn, n)) return 0;
    @memcpy(out[0..n], sealed[0..n]);
    conn.spaces[space].next_send = pn + 1;
    return n;
}

/// Bytes still allowed before the peer's address is verified. The cap is 3 × bytes received.
fn clampSend(conn: *QuicConn, n: usize) bool {
    if (n == 0) return false;
    if (!conn.path.verified) {
        const cap = std.math.mul(u64, conn.amp_recv, 3) catch return false;
        if (conn.amp_sent + n > cap) return false;
    }
    conn.amp_sent += n;
    return true;
}

/// A 0-RTT datagram is ignored. `conn` is not written, so stream offsets stay put.
pub fn discardZeroRtt(conn: *const QuicConn, datagram: []const u8) Error!bool {
    _ = conn;
    if (datagram.len == 0 or datagram[0] & 0x80 == 0) return false;
    const hdr = try peekLong(datagram);
    return hdr.kind == .zero_rtt;
}

const RetryStep = union(enum) { reply: usize, drop, proceed };

fn considerRetry(conn: *QuicConn, source: Source, datagram: []const u8, out: []u8) Error!RetryStep {
    if (datagram.len == 0 or datagram[0] & 0x80 == 0) return .proceed;
    const hdr = peekLong(datagram) catch return .proceed;
    if (hdr.kind != .initial or hdr.version != version_1) return .proceed;
    if (hdr.dcid.len != 8 or hdr.scid.len != 8) return .drop;
    if (hdr.token.len == 0) {
        conn.original_dcid.len = 8;
        @memcpy(conn.original_dcid.bytes[0..8], hdr.dcid);
        conn.hs.original_dcid = conn.original_dcid.bytes[0..8].*;
        @memcpy(&conn.hs.peer_cid, hdr.scid);
        rememberPeer(conn, hdr.scid);
        const token = retryToken(conn.original_dcid.bytes[0..8].*, source.addr, source.port);
        const n = writeRetry(out, hdr.scid, &conn.local_cid, &token, hdr.dcid) catch return .drop;
        if (n == 0 or !clampSend(conn, n)) return .drop;
        conn.retry_sent = true;
        return .{ .reply = n };
    }
    if (!retryTokenOk(hdr.token, source, conn)) return .drop;
    conn.retry_done = true;
    @memcpy(&conn.hs.peer_cid, hdr.scid);
    return .proceed;
}

fn retryToken(odcid: [8]u8, addr: u32, port: u16) [16]u8 {
    var token: [16]u8 = undefined;
    @memcpy(token[0..8], &odcid);
    std.mem.writeInt(u32, token[8..12], addr, .big);
    std.mem.writeInt(u16, token[12..14], port, .big);
    var sum: u16 = 0;
    for (token[0..14]) |b| sum +%= b;
    sum ^= 0xB017;
    std.mem.writeInt(u16, token[14..16], sum, .big);
    return token;
}

fn retryTokenOk(token: []const u8, source: Source, conn: *const QuicConn) bool {
    if (token.len != 16 or conn.original_dcid.len != 8) return false;
    if (!std.mem.eql(u8, token[0..8], conn.original_dcid.bytes[0..8])) return false;
    const addr = std.mem.readInt(u32, token[8..12], .big);
    const port = std.mem.readInt(u16, token[12..14], .big);
    if (addr != source.addr or port != source.port) return false;
    const expect = retryToken(conn.original_dcid.bytes[0..8].*, source.addr, source.port);
    return std.mem.eql(u8, token, &expect);
}

fn writeRetry(out: []u8, dcid: []const u8, scid: []const u8, token: []const u8, odcid: []const u8) Error!usize {
    if (dcid.len > 20 or scid.len > 20 or token.len > 64 or odcid.len > 20) return error.Packet;
    const bare = 7 + dcid.len + scid.len + token.len;
    if (out.len < bare + 16) return error.NoSpace;
    out[0] = 0xff;
    std.mem.writeInt(u32, out[1..5], version_1, .big);
    var p: usize = 5;
    out[p] = @intCast(dcid.len);
    p += 1;
    @memcpy(out[p..][0..dcid.len], dcid);
    p += dcid.len;
    out[p] = @intCast(scid.len);
    p += 1;
    @memcpy(out[p..][0..scid.len], scid);
    p += scid.len;
    @memcpy(out[p..][0..token.len], token);
    p += token.len;
    const tag = retryIntegrityTag(odcid, out[0..p]);
    @memcpy(out[p..][0..16], &tag);
    return p + 16;
}

/// RFC 9001 Retry Integrity Tag. `packet` is the Retry packet without the 16-byte tag.
pub fn retryIntegrityTag(odcid: []const u8, packet: []const u8) [16]u8 {
    const key = [_]u8{
        0xbe, 0x0c, 0x69, 0x0b, 0x9f, 0x66, 0x57, 0x5a,
        0x1d, 0x76, 0x6b, 0x54, 0xe3, 0x68, 0xc8, 0x4e,
    };
    const nonce = [_]u8{ 0x46, 0x15, 0x99, 0xd3, 0x5d, 0x63, 0x2b, 0xf2, 0x23, 0x98, 0x25, 0xbb };
    var aad_buf: [320]u8 = undefined;
    aad_buf[0] = @intCast(odcid.len);
    @memcpy(aad_buf[1..][0..odcid.len], odcid);
    @memcpy(aad_buf[1 + odcid.len ..][0..packet.len], packet);
    var tag: [16]u8 = undefined;
    var cipher: [0]u8 = .{};
    std.crypto.aead.aes_gcm.Aes128Gcm.encrypt(&cipher, &tag, &.{}, aad_buf[0 .. 1 + odcid.len + packet.len], nonce, key);
    return tag;
}

var early_mu: std.atomic.Mutex = .unlocked;
var early_tags: [32][16]u8 = undefined;
var early_tag_n: usize = 0;

fn packetTag(packet: []const u8) [16]u8 {
    var tag = [_]u8{0} ** 16;
    for (packet, 0..) |b, i| tag[i % 16] +%= b +% @as(u8, @truncate(i));
    tag[0] ^= @truncate(packet.len);
    return tag;
}

fn earlySeen(packet: []const u8) bool {
    if (packet.len == 0) return true;
    const tag = packetTag(packet);
    while (!early_mu.tryLock()) std.atomic.spinLoopHint();
    defer early_mu.unlock();
    var i: usize = 0;
    while (i < early_tag_n) : (i += 1) {
        if (std.mem.eql(u8, &early_tags[i], &tag)) return true;
    }
    if (early_tag_n < early_tags.len) {
        early_tags[early_tag_n] = tag;
        early_tag_n += 1;
    } else early_tags[packet[0] % early_tags.len] = tag;
    return false;
}

fn stashEarly(conn: *QuicConn, packet: []const u8) void {
    if (conn.early_delivered or conn.early_len != 0) return;
    if (packet.len == 0 or packet.len > conn.early_packet.len) return;
    if (earlySeen(packet)) return;
    @memcpy(conn.early_packet[0..packet.len], packet);
    conn.early_len = @intCast(packet.len);
}

fn deliverEarly(conn: *QuicConn) void {
    if (conn.early_delivered or conn.early_len == 0) return;
    conn.early_delivered = true;
    const n: usize = conn.early_len;
    conn.early_len = 0;
    if (!conn.early_keys_ready) return;
    var copy: [1200]u8 = undefined;
    @memcpy(copy[0..n], conn.early_packet[0..n]);
    var plain: [1200]u8 = undefined;
    const opened = openLongPayload(copy[0..n], conn.early_keys, &plain) catch return;
    applyStreamOffsets(conn, plain[0..opened.payload_len]);
    const keep = @min(opened.payload_len, conn.early_plain.len);
    @memcpy(conn.early_plain[0..keep], plain[0..keep]);
    conn.early_plain_len = @intCast(keep);
}

fn applyStreamOffsets(conn: *QuicConn, payload: []const u8) void {
    var pos: usize = 0;
    while (pos < payload.len) {
        const b = payload[pos];
        if (b & 0xf8 == 0x08) {
            pos += 1;
            const id = readVarint(payload, &pos) catch return;
            var off: u64 = 0;
            if (b & 0x04 != 0) off = readVarint(payload, &pos) catch return;
            const len: u64 = if (b & 0x02 != 0)
                readVarint(payload, &pos) catch return
            else
                payload.len - pos;
            if (pos + len > payload.len) return;
            pos += @intCast(len);
            const end = off + len;
            for (conn.streams[0..conn.stream_count]) |*slot| {
                if (slot.id == id and end > slot.recv_off) slot.recv_off = end;
            }
            continue;
        }
        const skipped = skipAuxFrame(payload, &pos) catch return;
        if (!skipped) return;
    }
}

fn ingestShort(conn: *QuicConn, source: Source, packet: []const u8) void {
    if (!conn.levels[2].installed or packet.len == 0 or packet.len > 2048) return;
    const hdr = peekShort(packet, 8) catch return;
    if (!addressedTo(conn, hdr.dcid)) return;
    var copy: [2048]u8 = undefined;
    @memcpy(copy[0..packet.len], packet);
    var plain: [2048]u8 = undefined;
    const opened = openShortNext(copy[0..packet.len], 8, conn.levels[2].client, conn.link.recv.next(), &plain) catch return;
    const payload = plain[0..opened.payload_len];
    var pos: usize = 0;
    while (pos < payload.len) {
        if (payload[pos] == 0x1b and pos + 9 <= payload.len) {
            const data = payload[pos + 1 ..][0..8];
            if (conn.probe_pending and source.addr == conn.probe_addr and source.port == conn.probe_port and std.mem.eql(u8, data, &conn.probe_data)) {
                conn.path.addr = source.addr;
                conn.path.port = source.port;
                conn.path.verified = true;
                conn.probe_pending = false;
            }
            pos += 9;
            continue;
        }
        const skipped = skipAuxFrame(payload, &pos) catch return;
        if (!skipped) return;
    }
}

fn writeProbe(conn: *QuicConn, source: Source, out: []u8) Error!usize {
    if (!conn.levels[2].installed or conn.peer_cid_count == 0 or out.len == 0) return 0;
    if (!(conn.probe_pending and conn.probe_addr == source.addr and conn.probe_port == source.port)) {
        randomBytes(&conn.probe_data);
        conn.probe_addr = source.addr;
        conn.probe_port = source.port;
        conn.probe_pending = true;
    }
    var frame: [80]u8 = undefined;
    var n: usize = 0;
    frame[n] = 0x1a;
    n += 1;
    @memcpy(frame[n..][0..8], &conn.probe_data);
    n += 8;
    if (!conn.cid_announced) {
        if (!conn.extra_cid_set) {
            randomBytes(&conn.extra_cid);
            conn.extra_cid_set = true;
        }
        frame[n] = 0x18;
        n += 1;
        frame[n] = 1;
        n += 1;
        frame[n] = 0;
        n += 1;
        frame[n] = 8;
        n += 1;
        @memcpy(frame[n..][0..8], &conn.extra_cid);
        n += 8;
        var reset_token: [16]u8 = undefined;
        randomBytes(&reset_token);
        @memcpy(frame[n..][0..16], &reset_token);
        n += 16;
        conn.cid_announced = true;
    }
    const pn = conn.spaces[2].next_send;
    const written = writeShortPacket(out, conn.peer_cids[0].slice(), frame[0..n], conn.levels[2].server, pn) catch return 0;
    if (!clampSend(conn, written)) return 0;
    conn.spaces[2].next_send = pn + 1;
    return written;
}

pub fn readVarint(buf: []const u8, pos: *usize) Error!u64 {
    if (pos.* >= buf.len) return error.Packet;
    const first = buf[pos.*];
    const len: usize = @as(usize, 1) << @intCast(first >> 6);
    if (pos.* + len > buf.len) return error.Packet;
    var value: u64 = first & 0x3f;
    var i: usize = 1;
    while (i < len) : (i += 1) {
        value = (value << 8) | buf[pos.* + i];
    }
    pos.* += len;
    return value;
}

pub const Header = struct {
    kind: Kind,
    version: u32 = 0,
    dcid: []const u8 = &.{},
    scid: []const u8 = &.{},
    token: []const u8 = &.{},
    length: u64 = 0,
    pn_offset: usize = 0,

    pub const Kind = enum { initial, zero_rtt, handshake, retry, version_negotiation, one_rtt };
};

/// Long-header fields up to the packet number. Version 0 is a Version Negotiation packet.
pub fn peekLong(buf: []const u8) Error!Header {
    if (buf.len < 7 or buf[0] & 0x80 == 0) return error.Packet;
    const version = std.mem.readInt(u32, buf[1..5], .big);
    var pos: usize = 5;
    const dcil: usize = buf[pos];
    pos += 1;
    if (dcil > 20 or pos + dcil > buf.len) return error.Packet;
    const dcid = buf[pos .. pos + dcil];
    pos += dcil;
    if (pos >= buf.len) return error.Packet;
    const scil: usize = buf[pos];
    pos += 1;
    if (scil > 20 or pos + scil > buf.len) return error.Packet;
    const scid = buf[pos .. pos + scil];
    pos += scil;
    if (version == 0) {
        return .{
            .kind = .version_negotiation,
            .version = 0,
            .dcid = dcid,
            .scid = scid,
            .pn_offset = pos,
        };
    }
    const type_bits: u8 = (buf[0] & 0x30) >> 4;
    const kind: Header.Kind = switch (type_bits) {
        0 => .initial,
        1 => .zero_rtt,
        2 => .handshake,
        3 => .retry,
        else => unreachable,
    };
    var token: []const u8 = &.{};
    if (kind == .initial) {
        const token_len = try readVarint(buf, &pos);
        if (pos + token_len > buf.len) return error.Packet;
        token = buf[pos .. pos + @as(usize, @intCast(token_len))];
        pos += @intCast(token_len);
    }
    if (kind == .retry) {
        if (pos + 16 > buf.len) return error.Packet;
        return .{
            .kind = kind,
            .version = version,
            .dcid = dcid,
            .scid = scid,
            .token = buf[pos .. buf.len - 16],
            .pn_offset = pos,
        };
    }
    const length = try readVarint(buf, &pos);
    return .{
        .kind = kind,
        .version = version,
        .dcid = dcid,
        .scid = scid,
        .token = token,
        .length = length,
        .pn_offset = pos,
    };
}

pub fn peekShort(buf: []const u8, dcid_len: usize) Error!Header {
    if (buf.len < 1 + dcid_len or buf[0] & 0xc0 != 0x40) return error.Packet;
    return .{
        .kind = .one_rtt,
        .dcid = buf[1 .. 1 + dcid_len],
        .pn_offset = 1 + dcid_len,
    };
}

/// Version Negotiation. `dcid` is the source id of the packet that triggered it.
pub fn writeVersionNegotiation(dst: []u8, dcid: []const u8, scid: []const u8) Error!usize {
    if (dcid.len > 20 or scid.len > 20) return error.Packet;
    const total = 7 + dcid.len + scid.len + 4;
    if (dst.len < total) return error.NoSpace;
    dst[0] = 0x80;
    std.mem.writeInt(u32, dst[1..5], 0, .big);
    dst[5] = @intCast(dcid.len);
    @memcpy(dst[6 .. 6 + dcid.len], dcid);
    var pos = 6 + dcid.len;
    dst[pos] = @intCast(scid.len);
    pos += 1;
    @memcpy(dst[pos .. pos + scid.len], scid);
    pos += scid.len;
    std.mem.writeInt(u32, dst[pos..][0..4], version_1, .big);
    return total;
}

pub const LongKind = enum { initial, handshake, zero_rtt };

fn mapTls(err: quic_tls.Error) Error {
    return switch (err) {
        error.Packet => error.Packet,
        error.Crypto, error.AuthenticationFailed => error.Protocol,
    };
}

/// Seal one Initial or Handshake packet. `plain` is the frame payload. `min_datagram` pads with zeros.
pub fn writeLongPacket(
    out: []u8,
    kind: LongKind,
    dcid: []const u8,
    scid: []const u8,
    plain: []const u8,
    keys: quic_tls.DirectionalKeys,
    pn: u64,
    min_datagram: usize,
) Error!usize {
    return writeLongPacketToken(out, kind, dcid, scid, &.{}, plain, keys, pn, min_datagram);
}

/// Initial packet with a Retry token. Other kinds ignore `token`.
pub fn writeLongPacketToken(
    out: []u8,
    kind: LongKind,
    dcid: []const u8,
    scid: []const u8,
    token: []const u8,
    plain: []const u8,
    keys: quic_tls.DirectionalKeys,
    pn: u64,
    min_datagram: usize,
) Error!usize {
    if (dcid.len > 20 or scid.len > 20 or pn > 65535) return error.Packet;
    const pn_len: usize = 2;
    const type_byte: u8 = switch (kind) {
        .initial => @as(u8, 0xc0),
        .zero_rtt => @as(u8, 0xd0),
        .handshake => @as(u8, 0xe0),
    } | 0x01;
    const token_body: usize = if (kind == .initial) varintSize(token.len) + token.len else 0;
    var len_size: usize = 1;
    var payload_len: usize = plain.len;
    var header_len: usize = 0;
    var spins: u8 = 0;
    while (spins < 4) : (spins += 1) {
        header_len = 1 + 4 + 1 + dcid.len + 1 + scid.len + token_body + len_size + pn_len;
        if (header_len + 16 > out.len) return error.NoSpace;
        payload_len = plain.len;
        const overhead = header_len + 16;
        if (min_datagram > overhead + payload_len) payload_len = min_datagram - overhead;
        if (payload_len > out.len - overhead) return error.NoSpace;
        const length_val: u64 = @intCast(pn_len + payload_len + 16);
        const need = varintSize(length_val);
        if (need == len_size) break;
        len_size = need;
    } else return error.Packet;

    var hdr: [80]u8 = undefined;
    if (header_len > hdr.len) return error.Packet;
    hdr[0] = type_byte;
    std.mem.writeInt(u32, hdr[1..5], version_1, .big);
    var p: usize = 5;
    hdr[p] = @intCast(dcid.len);
    p += 1;
    @memcpy(hdr[p..][0..dcid.len], dcid);
    p += dcid.len;
    hdr[p] = @intCast(scid.len);
    p += 1;
    @memcpy(hdr[p..][0..scid.len], scid);
    p += scid.len;
    if (kind == .initial) {
        p += try writeVarint(hdr[p..], token.len);
        if (token.len > 0) {
            @memcpy(hdr[p..][0..token.len], token);
            p += token.len;
        }
    }
    const length_val: u64 = @intCast(pn_len + payload_len + 16);
    p += try writeVarint(hdr[p..], length_val);
    const pn_off = p;
    hdr[p] = @intCast((pn >> 8) & 0xff);
    hdr[p + 1] = @intCast(pn & 0xff);
    p += 2;
    if (p != header_len) return error.Packet;

    var plain_buf: [4096]u8 = undefined;
    if (payload_len > plain_buf.len) return error.NoSpace;
    @memcpy(plain_buf[0..plain.len], plain);
    if (payload_len > plain.len) @memset(plain_buf[plain.len..payload_len], 0);
    return writeLongPacketSeal(hdr[0..header_len], pn_off, plain_buf[0..payload_len], out, keys, pn);
}

fn writeLongPacketSeal(hdr: []const u8, pn_off: usize, plain: []const u8, out: []u8, keys: quic_tls.DirectionalKeys, pn: u64) Error!usize {
    return quic_tls.sealLong(hdr, pn_off, plain, out, keys, pn) catch |e| return mapTls(e);
}

/// Largest packet number that still goes out in two bytes. A peer decodes a truncated number
/// against the largest one it has received, so two bytes stay unambiguous while fewer than
/// 2^15 packets are in flight. Past this the number is sent in four bytes, which lifts the
/// per-connection limit from 65,536 packets to 2^31.
const short_pn_two_byte_max: u64 = 0x7fff;
pub const short_pn_max: u64 = 0x7fff_ffff;

pub fn writeShortPacket(out: []u8, dcid: []const u8, plain: []const u8, keys: quic_tls.DirectionalKeys, pn: u64) Error!usize {
    if (dcid.len > 20 or pn > short_pn_max) return error.Packet;
    var hdr: [32]u8 = undefined;
    const pn_len: usize = if (pn <= short_pn_two_byte_max) 2 else 4;
    hdr[0] = 0x40 | @as(u8, @intCast(pn_len - 1));
    @memcpy(hdr[1..][0..dcid.len], dcid);
    const pn_off = 1 + dcid.len;
    var i: usize = 0;
    while (i < pn_len) : (i += 1) {
        hdr[pn_off + i] = @intCast((pn >> @intCast(8 * (pn_len - 1 - i))) & 0xff);
    }
    const header_len = pn_off + pn_len;
    return quic_tls.sealShort(hdr[0..header_len], pn_off, plain, out, keys, pn) catch |e| return mapTls(e);
}

pub fn openLongPayload(packet: []u8, keys: quic_tls.DirectionalKeys, out: []u8) Error!quic_tls.Opened {
    return quic_tls.openLong(packet, keys, out) catch |e| return mapTls(e);
}

pub fn openShortPayload(packet: []u8, dcid_len: usize, keys: quic_tls.DirectionalKeys, out: []u8) Error!quic_tls.Opened {
    return quic_tls.openShort(packet, dcid_len, keys, out) catch |e| return mapTls(e);
}

/// `next_pn` is one past the highest packet number received.
pub fn openShortNext(packet: []u8, dcid_len: usize, keys: quic_tls.DirectionalKeys, next_pn: u64, out: []u8) Error!quic_tls.Opened {
    return quic_tls.openShortNext(packet, dcid_len, keys, next_pn, out) catch |e| return mapTls(e);
}

pub fn writeCrypto(dst: []u8, data: []const u8) Error!usize {
    if (dst.len < 1 + 1 + 2) return error.NoSpace;
    dst[0] = 0x06;
    var n: usize = 1;
    n += try writeVarint(dst[n..], 0);
    n += try writeVarint(dst[n..], data.len);
    if (n + data.len > dst.len) return error.NoSpace;
    @memcpy(dst[n..][0..data.len], data);
    return n + data.len;
}

pub fn readCrypto(payload: []const u8, dst: []u8) Error!usize {
    var pos: usize = 0;
    var used: usize = 0;
    while (pos < payload.len) {
        if (try skipAuxFrame(payload, &pos)) continue;
        if (payload[pos] != 0x06) return error.Packet;
        pos += 1;
        const off = try readVarint(payload, &pos);
        const len = try readVarint(payload, &pos);
        if (pos + len > payload.len) return error.Packet;
        const start: usize = @intCast(off);
        const n: usize = @intCast(len);
        if (start + n > dst.len) return error.NoSpace;
        @memcpy(dst[start..][0..n], payload[pos..][0..n]);
        used = @max(used, start + n);
        pos += n;
    }
    return used;
}

/// True when `payload` contains a CONNECTION_CLOSE frame.
pub fn closesConnection(payload: []const u8) bool {
    var pos: usize = 0;
    while (pos < payload.len) {
        const b = payload[pos];
        if (b == 0x1c or b == 0x1d) return true;
        if (b == 0x06 or b & 0xf8 == 0x08) {
            pos += 1;
            _ = readVarint(payload, &pos) catch return false;
            if (b != 0x06 and b & 0x04 != 0) {
                _ = readVarint(payload, &pos) catch return false;
            }
            const rest = payload.len - pos;
            const len = if (b == 0x06 or b & 0x02 != 0)
                readVarint(payload, &pos) catch return false
            else
                rest;
            if (pos + len > payload.len) return false;
            pos += @intCast(len);
            continue;
        }
        const before = pos;
        if (!(skipAuxFrame(payload, &pos) catch return false)) return false;
        if (pos == before) return false;
    }
    return false;
}

/// PADDING, PING, ACK, HANDSHAKE_DONE, and flow-control frames. CRYPTO and STREAM stay put.
pub fn skipAuxFrame(buf: []const u8, pos: *usize) Error!bool {
    if (pos.* >= buf.len) return error.Packet;
    const b = buf[pos.*];
    if (b == 0x06 or b & 0xf8 == 0x08) return false;
    if (b == 0x00 or b == 0x01 or b == 0x1e) {
        pos.* += 1;
        return true;
    }
    pos.* += 1;
    switch (b) {
        0x02, 0x03 => {
            _ = try readVarint(buf, pos);
            _ = try readVarint(buf, pos);
            const ranges = try readVarint(buf, pos);
            _ = try readVarint(buf, pos);
            var i: u64 = 0;
            while (i < ranges) : (i += 1) {
                _ = try readVarint(buf, pos);
                _ = try readVarint(buf, pos);
            }
            if (b == 0x03) {
                _ = try readVarint(buf, pos);
                _ = try readVarint(buf, pos);
                _ = try readVarint(buf, pos);
            }
        },
        0x04 => {
            _ = try readVarint(buf, pos);
            _ = try readVarint(buf, pos);
            _ = try readVarint(buf, pos);
        },
        0x05, 0x11, 0x15 => {
            _ = try readVarint(buf, pos);
            _ = try readVarint(buf, pos);
        },
        0x07 => {
            const n = try readVarint(buf, pos);
            if (pos.* + n > buf.len) return error.Packet;
            pos.* += @intCast(n);
        },
        0x10, 0x12, 0x13, 0x14, 0x16, 0x17, 0x19 => {
            _ = try readVarint(buf, pos);
        },
        0x18 => {
            _ = try readVarint(buf, pos);
            _ = try readVarint(buf, pos);
            if (pos.* >= buf.len) return error.Packet;
            const n: usize = buf[pos.*];
            pos.* += 1;
            if (n > 20 or pos.* + n + 16 > buf.len) return error.Packet;
            pos.* += n + 16;
        },
        0x1a, 0x1b => {
            if (pos.* + 8 > buf.len) return error.Packet;
            pos.* += 8;
        },
        0x1c, 0x1d => pos.* = buf.len,
        else => return error.Packet,
    }
    return true;
}

pub const StreamSlice = struct {
    id: u64,
    offset: u64,
    data: []const u8,
    fin: bool,
};

/// The STREAM frame at `pos`. RFC 9000 section 19.8.
pub fn readStream(buf: []const u8, pos: *usize) Error!StreamSlice {
    if (pos.* >= buf.len or buf[pos.*] & 0xf8 != 0x08) return error.Packet;
    const b = buf[pos.*];
    pos.* += 1;
    const id = try readVarint(buf, pos);
    const off: u64 = if (b & 0x04 != 0) try readVarint(buf, pos) else 0;
    const len: u64 = if (b & 0x02 != 0) try readVarint(buf, pos) else buf.len - pos.*;
    if (len > buf.len - pos.*) return error.Packet;
    const n: usize = @intCast(len);
    const data = buf[pos.*..][0..n];
    pos.* += n;
    return .{ .id = id, .offset = off, .data = data, .fin = b & 0x01 != 0 };
}

/// Visit each STREAM frame. Other frames are skipped. A malformed frame stops the walk.
pub fn readStreams(payload: []const u8, ctx: *anyopaque, visit: *const fn (*anyopaque, StreamSlice) void) void {
    var pos: usize = 0;
    while (pos < payload.len) {
        if (payload[pos] & 0xf8 == 0x08) {
            visit(ctx, readStream(payload, &pos) catch return);
        } else if (!(skipAuxFrame(payload, &pos) catch return)) return;
    }
}

/// One STREAM frame with an explicit length, so several fit in one packet.
pub fn writeStream(dst: []u8, id: u64, offset: u64, data: []const u8, fin: bool) Error!usize {
    var ty: u8 = 0x0a;
    if (fin) ty |= 0x01;
    if (offset != 0) ty |= 0x04;
    if (dst.len < 1) return error.NoSpace;
    dst[0] = ty;
    var n: usize = 1;
    n += try writeVarint(dst[n..], id);
    if (offset != 0) n += try writeVarint(dst[n..], offset);
    n += try writeVarint(dst[n..], data.len);
    if (dst.len - n < data.len) return error.NoSpace;
    @memcpy(dst[n..][0..data.len], data);
    return n + data.len;
}

/// Bumped when `queueFrames` stores bytes. The UDP worker flushes connections whose `want_send` is set.
pub var send_epoch: std.atomic.Value(u32) = .init(0);

pub fn queueFrames(conn: *QuicConn, frames: []const u8) bool {
    if (conn.send_len + frames.len > conn.send_buf.len) return false;
    @memcpy(conn.send_buf[conn.send_len..][0..frames.len], frames);
    conn.send_len += @intCast(frames.len);
    conn.want_send = true;
    _ = send_epoch.fetchAdd(1, .release);
    return true;
}

pub fn varintSize(value: u64) usize {
    if (value <= 63) return 1;
    if (value <= 16383) return 2;
    return if (value <= 1_073_741_823) 4 else 8;
}

pub fn writeVarint(dst: []u8, value: u64) Error!usize {
    if (value <= 63) {
        if (dst.len < 1) return error.NoSpace;
        dst[0] = @intCast(value);
        return 1;
    }
    if (value <= 16383) {
        if (dst.len < 2) return error.NoSpace;
        dst[0] = @intCast(0x40 | (value >> 8));
        dst[1] = @intCast(value & 0xff);
        return 2;
    }
    if (value <= 1_073_741_823) {
        if (dst.len < 4) return error.NoSpace;
        std.mem.writeInt(u32, dst[0..4], @intCast(value), .big);
        dst[0] |= 0x80;
        return 4;
    }
    if (dst.len < 8) return error.NoSpace;
    std.mem.writeInt(u64, dst[0..8], value, .big);
    dst[0] |= 0xc0;
    return 8;
}

pub const max_datagram: u64 = 1200;
pub const min_window: u64 = 2 * max_datagram;

/// RFC 9002 probe timeout in milliseconds. `max_ack_delay` is 25.
pub fn probeTimeout(r: Recovery) i64 {
    const gran: i64 = @max(4 * r.rttvar_ms, 1);
    return r.smoothed_rtt_ms + gran + 25;
}

pub fn onPacketSent(r: *Recovery, bytes: u64, now_ms: i64) void {
    r.bytes_in_flight +|= bytes;
    if (r.loss_time_ms == 0) r.loss_time_ms = now_ms + @divTrunc(r.smoothed_rtt_ms * 9, 8);
}

/// One round-trip measurement. The first one replaces the starting estimate. RFC 9002 section 5.3.
pub fn onRtt(r: *Recovery, latest: i64) void {
    if (latest < 0) return;
    if (!r.sampled) {
        r.sampled = true;
        r.min_rtt_ms = latest;
        r.smoothed_rtt_ms = latest;
        r.rttvar_ms = @divTrunc(latest, 2);
        return;
    }
    r.min_rtt_ms = @min(r.min_rtt_ms, latest);
    const delta: i64 = if (r.smoothed_rtt_ms > latest) r.smoothed_rtt_ms - latest else latest - r.smoothed_rtt_ms;
    r.rttvar_ms = @divTrunc(3 * r.rttvar_ms + delta, 4);
    r.smoothed_rtt_ms = @divTrunc(7 * r.smoothed_rtt_ms + latest, 8);
}

pub fn onAck(r: *Recovery, bytes: u64, sent_ms: i64, now_ms: i64) void {
    r.bytes_in_flight -|= bytes;
    if (r.bytes_in_flight == 0) r.loss_time_ms = 0;
    onRtt(r, now_ms - sent_ms);
    r.pto_count = 0;
    if (r.cwnd < r.ssthresh) {
        r.cwnd +|= bytes;
    } else if (r.cwnd != 0) {
        r.cwnd += @max(1, max_datagram * max_datagram / r.cwnd);
    }
}

pub fn onLoss(r: *Recovery, bytes: u64) void {
    r.bytes_in_flight -|= bytes;
    r.ssthresh = @max(min_window, r.cwnd / 2);
    r.cwnd = r.ssthresh;
    r.pto_count +|= 1;
    r.loss_time_ms = 0;
}

pub const PipeOp = enum { deliver, drop, duplicate, hold };

/// In-process datagram pipe. It can drop, hold for later (reorder), and deliver a second copy.
pub const LossyPipe = struct {
    dropped: u64 = 0,
    duplicated: u64 = 0,
    reordered: u64 = 0,
    held: [2048]u8 = undefined,
    held_len: usize = 0,

    pub const Delivery = struct { first: usize = 0, second: usize = 0 };

    pub fn push(self: *LossyPipe, op: PipeOp, input: []const u8, primary: []u8, secondary: []u8) Delivery {
        switch (op) {
            .drop => {
                self.dropped += 1;
                return .{};
            },
            .hold => {
                if (input.len > self.held.len) return .{};
                @memcpy(self.held[0..input.len], input);
                self.held_len = input.len;
                self.reordered += 1;
                return .{};
            },
            .deliver, .duplicate => {
                var out = Delivery{};
                if (self.held_len != 0 and self.held_len <= primary.len) {
                    @memcpy(primary[0..self.held_len], self.held[0..self.held_len]);
                    out.first = self.held_len;
                    self.held_len = 0;
                    if (input.len <= secondary.len) {
                        @memcpy(secondary[0..input.len], input);
                        out.second = input.len;
                    }
                } else if (input.len <= primary.len) {
                    @memcpy(primary[0..input.len], input);
                    out.first = input.len;
                }
                if (op == .duplicate and out.second == 0 and out.first != 0 and out.first <= secondary.len) {
                    @memcpy(secondary[0..out.first], primary[0..out.first]);
                    out.second = out.first;
                    self.duplicated += 1;
                } else if (op == .duplicate and out.second != 0) {
                    self.duplicated += 1;
                }
                return out;
            },
        }
    }

    pub fn release(self: *LossyPipe, out: []u8) usize {
        if (self.held_len == 0 or self.held_len > out.len) return 0;
        @memcpy(out[0..self.held_len], self.held[0..self.held_len]);
        const n = self.held_len;
        self.held_len = 0;
        return n;
    }
};

test "NewReno uses the initial window and halves it on loss" {
    var r = Recovery{};
    try std.testing.expectEqual(@as(u64, 12000), r.cwnd);
    try std.testing.expectEqual(@as(i64, 1022), probeTimeout(r));
    onPacketSent(&r, 1200, 0);
    try std.testing.expectEqual(@as(u64, 1200), r.bytes_in_flight);
    onLoss(&r, 1200);
    try std.testing.expectEqual(@as(u64, 6000), r.cwnd);
    try std.testing.expectEqual(@as(u64, 6000), r.ssthresh);
    try std.testing.expectEqual(@as(u64, 0), r.bytes_in_flight);
    onPacketSent(&r, 1200, 10);
    onAck(&r, 1200, 10, 20);
    // cwnd equals ssthresh, so the ack grows the window by max_datagram² / cwnd.
    try std.testing.expectEqual(@as(u64, 6240), r.cwnd);
}

test "protected initial packet roundtrip" {
    const dcid = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const scid = [_]u8{ 8, 7, 6, 5, 4, 3, 2, 1 };
    const keys = quic_tls.initialLevel(&dcid);
    var frame: [64]u8 = undefined;
    const msg = "client-hello";
    const flen = try writeCrypto(&frame, msg);
    var packet: [256]u8 = undefined;
    const n = try writeLongPacket(&packet, .initial, &dcid, &scid, frame[0..flen], keys.client, 0, 0);
    var plain: [256]u8 = undefined;
    const opened = try openLongPayload(packet[0..n], keys.client, &plain);
    var crypto_buf: [64]u8 = undefined;
    const clen = try readCrypto(plain[0..opened.payload_len], &crypto_buf);
    try std.testing.expectEqualStrings(msg, crypto_buf[0..clen]);
    const hdr = try peekLong(packet[0..n]);
    try std.testing.expectEqual(Header.Kind.initial, hdr.kind);
    try std.testing.expectEqualSlices(u8, &dcid, hdr.dcid);
}

test "one-rtt packets keep decrypting past 65,536 packet numbers" {
    const dcid = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const keys = quic_tls.initialLevel(&dcid).server;
    const payload = "stream-frames";
    // 0x7fff is the last two-byte number, 0x8000 the first four-byte one, and 70,000 is past
    // the old 65,535 limit.
    const cases = [_]struct { pn: u64, pn_len: usize }{
        .{ .pn = 0, .pn_len = 2 },
        .{ .pn = 0x7fff, .pn_len = 2 },
        .{ .pn = 0x8000, .pn_len = 4 },
        .{ .pn = 70_000, .pn_len = 4 },
        .{ .pn = 0x7fff_ffff, .pn_len = 4 },
    };
    for (cases) |c| {
        var packet: [128]u8 = undefined;
        const n = try writeShortPacket(&packet, &dcid, payload, keys, c.pn);
        try std.testing.expectEqual(1 + dcid.len + c.pn_len + payload.len + 16, n);
        var plain: [128]u8 = undefined;
        const opened = try openShortPayload(packet[0..n], dcid.len, keys, &plain);
        try std.testing.expectEqual(c.pn, opened.packet_number);
        try std.testing.expectEqualStrings(payload, plain[0..opened.payload_len]);
    }
    var packet: [128]u8 = undefined;
    try std.testing.expectError(error.Packet, writeShortPacket(&packet, &dcid, payload, keys, 0x8000_0000));
}

test "varint roundtrip" {
    var buf: [8]u8 = undefined;
    const n = try writeVarint(&buf, 0x049e);
    try std.testing.expectEqual(@as(usize, 2), n);
    var pos: usize = 0;
    try std.testing.expectEqual(@as(u64, 0x049e), try readVarint(buf[0..n], &pos));
}

test "long header and version negotiation" {
    const dcid = [_]u8{ 0x83, 0x94, 0xc8, 0xf0, 0x3e, 0x51, 0x57, 0x08 };
    var vn: [64]u8 = undefined;
    const n = try writeVersionNegotiation(&vn, &dcid, &.{});
    const hdr = try peekLong(vn[0..n]);
    try std.testing.expectEqual(Header.Kind.version_negotiation, hdr.kind);
    try std.testing.expectEqualSlices(u8, &dcid, hdr.dcid);
    try std.testing.expectEqual(@as(u32, version_1), std.mem.readInt(u32, vn[hdr.pn_offset..][0..4], .big));

    var initial: [64]u8 = undefined;
    initial[0] = 0xc0;
    std.mem.writeInt(u32, initial[1..5], version_1, .big);
    initial[5] = 8;
    @memcpy(initial[6..14], &dcid);
    initial[14] = 0;
    var pos: usize = 15;
    pos += try writeVarint(initial[pos..], 0);
    pos += try writeVarint(initial[pos..], 4);
    initial[pos] = 0;
    const parsed = try peekLong(initial[0 .. pos + 1]);
    try std.testing.expectEqual(Header.Kind.initial, parsed.kind);
    try std.testing.expectEqual(@as(u64, 4), parsed.length);
    try std.testing.expectEqualSlices(u8, &dcid, parsed.dcid);
    try std.testing.expectEqual(@as(usize, 0), parsed.token.len);

    const short = [_]u8{ 0x40, 1, 2, 3, 4, 5, 6, 7, 8, 0 };
    const sh = try peekShort(&short, 8);
    try std.testing.expectEqual(Header.Kind.one_rtt, sh.kind);
    try std.testing.expectEqual(@as(usize, 9), sh.pn_offset);
}

fn buildLong(
    out: []u8,
    pkt_type: u8,
    dcid: []const u8,
    scid: []const u8,
    payload: []const u8,
    keys: quic_tls.DirectionalKeys,
    pn: u64,
) !usize {
    var header: [64]u8 = undefined;
    var n: usize = 0;
    header[n] = 0xc0 | (pkt_type << 4) | 0x03;
    n += 1;
    std.mem.writeInt(u32, header[n..][0..4], version_1, .big);
    n += 4;
    header[n] = @intCast(dcid.len);
    n += 1;
    @memcpy(header[n..][0..dcid.len], dcid);
    n += dcid.len;
    header[n] = @intCast(scid.len);
    n += 1;
    @memcpy(header[n..][0..scid.len], scid);
    n += scid.len;
    if (pkt_type == 0) {
        header[n] = 0;
        n += 1;
    }
    const length: u64 = payload.len + 4 + 16;
    n += try writeVarint(header[n..], length);
    const pn_offset = n;
    header[n] = @intCast((pn >> 24) & 0xff);
    header[n + 1] = @intCast((pn >> 16) & 0xff);
    header[n + 2] = @intCast((pn >> 8) & 0xff);
    header[n + 3] = @intCast(pn & 0xff);
    n += 4;
    return quic_tls.sealLong(header[0..n], pn_offset, payload, out, keys, pn);
}

fn cryptoFrame(dst: []u8, data: []const u8) !usize {
    dst[0] = 0x06;
    var n: usize = 1;
    n += try writeVarint(dst[n..], 0);
    n += try writeVarint(dst[n..], data.len);
    @memcpy(dst[n..][0..data.len], data);
    return n + data.len;
}

fn payloadCrypto(plain: []const u8) ![]const u8 {
    var pos: usize = 0;
    while (pos < plain.len and plain[pos] == 0) pos += 1;
    if (pos >= plain.len or plain[pos] != 0x06) return error.Packet;
    pos += 1;
    _ = try readVarint(plain, &pos);
    const len = try readVarint(plain, &pos);
    return plain[pos .. pos + @as(usize, @intCast(len))];
}

test "protected handshake agrees" {
    const cert_pem = @import("h3_fixture.zig").cert_pem;
    const key_pem = @import("h3_fixture.zig").key_pem;
    const id = try quic_tls.loadIdentity(cert_pem, key_pem);
    const client_cid = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const original = [_]u8{ 8, 7, 6, 5, 4, 3, 2, 1 };
    const server_cid = [_]u8{ 9, 9, 9, 9, 9, 9, 9, 9 };
    var client = try quic_tls.Handshake.initClient([_]u8{0x11} ** 32, [_]u8{0x21} ** 32, client_cid, original);
    var server = try quic_tls.Handshake.initServer(&id, [_]u8{0x22} ** 32, [_]u8{0x31} ** 32, server_cid);
    server.peer_cid = client_cid;
    server.original_dcid = original;
    client.peer_cid = server_cid;
    try client.writeClientHello();

    var client_payload: [1400]u8 = undefined;
    var plen = try cryptoFrame(&client_payload, client.initial_send[0..client.initial_send_len]);
    while (plen < 1160) : (plen += 1) client_payload[plen] = 0;
    const initial = quic_tls.initialLevel(&original);
    var datagram: [1400]u8 = undefined;
    const dn = try buildLong(&datagram, 0, &original, &client_cid, client_payload[0..plen], initial.client, 0);
    var plain: [1400]u8 = undefined;
    const opened = try quic_tls.openLong(datagram[0..dn], initial.client, &plain);
    const ch = try payloadCrypto(plain[0..opened.payload_len]);
    try server.acceptInitial(ch);

    var spayload: [1400]u8 = undefined;
    const sn = try cryptoFrame(&spayload, server.initial_send[0..server.initial_send_len]);
    const s_init_n = try buildLong(&datagram, 0, &client_cid, &server_cid, spayload[0..sn], initial.server, 0);
    const s_opened = try quic_tls.openLong(datagram[0..s_init_n], initial.server, &plain);
    try client.acceptInitial(try payloadCrypto(plain[0..s_opened.payload_len]));

    const hs_keys = quic_tls.quicKeys(server.server_hs_secret, server.suite);
    const hn = try cryptoFrame(&spayload, server.handshake_send[0..server.handshake_send_len]);
    const s_hs_n = try buildLong(&datagram, 2, &client_cid, &server_cid, spayload[0..hn], hs_keys, 0);
    const hs_opened = try quic_tls.openLong(datagram[0..s_hs_n], hs_keys, &plain);
    try client.acceptHandshake(try payloadCrypto(plain[0..hs_opened.payload_len]));

    const client_hs = quic_tls.quicKeys(client.client_hs_secret, client.suite);
    const cn = try cryptoFrame(&spayload, client.handshake_send[0..client.handshake_send_len]);
    const c_hs_n = try buildLong(&datagram, 2, &server_cid, &client_cid, spayload[0..cn], client_hs, 0);
    const c_opened = try quic_tls.openLong(datagram[0..c_hs_n], client_hs, &plain);
    try server.acceptHandshake(try payloadCrypto(plain[0..c_opened.payload_len]));

    try std.testing.expect(client.done);
    try std.testing.expect(server.done);
    try std.testing.expectEqualSlices(u8, &client.client_app_secret, &server.client_app_secret);
}

test "freelist slot wipes keys" {
    const gpa = std.testing.allocator;
    const conn = try create(gpa);
    defer destroy(gpa, conn);
    conn.used = true;
    conn.levels[0].installed = true;
    conn.levels[0].client.key[0] = 0xaa;
    conn.levels[1].installed = true;
    conn.levels[1].server.secret[0] = 0xbb;
    conn.levels[2].installed = true;
    conn.levels[2].client.secret[0] = 0xcc;
    conn.local_cid[0] = 7;
    conn.header_arena_used = 4;
    conn.wipe();
    try std.testing.expect(!conn.used);
    try std.testing.expectEqual(@as(u8, 0), conn.local_cid[0]);
    try std.testing.expect(!conn.levels[0].installed);
    try std.testing.expect(!conn.levels[1].installed);
    try std.testing.expect(!conn.levels[2].installed);
    try std.testing.expectEqual(@as(u8, 0), conn.levels[0].client.key[0]);
    try std.testing.expectEqual(@as(u8, 0), conn.levels[1].server.secret[0]);
    try std.testing.expectEqual(@as(u8, 0), conn.levels[2].client.secret[0]);
    try std.testing.expectEqual(@as(usize, 0), conn.header_arena_used);
}

test "application keys install on the slot and a 0-RTT datagram does not move streams" {
    const cert_pem = @import("h3_fixture.zig").cert_pem;
    const key_pem = @import("h3_fixture.zig").key_pem;
    const id = try quic_tls.loadIdentity(cert_pem, key_pem);
    const client_cid = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const original = [_]u8{ 8, 7, 6, 5, 4, 3, 2, 1 };
    const server_cid = [_]u8{ 9, 9, 9, 9, 9, 9, 9, 9 };
    var client = try quic_tls.Handshake.initClient([_]u8{0x11} ** 32, [_]u8{0x21} ** 32, client_cid, original);
    var server_hs = try quic_tls.Handshake.initServer(&id, [_]u8{0x22} ** 32, [_]u8{0x31} ** 32, server_cid);
    server_hs.peer_cid = client_cid;
    server_hs.original_dcid = original;
    client.peer_cid = server_cid;
    try client.writeClientHello();
    try server_hs.acceptInitial(client.initial_send[0..client.initial_send_len]);
    try client.acceptInitial(server_hs.initial_send[0..server_hs.initial_send_len]);
    try client.acceptHandshake(server_hs.handshake_send[0..server_hs.handshake_send_len]);
    try server_hs.acceptHandshake(client.handshake_send[0..client.handshake_send_len]);

    const gpa = std.testing.allocator;
    const conn = try create(gpa);
    defer destroy(gpa, conn);
    conn.streams[0] = .{ .id = 0, .active = true, .recv_off = 40 };
    conn.stream_count = 1;
    installKeys(conn, &server_hs);
    try std.testing.expect(conn.levels[0].installed);
    try std.testing.expect(conn.levels[1].installed);
    try std.testing.expect(conn.levels[2].installed);
    try std.testing.expectEqualSlices(u8, &server_hs.client_app_secret, &conn.levels[2].client.secret);
    try std.testing.expectEqualSlices(u8, &server_hs.server_app_secret, &conn.levels[2].server.secret);
    try std.testing.expectEqualSlices(u8, &server_hs.client_hs_secret, &conn.levels[1].client.secret);
    try std.testing.expectEqual(quic_tls.Suite.aes_128_gcm, conn.levels[0].client.suite);

    const zero_rtt = [_]u8{
        0xd0, 0x00, 0x00, 0x00, 0x01, 8, 1, 2, 3, 4, 5, 6, 7, 8, 8, 9, 9, 9, 9, 9, 9, 9, 9, 0x00,
    };
    const initial = [_]u8{
        0xc0, 0x00, 0x00, 0x00, 0x01, 8, 1, 2, 3, 4, 5, 6, 7, 8, 8, 9, 9, 9, 9, 9, 9, 9, 9, 0x00, 0x00,
    };
    try std.testing.expect(try discardZeroRtt(conn, &zero_rtt));
    try std.testing.expect(!try discardZeroRtt(conn, &initial));
    try std.testing.expectEqual(@as(u64, 40), conn.streams[0].recv_off);
    try std.testing.expect(conn.streams[0].active);
    try std.testing.expectEqual(@as(u16, 1), conn.stream_count);
    try std.testing.expectEqual(@as(usize, 0), conn.header_arena_used);
}

test "connection close frame is recognized" {
    try std.testing.expect(closesConnection(&[_]u8{ 0x1c, 0x00, 0x00, 0x00 }));
    try std.testing.expect(closesConnection(&[_]u8{ 0x00, 0x1d, 0x00, 0x00 }));
    try std.testing.expect(!closesConnection(&[_]u8{0x01}));
    try std.testing.expect(!closesConnection(&[_]u8{ 0x08, 0x00, 0x1c }));
}

test "lossless handshake finishes inside the amplification budget" {
    const cert_pem = @import("h3_fixture.zig").cert_pem;
    const key_pem = @import("h3_fixture.zig").key_pem;
    const id = try quic_tls.loadIdentity(cert_pem, key_pem);
    const gpa = std.testing.allocator;
    const conn = try create(gpa);
    defer destroy(gpa, conn);
    const local_cid = [_]u8{ 9, 9, 9, 9, 9, 9, 9, 9 };
    const client_cid = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const original = [_]u8{ 8, 7, 6, 5, 4, 3, 2, 1 };
    try startServer(conn, &id, local_cid, [_]u8{0x22} ** 32, [_]u8{0x31} ** 32);
    conn.streams[0] = .{ .id = 0, .active = true, .recv_off = 11 };
    conn.stream_count = 1;

    var client = try quic_tls.Handshake.initClient([_]u8{0x11} ** 32, [_]u8{0x21} ** 32, client_cid, original);
    client.peer_cid = local_cid;
    try client.writeClientHello();
    var frame: [1400]u8 = undefined;
    const flen = try writeCrypto(&frame, client.initial_send[0..client.initial_send_len]);
    var packet: [1500]u8 = undefined;
    const init_keys = quic_tls.initialLevel(&original);
    const initial_n = try writeLongPacket(&packet, .initial, &original, &client_cid, frame[0..flen], init_keys.client, 0, 1200);

    const source = Source{ .addr = 0x7f000001, .port = 4433 };
    const zero_rtt = [_]u8{
        0xd0, 0x00, 0x00, 0x00, 0x01, 8, 1, 2, 3, 4, 5, 6, 7, 8, 8, 9, 9, 9, 9, 9, 9, 9, 9, 0x00,
    };
    var out: [4096]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try recvDatagram(conn, source, &zero_rtt, &out));
    try std.testing.expectEqual(@as(u64, 11), conn.streams[0].recv_off);
    try std.testing.expectEqual(@as(u16, 1), conn.stream_count);
    try std.testing.expect(!conn.path.verified);

    const reply = try recvDatagram(conn, source, packet[0..initial_n], &out);
    try std.testing.expect(reply > 0);
    try std.testing.expect(reply <= 3 * initial_n);
    try std.testing.expect(conn.amp_sent <= 3 * conn.amp_recv);
    try std.testing.expect(!conn.path.verified);
    try std.testing.expect(!conn.handshake_done);
    try std.testing.expectEqualSlices(u8, &local_cid, &conn.local_cid);
    try std.testing.expectEqual(@as(u8, 1), conn.peer_cid_count);
    try std.testing.expectEqualSlices(u8, &client_cid, conn.peer_cids[0].slice());
    try std.testing.expectEqual(@as(u64, 12000), conn.recovery.cwnd);
    try std.testing.expectEqual(std.math.maxInt(u64), conn.recovery.ssthresh);
    try std.testing.expectEqual(@as(u64, 0), conn.recovery.bytes_in_flight);

    var off: usize = 0;
    var saw_initial = false;
    var saw_handshake = false;
    while (off < reply) {
        try std.testing.expect((out[off] & 0x30) != 0x30);
        const hdr = try peekLong(out[off..]);
        try std.testing.expect(hdr.kind != .retry);
        try std.testing.expectEqualSlices(u8, &local_cid, hdr.scid);
        try std.testing.expectEqualSlices(u8, &client_cid, hdr.dcid);
        const end = off + hdr.pn_offset + @as(usize, @intCast(hdr.length));
        try std.testing.expect(end <= reply);
        var copy: [2048]u8 = undefined;
        const plen = end - off;
        try std.testing.expect(plen <= copy.len);
        @memcpy(copy[0..plen], out[off..end]);
        var plain: [2048]u8 = undefined;
        if (hdr.kind == .initial) {
            const opened = try openLongPayload(copy[0..plen], init_keys.server, &plain);
            var crypto_buf: [2048]u8 = undefined;
            const n = try readCrypto(plain[0..opened.payload_len], &crypto_buf);
            try client.acceptInitial(crypto_buf[0..n]);
            saw_initial = true;
        } else if (hdr.kind == .handshake) {
            const hs_keys = quic_tls.quicKeys(client.server_hs_secret, client.suite);
            const opened = try openLongPayload(copy[0..plen], hs_keys, &plain);
            var crypto_buf: [2048]u8 = undefined;
            const n = try readCrypto(plain[0..opened.payload_len], &crypto_buf);
            try client.acceptHandshake(crypto_buf[0..n]);
            saw_handshake = true;
        }
        off = end;
    }
    try std.testing.expect(saw_initial);
    try std.testing.expect(saw_handshake);
    try std.testing.expect(client.done);

    const fin_frame = try writeCrypto(&frame, client.handshake_send[0..client.handshake_send_len]);
    const client_hs = quic_tls.quicKeys(client.client_hs_secret, client.suite);
    const fin_n = try writeLongPacket(&packet, .handshake, &local_cid, &client_cid, frame[0..fin_frame], client_hs, 0, 0);
    const again = try recvDatagram(conn, source, packet[0..fin_n], &out);
    try std.testing.expectEqual(@as(usize, 0), again);
    try std.testing.expect(conn.handshake_done);
    try std.testing.expect(conn.path.verified);
    try std.testing.expectEqual(@as(u32, 0x7f000001), conn.path.addr);
    try std.testing.expectEqual(@as(u16, 4433), conn.path.port);
    try std.testing.expectEqualSlices(u8, &local_cid, &conn.local_cid);
    try std.testing.expectEqual(@as(u8, 1), conn.peer_cid_count);
    try std.testing.expect(conn.levels[2].installed);
    try std.testing.expectEqual(@as(u64, 11), conn.streams[0].recv_off);
    try std.testing.expectEqual(@as(u64, 12000), conn.recovery.cwnd);
    try std.testing.expectEqual(@as(u64, 0), conn.recovery.bytes_in_flight);
}

test "an unanswered server flight is sent again until the budget is spent" {
    const cert_pem = @import("h3_fixture.zig").cert_pem;
    const key_pem = @import("h3_fixture.zig").key_pem;
    const id = try quic_tls.loadIdentity(cert_pem, key_pem);
    const gpa = std.testing.allocator;
    const conn = try create(gpa);
    defer destroy(gpa, conn);
    try startServer(conn, &id, [_]u8{4} ** 8, [_]u8{0x22} ** 32, [_]u8{0x31} ** 32);
    try std.testing.expectEqual(@as(i64, 0), flightDeadline(conn));

    const client_cid = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const original = [_]u8{ 8, 7, 6, 5, 4, 3, 2, 1 };
    var client = try quic_tls.Handshake.initClient([_]u8{0x41} ** 32, [_]u8{0x51} ** 32, client_cid, original);
    try client.writeClientHello();
    var frame: [1400]u8 = undefined;
    const flen = try writeCrypto(&frame, client.initial_send[0..client.initial_send_len]);
    var packet: [1500]u8 = undefined;
    const keys = quic_tls.initialLevel(&original);
    const n = try writeLongPacket(&packet, .initial, &original, &client_cid, frame[0..flen], keys.client, 0, 1200);
    var out: [4096]u8 = undefined;
    const first = try recvDatagram(conn, .{ .addr = 1, .port = 2 }, packet[0..n], &out);
    try std.testing.expect(first > 0);

    const at = flightDeadline(conn);
    try std.testing.expectEqual(@as(usize, 0), repeatFlight(conn, at - 1, &out));
    const second = repeatFlight(conn, at, &out);
    try std.testing.expectEqual(first, second);
    try std.testing.expectEqual(@as(u64, 2), conn.spaces[1].next_send);
    try std.testing.expectEqual(@as(u32, 1), conn.path.addr);
    try std.testing.expect(!conn.path.verified);
    // The wait doubles each time.
    try std.testing.expectEqual(2 * probeTimeout(conn.link.rec), flightDeadline(conn) - at);

    // The repeated ServerHello still opens, behind the ACK of the ClientHello.
    const hdr = try peekLong(&out);
    var plain: [2048]u8 = undefined;
    const opened = try openLongPayload(out[0 .. hdr.pn_offset + @as(usize, @intCast(hdr.length))], keys.server, &plain);
    try std.testing.expectEqual(@as(u8, 0x02), plain[0]);
    var crypto: [2048]u8 = undefined;
    try client.acceptInitial(crypto[0..try readCrypto(plain[0..opened.payload_len], &crypto)]);

    var repeats: usize = 1;
    while (flightDeadline(conn) != 0) : (repeats += 1) _ = repeatFlight(conn, flightDeadline(conn), &out);
    try std.testing.expectEqual(@as(usize, max_flight_tries), repeats);
    try std.testing.expect(conn.amp_sent <= 3 * conn.amp_recv);
}

test "send budget withholds a server flight that would exceed three times the bytes received" {
    const cert_pem = @import("h3_fixture.zig").cert_pem;
    const key_pem = @import("h3_fixture.zig").key_pem;
    const id = try quic_tls.loadIdentity(cert_pem, key_pem);
    const gpa = std.testing.allocator;
    const conn = try create(gpa);
    defer destroy(gpa, conn);
    const local_cid = [_]u8{ 4, 4, 4, 4, 4, 4, 4, 4 };
    try startServer(conn, &id, local_cid, [_]u8{0x22} ** 32, [_]u8{0x31} ** 32);
    conn.amp_recv = 30;
    conn.amp_sent = 0;
    try std.testing.expect(clampSend(conn, 90));
    try std.testing.expect(!clampSend(conn, 1));
    try std.testing.expectEqual(@as(u64, 90), conn.amp_sent);
    conn.amp_sent = 0;
    conn.path.verified = true;
    try std.testing.expect(clampSend(conn, 1000));

    conn.path.verified = false;
    conn.amp_recv = 0;
    conn.amp_sent = 1_000_000;
    const client_cid = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const original = [_]u8{ 8, 7, 6, 5, 4, 3, 2, 1 };
    var client = try quic_tls.Handshake.initClient([_]u8{0x41} ** 32, [_]u8{0x51} ** 32, client_cid, original);
    try client.writeClientHello();
    var frame: [1400]u8 = undefined;
    const flen = try writeCrypto(&frame, client.initial_send[0..client.initial_send_len]);
    var packet: [1500]u8 = undefined;
    const keys = quic_tls.initialLevel(&original);
    const n = try writeLongPacket(&packet, .initial, &original, &client_cid, frame[0..flen], keys.client, 0, 1200);
    var out: [4096]u8 = undefined;
    const reply = try recvDatagram(conn, .{ .addr = 1, .port = 2 }, packet[0..n], &out);
    try std.testing.expectEqual(@as(usize, 0), reply);
    try std.testing.expectEqual(@as(u64, 1_000_000), conn.amp_sent);
    try std.testing.expect(!conn.handshake_done);
    try std.testing.expectEqualSlices(u8, &local_cid, &conn.local_cid);
}

test "retry integrity tag matches the RFC 9001 sample" {
    const odcid = [_]u8{ 0x83, 0x94, 0xc8, 0xf0, 0x3e, 0x51, 0x57, 0x08 };
    const packet = [_]u8{
        0xff, 0x00, 0x00, 0x00, 0x01, 0x00, 0x08,
        0xf0, 0x67, 0xa5, 0x50, 0x2a, 0x42, 0x62,
        0xb5, 0x74, 0x6f, 0x6b, 0x65, 0x6e,
    };
    const expect = [_]u8{
        0x04, 0xa2, 0x65, 0xba, 0x2e, 0xff, 0x4d, 0x82,
        0x90, 0x58, 0xfb, 0x3f, 0x0f, 0x24, 0x96, 0xba,
    };
    const tag = retryIntegrityTag(&odcid, &packet);
    try std.testing.expectEqualSlices(u8, &expect, &tag);
}

test "0-RTT stream data is delivered once" {
    const gpa = std.testing.allocator;
    const conn = try create(gpa);
    defer destroy(gpa, conn);
    conn.used = true;
    conn.handshake_done = true;
    conn.streams[0] = .{ .id = 0, .active = true, .recv_off = 0 };
    conn.stream_count = 1;
    installEarlyKeys(conn, [_]u8{0x44} ** 32, .aes_128_gcm);
    var frame = [_]u8{ 0x0a, 0x00, 0x04, 'a', 'b', 'c', 'd' };
    const dcid = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const scid = [_]u8{ 8, 7, 6, 5, 4, 3, 2, 1 };
    var packet: [256]u8 = undefined;
    const n = try writeLongPacket(&packet, .zero_rtt, &dcid, &scid, &frame, conn.early_keys, 0, 0);
    var out: [64]u8 = undefined;
    _ = try recvDatagram(conn, .{ .addr = 1, .port = 2 }, packet[0..n], &out);
    try std.testing.expectEqual(@as(u64, 4), conn.streams[0].recv_off);
    try std.testing.expect(conn.early_plain_len > 0);
    _ = try recvDatagram(conn, .{ .addr = 1, .port = 2 }, packet[0..n], &out);
    try std.testing.expectEqual(@as(u64, 4), conn.streams[0].recv_off);
}

test "Retry uses the new connection id and keeps the original destination id" {
    const cert_pem = @import("h3_fixture.zig").cert_pem;
    const key_pem = @import("h3_fixture.zig").key_pem;
    const id = try quic_tls.loadIdentity(cert_pem, key_pem);
    const gpa = std.testing.allocator;
    const conn = try create(gpa);
    defer destroy(gpa, conn);
    const local_cid = [_]u8{ 9, 9, 9, 9, 9, 9, 9, 1 };
    const client_cid = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 9 };
    const original = [_]u8{ 8, 7, 6, 5, 4, 3, 2, 9 };
    try startServer(conn, &id, local_cid, [_]u8{0x22} ** 32, [_]u8{0x31} ** 32);
    conn.want_retry = true;
    var client = try quic_tls.Handshake.initClient([_]u8{0x19} ** 32, [_]u8{0x29} ** 32, client_cid, original);
    client.peer_cid = local_cid;
    try client.writeClientHello();
    var frame: [1400]u8 = undefined;
    const flen = try writeCrypto(&frame, client.initial_send[0..client.initial_send_len]);
    var packet: [1500]u8 = undefined;
    const first_keys = quic_tls.initialLevel(&original);
    const initial_n = try writeLongPacket(&packet, .initial, &original, &client_cid, frame[0..flen], first_keys.client, 0, 1200);
    const source = Source{ .addr = 0x7f000001, .port = 4433 };
    var out: [4096]u8 = undefined;
    const retry_n = try recvDatagram(conn, source, packet[0..initial_n], &out);
    try std.testing.expect(retry_n > 16);
    const rh = try peekLong(out[0..retry_n]);
    try std.testing.expect(rh.kind == .retry);
    try std.testing.expectEqualSlices(u8, &local_cid, rh.scid);
    try std.testing.expect(!conn.handshake_done);
    const tag = retryIntegrityTag(&original, out[0 .. retry_n - 16]);
    try std.testing.expectEqualSlices(u8, out[retry_n - 16 .. retry_n], &tag);
    var token_copy: [64]u8 = undefined;
    try std.testing.expect(rh.token.len <= token_copy.len);
    @memcpy(token_copy[0..rh.token.len], rh.token);
    const token = token_copy[0..rh.token.len];
    const retry_keys = quic_tls.initialLevel(&local_cid);
    const second_n = try writeLongPacketToken(&packet, .initial, &local_cid, &client_cid, token, frame[0..flen], retry_keys.client, 0, 1200);
    const flight = try recvDatagram(conn, source, packet[0..second_n], &out);
    try std.testing.expect(flight > 0);
    try std.testing.expect(conn.retry_done);
    var off: usize = 0;
    var plain: [2048]u8 = undefined;
    var crypto_buf: [2048]u8 = undefined;
    while (off < flight) {
        const hdr = try peekLong(out[off..]);
        const end = off + hdr.pn_offset + @as(usize, @intCast(hdr.length));
        var copy: [2048]u8 = undefined;
        const plen = end - off;
        @memcpy(copy[0..plen], out[off..end]);
        if (hdr.kind == .initial) {
            const opened = try openLongPayload(copy[0..plen], retry_keys.server, &plain);
            const cn = try readCrypto(plain[0..opened.payload_len], &crypto_buf);
            try client.acceptInitial(crypto_buf[0..cn]);
        } else if (hdr.kind == .handshake) {
            const hs_keys = quic_tls.quicKeys(client.server_hs_secret, client.suite);
            const opened = try openLongPayload(copy[0..plen], hs_keys, &plain);
            const cn = try readCrypto(plain[0..opened.payload_len], &crypto_buf);
            try client.acceptHandshake(crypto_buf[0..cn]);
        }
        off = end;
    }
    try std.testing.expect(client.done);
    const fin = try writeCrypto(&frame, client.handshake_send[0..client.handshake_send_len]);
    const client_hs = quic_tls.quicKeys(client.client_hs_secret, client.suite);
    const fin_n = try writeLongPacket(&packet, .handshake, &local_cid, &client_cid, frame[0..fin], client_hs, 0, 0);
    _ = try recvDatagram(conn, source, packet[0..fin_n], &out);
    try std.testing.expect(conn.handshake_done);
    try std.testing.expectEqualSlices(u8, &original, &conn.hs.original_dcid);
}
