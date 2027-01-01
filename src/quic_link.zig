//! 1-RTT delivery for one QUIC connection: acknowledgements, loss recovery, and flow control.
//! RFC 9000 sections 4 and 13, RFC 9002. The server and the client each keep one `Link`.
const std = @import("std");
const quic = @import("quic.zig");
const quic_tls = @import("quic_tls.zig");

/// Three control streams, 128 responses, and room for refused requests.
const out_cap = 140;
/// Packets that can wait for an acknowledgement. This also bounds the congestion window.
const sent_cap = 256;
const chunk_cap = 512;
const range_cap = 32;
const early_cap = 128;
const max_cwnd: u64 = sent_cap * quic.max_datagram;
const packet_threshold = 3;
/// Request bytes and request streams the peer may use before the next grant. The handshake parameters start here.
const recv_window: u64 = 1_048_576;
const stream_window: u64 = 128;
/// No answer to this many probes in a row means the peer is gone.
pub const max_probes = 10;

/// Response bytes a connection may hold before it refuses more requests.
pub const max_held = 1 << 20;

/// Numbers seen so far, as ranges from the highest down. A number below `floor` counts as seen.
pub const Ranges = struct {
    lo: [range_cap]u64 = undefined,
    hi: [range_cap]u64 = undefined,
    n: usize = 0,
    floor: u64 = 0,

    /// False when `v` was already there, or is too old to tell.
    pub fn add(self: *Ranges, v: u64) bool {
        if (v < self.floor) return false;
        var i: usize = 0;
        while (i < self.n and v < self.lo[i]) i += 1;
        if (i < self.n and v <= self.hi[i]) return false;
        const below = i < self.n and self.hi[i] + 1 == v;
        const above = i > 0 and self.lo[i - 1] == v + 1;
        if (below and above) {
            self.lo[i - 1] = self.lo[i];
            var j = i;
            while (j + 1 < self.n) : (j += 1) {
                self.lo[j] = self.lo[j + 1];
                self.hi[j] = self.hi[j + 1];
            }
            self.n -= 1;
        } else if (below) {
            self.hi[i] = v;
        } else if (above) {
            self.lo[i - 1] = v;
        } else {
            if (self.n == range_cap) {
                if (i == range_cap) return false;
                self.n -= 1;
                self.floor = self.hi[self.n] + 1;
            }
            var j = self.n;
            while (j > i) : (j -= 1) {
                self.lo[j] = self.lo[j - 1];
                self.hi[j] = self.hi[j - 1];
            }
            self.lo[i] = v;
            self.hi[i] = v;
            self.n += 1;
        }
        return true;
    }

    pub fn has(self: *const Ranges, v: u64) bool {
        if (v < self.floor) return true;
        for (self.lo[0..self.n], self.hi[0..self.n]) |lo, hi| {
            if (v >= lo) return v <= hi;
        }
        return false;
    }

    /// One past the highest number seen.
    pub fn next(self: *const Ranges) u64 {
        return if (self.n == 0) 0 else self.hi[0] + 1;
    }
};

const Chunk = struct {
    off: u64 = 0,
    slot: u16 = 0,
    len: u16 = 0,
    kind: enum(u8) { data, fin, reset, blob } = .data,
};

const Sent = struct {
    pn: u64,
    sent_ms: i64,
    chunk_at: u32,
    chunks: u16,
    bytes: u16,
    live: bool,
    grants: bool,
};

const Out = struct {
    id: u64 = 0,
    used: bool = false,
    /// A copy of the whole stream. The handler's body does not outlive the call.
    bytes: []u8 = &.{},
    /// Offset of the first byte that was never sent.
    next: usize = 0,
    /// The peer's MAX_STREAM_DATA for this stream.
    max: u64 = 0,
    fin: bool = false,
    fin_sent: bool = false,
    /// Chunks of this stream in flight or waiting to be sent again.
    chunks: u32 = 0,
    reset: enum(u8) { none, due, sent, done } = .none,
    reset_code: u64 = 0,
    stop_sending: bool = false,
};

const Early = struct { id: u64 = 0, max: u64 = 0 };

