//! Reliability for one QUIC connection: which packets arrived, which frames still need an
//! acknowledgement, and when to send them again. RFC 9000 section 13 and RFC 9002.
//! Nothing here touches a socket or a key, so a test can drive it with a clock of its own.

const std = @import("std");
const quic = @import("quic.zig");

/// Frame bytes one packet carries. With the short header, the tag, and an ACK frame the
/// datagram stays inside 1200 bytes.
pub const chunk_cap = 1080;
pub const max_chunks = 64;
/// Free chunks a request needs before it is accepted: one 8 KiB reply, split into packets.
pub const reply_chunks = 12;
/// Largest ACK frame `writeAck` produces.
pub const max_ack_len = 64;
/// Probe timeouts in a row before the peer is taken to be gone.
const max_probes = 10;
const max_flight_tries = 6;
const packet_threshold = 3;
const never = std.math.maxInt(i64);

/// Packet numbers received in one packet number space.
pub const RecvSpace = struct {
    const Range = struct { lo: u64, hi: u64 };
    const max_ranges = 32;

    /// Highest range first. Ranges never touch.
    ranges: [max_ranges]Range = undefined,
    len: u8 = 0,
    /// Every number below this counts as received. Raised when the oldest range is dropped.
    floor: u64 = 0,
    ack_due: bool = false,

    pub fn largest(self: *const RecvSpace) ?u64 {
        return if (self.len == 0) null else self.ranges[0].hi;
    }

    pub fn contains(self: *const RecvSpace, pn: u64) bool {
        if (pn < self.floor) return true;
        for (self.ranges[0..self.len]) |r| {
            if (pn > r.hi) return false;
            if (pn >= r.lo) return true;
        }
        return false;
    }

    /// Record `pn`. False means it was already there.
    pub fn add(self: *RecvSpace, pn: u64) bool {
        if (self.contains(pn)) return false;
        var i: usize = 0;
        while (i < self.len and self.ranges[i].lo > pn) i += 1;
        const joins_lower = i < self.len and self.ranges[i].hi + 1 == pn;
        const joins_upper = i > 0 and self.ranges[i - 1].lo == pn + 1;
        if (joins_lower and joins_upper) {
            self.ranges[i - 1].lo = self.ranges[i].lo;
            self.remove(i);
        } else if (joins_lower) {
            self.ranges[i].hi = pn;
        } else if (joins_upper) {
            self.ranges[i - 1].lo = pn;
        } else {
            if (self.len == max_ranges) {
                const oldest = self.ranges[max_ranges - 1];
                if (i == max_ranges) {
                    self.floor = pn + 1;
                    return true;
                }
                self.floor = oldest.hi + 1;
                self.len -= 1;
            }
            var j: usize = self.len;
            while (j > i) : (j -= 1) self.ranges[j] = self.ranges[j - 1];
            self.ranges[i] = .{ .lo = pn, .hi = pn };
            self.len += 1;
        }
        return true;
    }

    fn remove(self: *RecvSpace, at: usize) void {
        var j = at;
        while (j + 1 < self.len) : (j += 1) self.ranges[j] = self.ranges[j + 1];
        self.len -= 1;
    }

    /// One ACK frame with the newest ranges that fit. 0 when nothing was received.
    pub fn writeAck(self: *const RecvSpace, dst: []u8) usize {
        if (self.len == 0) return 0;
        // Each number is at most 8 bytes, so the first range always fits and 2 more do as well.
        const extra: usize = @min(@as(usize, self.len) - 1, 2);
        var buf: [max_ack_len]u8 = undefined;
        buf[0] = 0x02;
        var n: usize = 1;
        const first = self.ranges[0];
        const head = [_]u64{ first.hi, 0, extra, first.hi - first.lo };
        for (head) |v| n += quic.writeVarint(buf[n..], v) catch return 0;
        for (1..extra + 1) |i| {
            const gap = self.ranges[i - 1].lo - self.ranges[i].hi - 2;
            n += quic.writeVarint(buf[n..], gap) catch return 0;
            n += quic.writeVarint(buf[n..], self.ranges[i].hi - self.ranges[i].lo) catch return 0;
        }
        if (n > dst.len) return 0;
        @memcpy(dst[0..n], buf[0..n]);
        return n;
    }
};