pub const Link = struct {
    /// Set when stream data goes through the send queue. Null on in-process connections.
    gpa: ?std.mem.Allocator = null,
    rec: quic.Recovery = .{},

    /// Packet numbers received, and whether the peer still waits for an ACK.
    recv: Ranges = .{},
    ack_due: bool = false,
    /// The server's control and QPACK streams are queued.
    controls: bool = false,
    /// Request streams already answered, as stream id / 4.
    served: Ranges = .{},

    out: [out_cap]Out = [_]Out{.{}} ** out_cap,
    out_top: usize = 0,
    turn: usize = 0,
    held: usize = 0,

    sent: [sent_cap]Sent = undefined,
    sent_head: u32 = 0,
    sent_tail: u32 = 0,
    chunks: [chunk_cap]Chunk = undefined,
    chunk_head: u32 = 0,
    chunk_tail: u32 = 0,
    again: [chunk_cap]Chunk = undefined,
    again_len: usize = 0,
    largest_acked: ?u64 = null,
    /// Losses up to this packet number belong to one congestion event.
    recovery_end: ?u64 = null,
    last_sent_ms: i64 = 0,
    probes: u8 = 0,

    /// What the peer allows.
    peer_data: u64 = 0,
    peer_bidi: u64 = 0,
    peer_uni: u64 = 0,
    data_sent: u64 = 0,
    /// MAX_STREAM_DATA that came before its response was queued.
    early: [early_cap]Early = [_]Early{.{}} ** early_cap,

    /// What this side allows.
    auto_grant: bool = true,
    recv_data: u64 = 0,
    grant_data: u64 = recv_window,
    grant_streams: u64 = stream_window,
    grant_stream_id: u64 = 0,
    grant_stream: u64 = 0,
    grants_due: bool = false,

    /// Caller-owned frames sent as one piece and sent again until acknowledged.
    blob: []const u8 = &.{},
    blob_due: bool = false,

    pub fn reset(self: *Link) void {
        for (self.out[0..self.out_top]) |*s| self.dropBytes(s);
        self.* = .{};
    }

    pub fn setPeer(self: *Link, data: u64, bidi: u64, uni: u64) void {
        self.peer_data = @max(self.peer_data, data);
        self.peer_bidi = bidi;
        self.peer_uni = uni;
    }

    pub fn hasRoom(self: *Link) bool {
        if (self.out_top < out_cap) return true;
        for (&self.out) |*s| if (!s.used) return true;
        return false;
    }

    /// Queue one whole stream. `parts` are copied.
    pub fn sendStream(self: *Link, id: u64, parts: []const []const u8, fin: bool) error{NoSpace}!void {
        const gpa = self.gpa orelse return error.NoSpace;
        var total: usize = 0;
        for (parts) |p| total += p.len;
        const slot = self.freeOut() orelse return error.NoSpace;
        const bytes = gpa.alloc(u8, total) catch return error.NoSpace;
        var at: usize = 0;
        for (parts) |p| {
            @memcpy(bytes[at..][0..p.len], p);
            at += p.len;
        }
        var max = if (id & 2 != 0) self.peer_uni else self.peer_bidi;
        const early = &self.early[@intCast((id >> 2) % early_cap)];
        if (early.id == id) max = @max(max, early.max);
        slot.* = .{ .id = id, .used = true, .bytes = bytes, .max = max, .fin = fin };
        self.held += total;
    }

    /// Queue RESET_STREAM, with STOP_SENDING when `stop_sending` is set.
    pub fn resetStream(self: *Link, id: u64, code: u64, stop_sending: bool) error{NoSpace}!void {
        const slot = self.find(id) orelse blk: {
            const s = self.freeOut() orelse return error.NoSpace;
            s.* = .{ .id = id, .used = true };
            break :blk s;
        };
        if (slot.reset != .none) return;
        self.dropBytes(slot);
        slot.reset = .due;
        slot.reset_code = code;
        slot.stop_sending = stop_sending;
    }

    /// Responses with bytes still to be sent for the first time.
    pub fn openRequests(self: *const Link) u32 {
        var n: u32 = 0;
        for (self.out[0..self.out_top]) |*s| {
            if (s.used and s.id & 3 == 0 and s.reset == .none and !s.fin_sent) n += 1;
        }
        return n;
    }

    /// Raise what the peer may send on the connection and on stream `id`.
    pub fn grant(self: *Link, data: u64, id: u64, stream: u64) void {
        self.grant_data = data;
        self.grant_stream_id = id;
        self.grant_stream = stream;
        self.grants_due = true;
    }

    /// Read the frames that concern delivery out of a packet that was not seen before.
    pub fn take(self: *Link, payload: []const u8, now_ms: i64, next_pn: u64) quic.Error!void {
        var pos: usize = 0;
        while (pos < payload.len) {
            const b = payload[pos];
            switch (b) {
                0x00, 0x02, 0x03, 0x1c, 0x1d => {},
                else => self.ack_due = true,
            }
            switch (b) {
                0x02, 0x03 => try self.takeAck(payload, &pos, now_ms, next_pn),
                0x05 => {
                    pos += 1;
                    const id = try quic.readVarint(payload, &pos);
                    const code = try quic.readVarint(payload, &pos);
                    if (self.find(id)) |s| if (s.id & 3 == 0) try self.resetStream(id, code, false);
                },
                0x10 => {
                    pos += 1;
                    self.peer_data = @max(self.peer_data, try quic.readVarint(payload, &pos));
                },
                0x11 => {
                    pos += 1;
                    const id = try quic.readVarint(payload, &pos);
                    const max = try quic.readVarint(payload, &pos);
                    if (self.find(id)) |s| {
                        s.max = @max(s.max, max);
                    } else {
                        const e = &self.early[@intCast((id >> 2) % early_cap)];
                        e.* = .{ .id = id, .max = if (e.id == id) @max(e.max, max) else max };
                    }
                },
                0x08...0x0f => {
                    const s = try quic.readStream(payload, &pos);
                    if (self.auto_grant) self.noteReceived(s.id, s.data.len);
                },
                else => if (!try quic.skipAuxFrame(payload, &pos)) return error.Packet,
            }
        }
    }

    fn noteReceived(self: *Link, id: u64, len: usize) void {
        self.recv_data += len;
        if (self.grant_data -| self.recv_data < recv_window / 2) {
            self.grant_data = self.recv_data + recv_window;
            self.grants_due = true;
        }
        if (id & 3 != 0) return;
        const opened = (id >> 2) + 1;
        if (self.grant_streams -| opened < stream_window / 2) {
            self.grant_streams = opened + stream_window;
            self.grants_due = true;
        }
    }

    fn takeAck(self: *Link, payload: []const u8, pos: *usize, now_ms: i64, next_pn: u64) quic.Error!void {
        const with_ecn = payload[pos.*] == 0x03;
        pos.* += 1;
        const largest = try quic.readVarint(payload, pos);
        _ = try quic.readVarint(payload, pos);
        const more = try quic.readVarint(payload, pos);
        const first = try quic.readVarint(payload, pos);
        if (largest >= next_pn or first > largest) return error.Protocol;
        var hi = largest;
        var lo = largest - first;
        // Both lists run from the highest packet number down, so one pass covers them.
        var at = self.sent_head;
        self.ackRange(&at, lo, hi, now_ms);
        var i: u64 = 0;
        while (i < more) : (i += 1) {
            const gap = try quic.readVarint(payload, pos);
            const len = try quic.readVarint(payload, pos);
            if (lo < 2 or gap > lo - 2) return error.Protocol;
            hi = lo - gap - 2;
            if (len > hi) return error.Protocol;
            lo = hi - len;
            self.ackRange(&at, lo, hi, now_ms);
        }
        if (with_ecn) for (0..3) |_| {
            _ = try quic.readVarint(payload, pos);
        };
        self.largest_acked = @max(self.largest_acked orelse 0, largest);
        self.detectLoss(now_ms);
        self.dropFinished();
    }

    fn ackRange(self: *Link, at: *u32, lo: u64, hi: u64, now_ms: i64) void {
        while (at.* != self.sent_tail) {
            const e = &self.sent[(at.* -% 1) % sent_cap];
            if (e.pn < lo) return;
            at.* -%= 1;
            if (e.pn > hi or !e.live) continue;
            e.live = false;
            quic.onAck(&self.rec, e.bytes, e.sent_ms, now_ms);
            self.rec.cwnd = @min(self.rec.cwnd, max_cwnd);
            for (0..e.chunks) |k| {
                const c = self.chunks[(e.chunk_at +% @as(u32, @intCast(k))) % chunk_cap];
                if (c.kind == .blob) continue;
                const s = &self.out[c.slot];
                s.chunks -= 1;
                if (c.kind == .reset) s.reset = .done;
                self.settle(s);
            }
        }
    }

    /// RFC 9002 section 6.1: three later packets, or 9/8 of a round trip.
    fn detectLoss(self: *Link, now_ms: i64) void {
        self.rec.loss_time_ms = 0;
        const largest = self.largest_acked orelse return;
        const delay = @max(@divTrunc(self.rec.smoothed_rtt_ms * 9, 8), 2);
        var i = self.sent_tail;
        while (i != self.sent_head) : (i +%= 1) {
            const e = &self.sent[i % sent_cap];
            if (e.pn >= largest) return;
            if (!e.live) continue;
            if (largest - e.pn < packet_threshold and now_ms - e.sent_ms < delay) {
                const due = e.sent_ms + delay;
                if (self.rec.loss_time_ms == 0 or due < self.rec.loss_time_ms) self.rec.loss_time_ms = due;
                continue;
            }
            if (self.recovery_end == null or e.pn > self.recovery_end.?) {
                self.recovery_end = self.sent[(self.sent_head -% 1) % sent_cap].pn;
                self.rec.ssthresh = @max(quic.min_window, self.rec.cwnd / 2);
                self.rec.cwnd = self.rec.ssthresh;
            }
            self.requeue(e);
        }
    }

    /// Take a packet out of flight and put what it carried back in line.
    fn requeue(self: *Link, e: *Sent) void {
        e.live = false;
        self.rec.bytes_in_flight -|= e.bytes;
        if (e.grants) self.grants_due = true;
        for (0..e.chunks) |k| {
            const c = self.chunks[(e.chunk_at +% @as(u32, @intCast(k))) % chunk_cap];
            if (c.kind == .blob) {
                self.blob_due = true;
                continue;
            }
            const s = &self.out[c.slot];
            if (c.kind == .reset) {
                s.chunks -= 1;
                s.reset = .due;
            } else if (s.reset != .none) {
                s.chunks -= 1;
                self.settle(s);
            } else {
                self.again[self.again_len] = c;
                self.again_len += 1;
            }
        }
    }

    fn dropFinished(self: *Link) void {
        while (self.sent_tail != self.sent_head) {
            const e = &self.sent[self.sent_tail % sent_cap];
            if (e.live) return;
            self.chunk_tail +%= e.chunks;
            self.sent_tail +%= 1;
        }
    }

    /// When `onTimer` has work, in monotonic milliseconds. 0 when nothing is in flight.
    pub fn deadline(self: *const Link) i64 {
        if (self.sent_tail == self.sent_head) return 0;
        if (self.rec.loss_time_ms != 0) return self.rec.loss_time_ms;
        const backoff: u6 = @intCast(@min(self.rec.pto_count, max_probes));
        return self.last_sent_ms + (quic.probeTimeout(self.rec) << backoff);
    }

    /// Declare late packets lost, or send the oldest data again when no ACK came at all.
    pub fn onTimer(self: *Link, now_ms: i64) void {
        const at = self.deadline();
        if (at == 0 or now_ms < at) return;
        if (self.rec.loss_time_ms != 0) {
            self.detectLoss(now_ms);
        } else {
            self.rec.pto_count +|= 1;
            if (self.rec.pto_count >= packet_threshold) self.rec.cwnd = quic.min_window;
            self.probes = 2;
            var left: usize = 2;
            var i = self.sent_tail;
            while (i != self.sent_head and left > 0) : (i +%= 1) {
                const e = &self.sent[i % sent_cap];
                if (!e.live) continue;
                self.requeue(e);
                left -= 1;
            }
        }
        self.dropFinished();
    }

    /// The pending ACK frame, or 0 bytes. The caller sends it.
    pub fn writeAck(self: *Link, dst: []u8) quic.Error!usize {
        if (!self.ack_due or self.recv.n == 0) return 0;
        const r = &self.recv;
        if (dst.len < 1) return error.NoSpace;
        dst[0] = 0x02;
        var n: usize = 1;
        n += try quic.writeVarint(dst[n..], r.hi[0]);
        n += try quic.writeVarint(dst[n..], 0);
        n += try quic.writeVarint(dst[n..], r.n - 1);
        n += try quic.writeVarint(dst[n..], r.hi[0] - r.lo[0]);
        for (1..r.n) |i| {
            n += try quic.writeVarint(dst[n..], r.lo[i - 1] - r.hi[i] - 2);
            n += try quic.writeVarint(dst[n..], r.hi[i] - r.lo[i]);
        }
        self.ack_due = false;
        return n;
    }

    /// Seal the next packet into `out`, or return null when there is nothing the peer may receive now.
    /// `pn` is the packet number to use, and is advanced.
    pub fn nextPacket(self: *Link, dcid: []const u8, keys: quic_tls.DirectionalKeys, pn: *u64, now_ms: i64, out: []u8) ?usize {
        var frames: [quic.max_datagram]u8 = undefined;
        // First byte, connection id, up to four packet number bytes, and the AEAD tag.
        const room = frames[0 .. frames.len - (1 + dcid.len + 4 + 16)];
        const first_chunk = self.chunk_head;
        var grants = false;
        var n: usize = 0;
        const eliciting = blk: {
            const window = self.probes > 0 or self.rec.bytes_in_flight + quic.max_datagram <= self.rec.cwnd;
            if (!window or self.sent_head -% self.sent_tail >= sent_cap) break :blk false;
            if (self.blob_due and self.blob.len <= room.len and self.chunkRoom()) {
                @memcpy(room[0..self.blob.len], self.blob);
                n = self.blob.len;
                self.blob_due = false;
                self.pushChunk(.{ .kind = .blob });
            }
            n += self.writeAck(room[n..]) catch 0;
            const before = n;
            if (self.grants_due) if (self.writeGrants(room[n..])) |g| {
                n += g;
                self.grants_due = false;
                grants = true;
            } else |_| {};
            n += self.writeResets(room[n..]);
            n += self.writeAgain(room[n..]);
            n += self.writeNew(room[n..]);
            break :blk n > before or self.chunk_head != first_chunk;
        };
        if (!eliciting and n == 0) n = self.writeAck(room) catch 0;
        if (n == 0) return null;
        // Header protection samples past the packet number, so a tiny packet is padded.
        while (n < 4) : (n += 1) room[n] = 0;
        const len = quic.writeShortPacket(out, dcid, room[0..n], keys, pn.*) catch return null;
        if (eliciting) {
            self.sent[self.sent_head % sent_cap] = .{
                .pn = pn.*,
                .sent_ms = now_ms,
                .chunk_at = first_chunk,
                .chunks = @intCast(self.chunk_head -% first_chunk),
                .bytes = @intCast(len),
                .live = true,
                .grants = grants,
            };
            self.sent_head +%= 1;
            self.rec.bytes_in_flight += len;
            self.last_sent_ms = now_ms;
            self.probes -|= 1;
        }
        pn.* += 1;
        return len;
    }

    fn writeGrants(self: *const Link, dst: []u8) quic.Error!usize {
        var n: usize = 0;
        n += try writeFrame(dst[n..], 0x10, &.{self.grant_data});
        if (self.auto_grant) n += try writeFrame(dst[n..], 0x12, &.{self.grant_streams});
        if (self.grant_stream != 0) n += try writeFrame(dst[n..], 0x11, &.{ self.grant_stream_id, self.grant_stream });
        return n;
    }

    fn writeResets(self: *Link, dst: []u8) usize {
        var n: usize = 0;
        for (self.out[0..self.out_top], 0..) |*s, i| {
            if (!s.used or s.reset != .due) continue;
            if (!self.chunkRoom()) break;
            var frame: [64]u8 = undefined;
            var len = writeFrame(&frame, 0x04, &.{ s.id, s.reset_code, s.next }) catch break;
            if (s.stop_sending) len += writeFrame(frame[len..], 0x05, &.{ s.id, s.reset_code }) catch break;
            if (len > dst.len - n) break;
            @memcpy(dst[n..][0..len], frame[0..len]);
            n += len;
            s.reset = .sent;
            s.chunks += 1;
            self.pushChunk(.{ .slot = @intCast(i), .kind = .reset });
        }
        return n;
    }

    /// Lost chunks go out before new data. A chunk that does not fit is split.
    fn writeAgain(self: *Link, dst: []u8) usize {
        var n: usize = 0;
        var done: usize = 0;
        while (done < self.again_len) {
            const c = &self.again[done];
            const s = &self.out[c.slot];
            if (s.reset != .none) {
                s.chunks -= 1;
                self.settle(s);
                done += 1;
                continue;
            }
            const fits = dataRoom(dst.len - n, s.id, c.off) orelse break;
            const len: u16 = @intCast(@min(fits, c.len));
            const whole = len == c.len;
            if (!whole and len == 0) break;
            if (!self.ringRoom() or (!whole and !self.chunkRoom())) break;
            const off: usize = @intCast(c.off);
            n += quic.writeStream(dst[n..], s.id, c.off, s.bytes[off..][0..len], whole and c.kind == .fin) catch break;
            if (whole) {
                self.pushChunk(c.*);
                done += 1;
            } else {
                self.pushChunk(.{ .off = c.off, .slot = c.slot, .len = len });
                s.chunks += 1;
                c.off += len;
                c.len -= len;
                break;
            }
        }
        if (done > 0) {
            std.mem.copyForwards(Chunk, self.again[0 .. self.again_len - done], self.again[done..self.again_len]);
            self.again_len -= done;
        }
        return n;
    }

    /// New bytes, inside the congestion window and both of the peer's limits. Streams take turns to go first.
    fn writeNew(self: *Link, dst: []u8) usize {
        var n: usize = 0;
        const top = self.out_top;
        for (0..top) |k| {
            const i = (self.turn + k) % top;
            const s = &self.out[i];
            if (!s.used or s.reset != .none or s.fin_sent) continue;
            const left = s.bytes.len - s.next;
            if (left == 0 and !s.fin) continue;
            if (!self.chunkRoom()) break;
            const fits = dataRoom(dst.len - n, s.id, s.next) orelse break;
            const credit = @min(s.max -| s.next, self.peer_data -| self.data_sent);
            const len: usize = @intCast(@min(left, fits, credit));
            if (len == 0 and left != 0) continue;
            const fin = s.fin and len == left;
            n += quic.writeStream(dst[n..], s.id, s.next, s.bytes[s.next..][0..len], fin) catch break;
            self.pushChunk(.{ .off = s.next, .slot = @intCast(i), .len = @intCast(len), .kind = if (fin) .fin else .data });
            s.chunks += 1;
            s.next += len;
            s.fin_sent = fin;
            self.data_sent += len;
        }
        if (n > 0) self.turn = (self.turn + 1) % top;
        return n;
    }

    /// Data bytes that fit behind a STREAM header in `space`. The length field takes two bytes.
    fn dataRoom(space: usize, id: u64, off: u64) ?usize {
        const header = 1 + quic.varintSize(id) + quic.varintSize(off) + 2;
        if (space < header) return null;
        return space - header;
    }

    /// Every chunk in flight must fit back into `again`, so the two are bounded together.
    fn chunkRoom(self: *const Link) bool {
        return self.ringRoom() and (self.chunk_head -% self.chunk_tail) + self.again_len < chunk_cap;
    }

    fn ringRoom(self: *const Link) bool {
        return self.chunk_head -% self.chunk_tail < chunk_cap;
    }

    fn pushChunk(self: *Link, c: Chunk) void {
        self.chunks[self.chunk_head % chunk_cap] = c;
        self.chunk_head +%= 1;
    }

    /// Free the slot once the peer has everything.
    fn settle(self: *Link, s: *Out) void {
        if (!s.used or s.chunks != 0) return;
        if (s.reset == .done or (s.reset == .none and s.fin_sent)) {
            self.dropBytes(s);
            s.used = false;
        }
    }

    fn dropBytes(self: *Link, s: *Out) void {
        if (!s.used) return;
        self.held -= s.bytes.len;
        if (self.gpa) |gpa| gpa.free(s.bytes);
        s.bytes = &.{};
    }

    fn find(self: *Link, id: u64) ?*Out {
        for (self.out[0..self.out_top]) |*s| {
            if (s.used and s.id == id) return s;
        }
        return null;
    }

    fn freeOut(self: *Link) ?*Out {
        for (self.out[0..self.out_top]) |*s| {
            if (!s.used) return s;
        }
        if (self.out_top == out_cap) return null;
        self.out_top += 1;
        return &self.out[self.out_top - 1];
    }
};

fn writeFrame(dst: []u8, kind: u8, values: []const u64) quic.Error!usize {
    if (dst.len < 1) return error.NoSpace;
    dst[0] = kind;
    var n: usize = 1;
    for (values) |v| n += try quic.writeVarint(dst[n..], v);
    return n;
}

const test_keys = quic_tls.DirectionalKeys{};
const test_cid = [_]u8{7} ** 8;

/// The receiving half of a test: opens packets, checks the bytes, and answers with ACKs and credit.
const Sink = struct {
    link: Link = .{ .auto_grant = false },
    pn: u64 = 0,
    got: []bool,
    want: []const u8,
    end: ?usize = null,
    top: usize = 0,

    fn open(self: *Sink, packet: []u8, now: i64) !void {
        try std.testing.expect(packet.len <= quic.max_datagram);
        var plain: [quic.max_datagram]u8 = undefined;
        const o = try quic.openShortPayload(packet, 8, test_keys, &plain);
        if (!self.link.recv.add(o.packet_number)) return;
        const payload = plain[0..o.payload_len];
        try self.link.take(payload, now, self.pn);
        var pos: usize = 0;
        while (pos < payload.len) {
            if (payload[pos] & 0xf8 != 0x08) {
                _ = try quic.skipAuxFrame(payload, &pos);
                continue;
            }
            const s = try quic.readStream(payload, &pos);
            if (s.id != 0) continue;
            const off: usize = @intCast(s.offset);
            try std.testing.expectEqualSlices(u8, self.want[off..][0..s.data.len], s.data);
            @memset(self.got[off..][0..s.data.len], true);
            self.top = @max(self.top, off + s.data.len);
            if (s.fin) self.end = off + s.data.len;
        }
    }

    fn complete(self: *const Sink) bool {
        if (self.end == null or self.end.? != self.want.len) return false;
        return std.mem.findScalar(bool, self.got, false) == null;
    }
};