/// Request streams that were answered, so a copy that arrives later does not run the handler again.
pub const FinishedStreams = struct {
    const window = 1024;

    /// Every client bidirectional stream below this index is finished.
    base: u64 = 0,
    bits: [window / 64]u64 = [_]u64{0} ** (window / 64),

    pub fn contains(self: *const FinishedStreams, id: u64) bool {
        const index = id >> 2;
        if (index < self.base) return true;
        if (index >= self.base + window) return false;
        const at = index % window;
        return self.bits[@intCast(at / 64)] >> @intCast(at % 64) & 1 != 0;
    }

    pub fn add(self: *FinishedStreams, id: u64) void {
        const index = id >> 2;
        if (index < self.base) return;
        if (index >= self.base + window) {
            const base = index - window + 1;
            if (base - self.base >= window) {
                @memset(&self.bits, 0);
            } else {
                var i = self.base;
                while (i < base) : (i += 1) self.bits[@intCast(i % window / 64)] &= ~bit(i);
            }
            self.base = base;
        }
        self.bits[@intCast(index % window / 64)] |= bit(index);
    }

    fn bit(index: u64) u64 {
        return @as(u64, 1) << @intCast(index % 64);
    }
};

/// Frames sent or waiting to be sent in the application packet number space.
pub const SendQueue = struct {
    /// One bit per slot. A slot in neither set is free.
    queued: u64 = 0,
    sent: u64 = 0,
    /// Order the frames were queued in. A retransmission keeps its place.
    seq: [max_chunks]u64 = undefined,
    pn: [max_chunks]u64 = undefined,
    sent_ms: [max_chunks]i64 = undefined,
    /// Datagram bytes counted in flight.
    size: [max_chunks]u16 = undefined,
    len: [max_chunks]u16 = undefined,
    bytes: [max_chunks][chunk_cap]u8 = undefined,
    next_seq: u64 = 0,
    largest_acked: ?u64 = null,
    last_sent_ms: i64 = 0,
    /// Losses of packets sent before this belong to a loss that already shrank the window.
    recovery_from_ms: i64 = -1,
    /// The next packet may ignore the congestion window.
    probe: bool = false,

    pub fn reset(self: *SendQueue) void {
        self.queued = 0;
        self.sent = 0;
        self.next_seq = 0;
        self.largest_acked = null;
        self.last_sent_ms = 0;
        self.recovery_from_ms = -1;
        self.probe = false;
    }

    pub fn room(self: *const SendQueue) usize {
        return @popCount(~(self.queued | self.sent));
    }

    /// Copy `frames` into packets. A STREAM frame is split where a packet ends. Nothing is queued
    /// when a frame cannot be read or the queue is full.
    pub fn push(self: *SendQueue, frames: []const u8) bool {
        var taken: [max_chunks]u8 = undefined;
        var count: usize = 0;
        if (self.fill(frames, &taken, &count)) {
            for (taken[0..count]) |i| {
                self.seq[i] = self.next_seq;
                self.next_seq += 1;
            }
            return true;
        }
        for (taken[0..count]) |i| self.queued &= ~slotBit(i);
        return false;
    }

    fn fill(self: *SendQueue, frames: []const u8, taken: *[max_chunks]u8, count: *usize) bool {
        var pos: usize = 0;
        while (pos < frames.len) {
            const at = pos;
            const stream = readStream(frames, &pos) catch return false;
            if (stream) |s| {
                if (!self.fillStream(s, taken, count)) return false;
                continue;
            }
            if (!(quic.skipAuxFrame(frames, &pos) catch false)) {
                // An application's own frame type. Its length is unknown, so it goes out whole.
                pos = frames.len;
            }
            const frame = frames[at..pos];
            const dst = self.space(taken, count, frame.len) orelse return false;
            @memcpy(dst[0..frame.len], frame);
            self.len[taken[count.* - 1]] += @intCast(frame.len);
        }
        return true;
    }

    fn fillStream(self: *SendQueue, s: quic.StreamSlice, taken: *[max_chunks]u8, count: *usize) bool {
        // Type, stream id, offset, and length. The length is written after it is known to fit.
        const header = 1 + 8 + 8 + 2;
        var off: usize = 0;
        while (true) {
            const left = s.data.len - off;
            const dst = self.space(taken, count, header + @min(left, 64)) orelse return false;
            const part = @min(left, dst.len - header);
            const n = quic.writeStream(dst, s.id, s.offset + off, s.data[off..][0..part], s.fin and part == left) catch return false;
            self.len[taken[count.* - 1]] += @intCast(n);
            off += part;
            if (off == s.data.len) return true;
        }
    }

    /// Unused bytes of the packet being filled, or of a new one when fewer than `need` are left.
    fn space(self: *SendQueue, taken: *[max_chunks]u8, count: *usize, need: usize) ?[]u8 {
        if (need > chunk_cap) return null;
        if (count.* > 0) {
            const i = taken[count.* - 1];
            if (chunk_cap - self.len[i] >= need) return self.bytes[i][self.len[i]..];
        }
        const free = ~(self.queued | self.sent);
        if (free == 0) return null;
        const i: usize = @ctz(free);
        self.queued |= slotBit(i);
        self.len[i] = 0;
        taken[count.*] = @intCast(i);
        count.* += 1;
        return &self.bytes[i];
    }

    /// The oldest queued packet the congestion window allows.
    pub fn next(self: *const SendQueue, r: *const quic.Recovery) ?usize {
        if (self.queued == 0) return null;
        if (!self.probe and r.bytes_in_flight != 0 and r.bytes_in_flight + quic.max_datagram > r.cwnd) return null;
        return self.oldest(self.queued);
    }

    fn slotBit(i: usize) u64 {
        return @as(u64, 1) << @intCast(i);
    }

    fn oldest(self: *const SendQueue, set: u64) ?usize {
        var best: ?usize = null;
        var left = set;
        while (left != 0) : (left &= left - 1) {
            const i: usize = @ctz(left);
            if (best == null or self.seq[i] < self.seq[best.?]) best = i;
        }
        return best;
    }

    pub fn markSent(self: *SendQueue, r: *quic.Recovery, i: usize, pn: u64, size: usize, now_ms: i64) void {
        self.queued &= ~slotBit(i);
        self.sent |= slotBit(i);
        self.pn[i] = pn;
        self.size[i] = @intCast(size);
        self.sent_ms[i] = now_ms;
        self.last_sent_ms = now_ms;
        self.probe = false;
        quic.onPacketSent(r, size);
    }

    /// Apply every ACK frame in `payload`. `next_pn` is the first number not sent yet.
    pub fn onAcks(self: *SendQueue, r: *quic.Recovery, payload: []const u8, next_pn: u64, now_ms: i64) void {
        var pos: usize = 0;
        while (pos < payload.len) {
            const b = payload[pos];
            if (b == 0x02 or b == 0x03) {
                self.onAck(r, payload[pos + 1 ..], next_pn, now_ms) catch return;
            }
            if ((readStream(payload, &pos) catch return) != null) continue;
            if (!(quic.skipAuxFrame(payload, &pos) catch return)) return;
        }
    }

    fn onAck(self: *SendQueue, r: *quic.Recovery, frame: []const u8, next_pn: u64, now_ms: i64) quic.Error!void {
        var pos: usize = 0;
        const top = try quic.readVarint(frame, &pos);
        _ = try quic.readVarint(frame, &pos);
        var ranges = try quic.readVarint(frame, &pos);
        if (top >= next_pn) return error.Protocol;
        var hi = top;
        var any = false;
        while (true) {
            const span = try quic.readVarint(frame, &pos);
            if (span > hi) return error.Protocol;
            const lo = hi - span;
            var left = self.sent;
            while (left != 0) : (left &= left - 1) {
                const i: usize = @ctz(left);
                if (self.pn[i] < lo or self.pn[i] > hi) continue;
                // Only the newest packet gives a round trip that was not delayed by later ones.
                if (self.pn[i] == top) quic.onRtt(r, now_ms - self.sent_ms[i]);
                self.sent &= ~slotBit(i);
                quic.onAck(r, self.size[i]);
                any = true;
            }
            if (ranges == 0) break;
            ranges -= 1;
            const gap = try quic.readVarint(frame, &pos);
            if (gap + 2 > lo) return error.Protocol;
            hi = lo - gap - 2;
        }
        if (self.largest_acked == null or top > self.largest_acked.?) self.largest_acked = top;
        if (any) r.pto_count = 0;
        self.detect(r, now_ms);
    }

    /// Queue again what a later acknowledgement shows to be lost. RFC 9002 section 6.1.
    fn detect(self: *SendQueue, r: *quic.Recovery, now_ms: i64) void {
        r.loss_time_ms = 0;
        const top = self.largest_acked orelse return;
        const delay = @max(1, @divTrunc(r.smoothed_rtt_ms * 9, 8));
        var left = self.sent;
        while (left != 0) : (left &= left - 1) {
            const i: usize = @ctz(left);
            if (self.pn[i] > top) continue;
            const due = self.sent_ms[i] + delay;
            if (self.pn[i] + packet_threshold <= top or now_ms >= due) {
                self.requeue(i);
                r.bytes_in_flight -|= self.size[i];
                if (self.sent_ms[i] > self.recovery_from_ms) {
                    self.recovery_from_ms = now_ms;
                    quic.onLoss(r, 0);
                }
            } else if (r.loss_time_ms == 0 or due < r.loss_time_ms) {
                r.loss_time_ms = due;
            }
        }
    }

    fn requeue(self: *SendQueue, i: usize) void {
        self.sent &= ~slotBit(i);
        self.queued |= slotBit(i);
    }

    /// When `onTimer` has work to do. `never` when nothing is in flight.
    fn deadline(self: *const SendQueue, r: *const quic.Recovery) i64 {
        if (self.sent == 0) return never;
        if (r.loss_time_ms != 0) return r.loss_time_ms;
        return self.last_sent_ms + (quic.probeTimeout(r.*) << @intCast(@min(r.pto_count, max_probes)));
    }

    fn onTimer(self: *SendQueue, r: *quic.Recovery, now_ms: i64) void {
        if (now_ms < self.deadline(r)) return;
        if (r.loss_time_ms != 0) return self.detect(r, now_ms);
        if (r.pto_count >= max_probes) {
            self.reset();
            r.bytes_in_flight = 0;
            return;
        }
        r.pto_count += 1;
        const i = self.oldest(self.sent) orelse return;
        self.requeue(i);
        r.bytes_in_flight -|= self.size[i];
        self.probe = true;
    }
};