/// Move every packet `from` may send now, losing those `lose` picks. Returns how many were sent.
fn carry(from: *Link, pn: *u64, now: i64, to: anytype, lose: *const fn (u64) bool) !usize {
    var packet: [quic.max_datagram]u8 = undefined;
    var n: usize = 0;
    while (from.nextPacket(&test_cid, test_keys, pn, now, &packet)) |len| {
        n += 1;
        if (lose(pn.* - 1)) continue;
        try to.open(packet[0..len], now);
    }
    return n;
}

const Source = struct {
    link: *Link,
    pn: *u64,

    fn open(self: Source, packet: []u8, now: i64) !void {
        var plain: [quic.max_datagram]u8 = undefined;
        const o = try quic.openShortPayload(packet, 8, test_keys, &plain);
        if (!self.link.recv.add(o.packet_number)) return;
        try self.link.take(plain[0..o.payload_len], now, self.pn.*);
    }
};

fn never(_: u64) bool {
    return false;
}

fn every9th(pn: u64) bool {
    return pn % 9 == 4;
}

fn testBody(gpa: std.mem.Allocator, len: usize) ![]u8 {
    const body = try gpa.alloc(u8, len);
    for (body, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 8));
    return body;
}

test "ranges merge, report repeats, and forget the oldest first" {
    var r: Ranges = .{};
    for ([_]u64{ 5, 3, 4, 9, 0 }) |v| try std.testing.expect(r.add(v));
    try std.testing.expectEqual(@as(usize, 3), r.n);
    try std.testing.expect(!r.add(4));
    try std.testing.expect(r.has(5) and !r.has(6) and !r.has(1));
    try std.testing.expectEqual(@as(u64, 10), r.next());

    var many: Ranges = .{};
    for (0..range_cap + 1) |i| try std.testing.expect(many.add(i * 2));
    try std.testing.expectEqual(range_cap, many.n);
    try std.testing.expect(!many.add(0));
    try std.testing.expect(many.has(0));
}

test "a stream stops at each credit limit and resumes when the peer raises it" {
    const gpa = std.testing.allocator;
    const body = try testBody(gpa, 5000);
    defer gpa.free(body);
    const got = try gpa.alloc(bool, body.len);
    defer gpa.free(got);
    @memset(got, false);

    var link: Link = .{ .gpa = gpa };
    defer link.reset();
    link.setPeer(3000, 2000, 0);
    try link.sendStream(0, &.{ body[0..10], body[10..] }, true);
    var pn: u64 = 0;
    var sink: Sink = .{ .got = got, .want = body };
    const back: Source = .{ .link = &link, .pn = &pn };

    _ = try carry(&link, &pn, 1, &sink, never);
    try std.testing.expectEqual(@as(usize, 2000), sink.top);
    // The stream may grow, but the connection limit is next.
    sink.link.grant(3000, 0, 5000);
    _ = try carry(&sink.link, &sink.pn, 2, back, never);
    _ = try carry(&link, &pn, 3, &sink, never);
    try std.testing.expectEqual(@as(usize, 3000), sink.top);
    try std.testing.expect(!sink.complete());
    // An ACK alone gives no credit.
    _ = try carry(&sink.link, &sink.pn, 4, back, never);
    try std.testing.expectEqual(@as(usize, 0), try carry(&link, &pn, 5, &sink, never));
    sink.link.grant(5000, 0, 5000);
    _ = try carry(&sink.link, &sink.pn, 6, back, never);
    _ = try carry(&link, &pn, 7, &sink, never);
    try std.testing.expect(sink.complete());
    _ = try carry(&sink.link, &sink.pn, 8, back, never);
    try std.testing.expectEqual(@as(usize, 0), link.held);
    try std.testing.expectEqual(@as(u32, 0), link.openRequests());
    try std.testing.expectEqual(@as(i64, 0), link.deadline());
}