/// Reliability state of one connection.
pub const Reliable = struct {
    recv: [3]RecvSpace = [_]RecvSpace{.{}} ** 3,
    send: SendQueue = .{},
    finished: FinishedStreams = .{},
    /// Where the last datagram came from. The handshake flight goes back there.
    peer_addr: u32 = 0,
    peer_port: u16 = 0,
    /// When the handshake flight was last sent. 0 before that.
    flight_ms: i64 = 0,
    flight_tries: u8 = 0,
    /// The peer is missing the handshake flight, so the next write repeats it.
    flight_due: bool = false,
    /// HANDSHAKE_DONE was queued.
    confirmed: bool = false,
    /// Guards the packet number and this state between the thread that owns the connection and the
    /// one that runs timers. It is not held while a handler runs.
    mu: std.atomic.Mutex = .unlocked,

    pub fn reset(self: *Reliable) void {
        for (&self.recv) |*space| {
            space.len = 0;
            space.floor = 0;
            space.ack_due = false;
        }
        self.send.reset();
        self.finished = .{};
        self.peer_addr = 0;
        self.peer_port = 0;
        self.flight_ms = 0;
        self.flight_tries = 0;
        self.flight_due = false;
        self.confirmed = false;
    }

    pub fn lock(self: *Reliable) void {
        while (!self.mu.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn unlock(self: *Reliable) void {
        self.mu.unlock();
    }

    /// Monotonic milliseconds at which `onTimer` must run. `maxInt` when there is nothing to wait for.
    pub fn deadline(self: *const Reliable, r: *const quic.Recovery, handshake_done: bool) i64 {
        if (handshake_done) return self.send.deadline(r);
        if (self.flight_ms == 0 or self.flight_tries >= max_flight_tries) return never;
        return self.flight_ms + (quic.probeTimeout(r.*) << @intCast(self.flight_tries));
    }

    pub fn onTimer(self: *Reliable, r: *quic.Recovery, handshake_done: bool, now_ms: i64) void {
        if (now_ms < self.deadline(r, handshake_done)) return;
        if (handshake_done) return self.send.onTimer(r, now_ms);
        self.flight_tries += 1;
        self.flight_ms = now_ms;
        self.flight_due = true;
    }
};

/// The STREAM frame at `pos`, or null when another frame is there.
fn readStream(buf: []const u8, pos: *usize) quic.Error!?quic.StreamSlice {
    const b = buf[pos.*];
    if (b & 0xf8 != 0x08) return null;
    pos.* += 1;
    const id = try quic.readVarint(buf, pos);
    const off: u64 = if (b & 0x04 != 0) try quic.readVarint(buf, pos) else 0;
    const len: u64 = if (b & 0x02 != 0) try quic.readVarint(buf, pos) else buf.len - pos.*;
    if (len > buf.len - pos.*) return error.Packet;
    const n: usize = @intCast(len);
    defer pos.* += n;
    return .{ .id = id, .offset = off, .data = buf[pos.*..][0..n], .fin = b & 0x01 != 0 };
}

/// True when the peer expects an acknowledgement: any frame but PADDING, ACK, and CONNECTION_CLOSE.
pub fn needsAck(payload: []const u8) bool {
    var pos: usize = 0;
    while (pos < payload.len) {
        switch (payload[pos]) {
            0x00 => pos += 1,
            0x02, 0x03 => _ = quic.skipAuxFrame(payload, &pos) catch return true,
            0x1c, 0x1d => return false,
            else => return true,
        }
    }
    return false;
}

test "received packet numbers merge, reject a copy, and encode as ACK ranges" {
    var space = RecvSpace{};
    for ([_]u64{ 0, 1, 5, 3, 4, 9 }) |pn| try std.testing.expect(space.add(pn));
    try std.testing.expect(!space.add(4));
    try std.testing.expectEqual(@as(u8, 3), space.len);
    var buf: [max_ack_len]u8 = undefined;
    const n = space.writeAck(&buf);
    // Largest 9, then 3 to 5, then 0 to 1.
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 9, 0, 2, 0, 2, 2, 0, 1 }, buf[0..n]);
    try std.testing.expect(space.add(2));
    try std.testing.expectEqual(@as(u8, 2), space.len);

    var gaps = RecvSpace{};
    for (0..100) |i| try std.testing.expect(gaps.add(i * 2));
    try std.testing.expectEqual(@as(?u64, 198), gaps.largest());
    try std.testing.expect(gaps.contains(0));
    try std.testing.expect(!gaps.contains(197));
}