test "credit that arrives before the response is queued still counts" {
    const gpa = std.testing.allocator;
    var link: Link = .{ .gpa = gpa };
    defer link.reset();
    link.setPeer(10_000, 1, 0);
    try link.take(&.{ 0x11, 4, 63 }, 1, 0);
    try link.sendStream(4, &.{&([_]u8{'x'} ** 60)}, true);
    var pn: u64 = 0;
    var packet: [quic.max_datagram]u8 = undefined;
    try std.testing.expect(link.nextPacket(&test_cid, test_keys, &pn, 1, &packet) != null);
    try std.testing.expectEqual(@as(u64, 60), link.data_sent);
}

test "lost packets are found and sent again" {
    const gpa = std.testing.allocator;
    const body = try testBody(gpa, 400_000);
    defer gpa.free(body);
    const got = try gpa.alloc(bool, body.len);
    defer gpa.free(got);
    @memset(got, false);

    var link: Link = .{ .gpa = gpa };
    defer link.reset();
    link.setPeer(1 << 20, 1 << 20, 0);
    try link.sendStream(0, &.{body}, true);
    var pn: u64 = 0;
    var sink: Sink = .{ .got = got, .want = body };
    const back: Source = .{ .link = &link, .pn = &pn };
    var now: i64 = 1;
    var rounds: usize = 0;
    while (link.held > 0) : (rounds += 1) {
        try std.testing.expect(rounds < 2000);
        now += 5;
        link.onTimer(now);
        try std.testing.expect(link.rec.bytes_in_flight <= max_cwnd);
        _ = try carry(&link, &pn, now, &sink, every9th);
        now += 5;
        sink.link.onTimer(now);
        _ = try carry(&sink.link, &sink.pn, now, back, every9th);
    }
    try std.testing.expect(sink.complete());
    try std.testing.expectEqual(@as(usize, 0), link.again_len);
    try std.testing.expectEqual(@as(u64, 0), link.rec.bytes_in_flight);
}