test "received packet numbers agree with a plain set" {
    var prng = std.Random.DefaultPrng.init(59);
    const random = prng.random();
    for (0..200) |_| {
        var space = RecvSpace{};
        var model = [_]bool{false} ** 48;
        for (0..80) |_| {
            const pn = random.uintLessThan(u64, model.len);
            try std.testing.expectEqual(!model[@intCast(pn)], space.add(pn));
            model[@intCast(pn)] = true;
            for (model, 0..) |have, i| try std.testing.expectEqual(have, space.contains(i));
        }
    }
}

test "a finished stream stays finished after the window moves" {
    var done = FinishedStreams{};
    done.add(0);
    done.add(8);
    try std.testing.expect(done.contains(0) and done.contains(8) and !done.contains(4));
    done.add(4 * 1026);
    // Index 1 fell out of the window, so it counts as finished.
    try std.testing.expect(done.contains(4) and done.contains(8) and done.contains(4 * 1026));
    try std.testing.expect(!done.contains(4 * 5) and !done.contains(4 * 1025));
    done.add(4 * 90_000);
    try std.testing.expect(!done.contains(4 * 89_999) and done.contains(4 * 1026));
}

test "a long STREAM frame is split into packets that rebuild it" {
    var q = SendQueue{};
    var data: [5000]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i *% 31);
    var frames: [6000]u8 = undefined;
    var n = try quic.writeStream(&frames, 3, 0, "ctl", false);
    n += try quic.writeStream(frames[n..], 4, 0, &data, true);
    try std.testing.expect(q.push(frames[0..n]));

    var got: [5000]u8 = undefined;
    var total: usize = 0;
    var fins: usize = 0;
    for (0..@popCount(q.queued)) |i| {
        const payload = q.bytes[i][0..q.len[i]];
        var pos: usize = 0;
        while (pos < payload.len) {
            const s = (try readStream(payload, &pos)).?;
            if (s.id != 4) continue;
            @memcpy(got[@intCast(s.offset)..][0..s.data.len], s.data);
            total += s.data.len;
            if (s.fin) {
                fins += 1;
                try std.testing.expectEqual(@as(u64, 5000), s.offset + s.data.len);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 5000), total);
    try std.testing.expectEqual(@as(usize, 1), fins);
    try std.testing.expectEqualSlices(u8, &data, &got);
}