test "the timer recovers a last packet that nothing follows" {
    const gpa = std.testing.allocator;
    var got = [_]bool{false} ** 5;
    var link: Link = .{ .gpa = gpa };
    defer link.reset();
    link.setPeer(100, 100, 0);
    try link.sendStream(0, &.{"hello"}, true);
    var pn: u64 = 0;
    var sink: Sink = .{ .got = &got, .want = "hello" };
    const Lose = struct {
        fn all(_: u64) bool {
            return true;
        }
    };
    try std.testing.expectEqual(@as(usize, 1), try carry(&link, &pn, 100, &sink, Lose.all));
    const at = link.deadline();
    try std.testing.expect(at > 100);
    link.onTimer(at - 1);
    try std.testing.expectEqual(@as(usize, 0), try carry(&link, &pn, at - 1, &sink, never));
    link.onTimer(at);
    try std.testing.expectEqual(@as(usize, 1), try carry(&link, &pn, at, &sink, never));
    try std.testing.expect(sink.complete());
    try std.testing.expectEqual(@as(u8, 1), link.rec.pto_count);
}

test "STOP_SENDING frees the body and draws RESET_STREAM" {
    const gpa = std.testing.allocator;
    const body = try testBody(gpa, 100_000);
    defer gpa.free(body);
    var link: Link = .{ .gpa = gpa };
    defer link.reset();
    link.setPeer(1 << 20, 1 << 20, 0);
    try link.sendStream(0, &.{body}, true);
    var pn: u64 = 0;
    var packet: [quic.max_datagram]u8 = undefined;
    _ = link.nextPacket(&test_cid, test_keys, &pn, 1, &packet).?;
    try link.take(&.{ 0x05, 0, 9 }, 2, pn);
    try std.testing.expectEqual(@as(usize, 0), link.held);
    const n = link.nextPacket(&test_cid, test_keys, &pn, 2, &packet).?;
    var plain: [quic.max_datagram]u8 = undefined;
    const o = try quic.openShortPayload(packet[0..n], 8, test_keys, &plain);
    try std.testing.expect(std.mem.find(u8, plain[0..o.payload_len], &.{ 0x04, 0, 9 }) != null);
    // One ACK for both packets settles the stream.
    try link.take(&.{ 0x02, 1, 0, 0, 1 }, 3, pn);
    try std.testing.expectEqual(@as(u32, 0), link.openRequests());
}

test "an ACK for a packet that was never sent is refused" {
    var link: Link = .{};
    try std.testing.expectError(error.Protocol, link.take(&.{ 0x02, 5, 0, 0, 0 }, 1, 5));
    try std.testing.expectError(error.Protocol, link.take(&.{ 0x02, 1, 0, 0, 2 }, 1, 5));
}