test "a full queue takes nothing" {
    var q = SendQueue{};
    var frames: [1100]u8 = undefined;
    const n = try quic.writeStream(&frames, 0, 0, &([_]u8{1} ** 1000), false);
    for (0..max_chunks) |_| try std.testing.expect(q.push(frames[0..n]));
    try std.testing.expectEqual(@as(usize, 0), q.room());
    try std.testing.expect(!q.push(frames[0..n]));
    try std.testing.expectEqual(@as(usize, max_chunks), @popCount(q.queued));
}

test "a gap of three packets and a probe timeout both resend, and one loss shrinks the window once" {
    var q = SendQueue{};
    var r = quic.Recovery{};
    var frame: [16]u8 = undefined;
    const n = try quic.writeStream(&frame, 0, 0, "x", true);
    for (0..5) |pn| {
        try std.testing.expect(q.push(frame[0..n]));
        q.markSent(&r, q.next(&r).?, pn, 1200, 10);
    }
    // Packets 3 and 4 arrived. 0 and 1 are three behind; 2 waits for its timer.
    q.onAcks(&r, &.{ 0x02, 4, 0, 0, 1 }, 5, 30);
    try std.testing.expectEqual(@as(usize, 2), @popCount(q.queued));
    try std.testing.expectEqual(@as(usize, 1), @popCount(q.sent));
    try std.testing.expectEqual(@as(i64, 20), r.smoothed_rtt_ms);
    const shrunk = r.cwnd;
    try std.testing.expect(shrunk < 12000);
    try std.testing.expectEqual(@as(i64, 32), r.loss_time_ms);
    q.onTimer(&r, 32);
    try std.testing.expectEqual(@as(usize, 3), @popCount(q.queued));
    try std.testing.expectEqual(shrunk, r.cwnd);
    try std.testing.expectEqual(@as(u64, 0), r.bytes_in_flight);

    for (5..8) |pn| q.markSent(&r, q.next(&r).?, pn, 1200, 40);
    const due = q.deadline(&r);
    q.onTimer(&r, due - 1);
    try std.testing.expectEqual(@as(usize, 0), @popCount(q.queued));
    q.onTimer(&r, due);
    try std.testing.expectEqual(@as(usize, 1), @popCount(q.queued));
    try std.testing.expect(q.deadline(&r) > due);

    // A number that was never sent is not an acknowledgement.
    q.onAcks(&r, &.{ 0x02, 60, 0, 0, 60 }, 8, 50);
    try std.testing.expectEqual(@as(usize, 2), @popCount(q.sent));
}

test "a peer that never answers stops costing packets" {
    var q = SendQueue{};
    var r = quic.Recovery{};
    try std.testing.expect(q.push(&.{0x1e}));
    var now: i64 = 1;
    var sent: u64 = 0;
    while (sent < 100) : (sent += 1) {
        q.markSent(&r, q.next(&r) orelse break, sent, 40, now);
        now = q.deadline(&r);
        q.onTimer(&r, now);
    }
    try std.testing.expectEqual(@as(u64, max_probes + 1), sent);
    try std.testing.expectEqual(@as(usize, max_chunks), q.room());
}

test "the congestion window holds packets back and an acknowledgement releases them" {
    var q = SendQueue{};
    var r = quic.Recovery{ .cwnd = 2400 };
    for (0..3) |_| try std.testing.expect(q.push(&.{0x01}));
    q.markSent(&r, q.next(&r).?, 0, 1200, 1);
    q.markSent(&r, q.next(&r).?, 1, 1200, 1);
    try std.testing.expect(q.next(&r) == null);
    q.onAcks(&r, &.{ 0x02, 0, 0, 0, 0 }, 2, 2);
    try std.testing.expect(q.next(&r) != null);
}
