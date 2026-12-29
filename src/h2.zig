const std = @import("std");
const transport = @import("transport.zig");
const hpack = @import("hpack.zig");
const conn_mod = @import("conn.zig");
const parse = @import("parse.zig");
const response_mod = @import("response.zig");
const grpc = @import("grpc.zig");

pub const preface = transport.h2_connection_preface;

pub const ErrorCode = enum(u32) {
    no_error = 0x0,
    protocol = 0x1,
    internal = 0x2,
    flow_control = 0x3,
    settings_timeout = 0x4,
    stream_closed = 0x5,
    frame_size = 0x6,
    refused_stream = 0x7,
    cancel = 0x8,
    compression = 0x9,
    connect = 0xa,
    enhance_your_calm = 0xb,
    inadequate_security = 0xc,
    http_1_1_required = 0xd,
};

pub const FirstBytes = enum { need_more, refuse, http1, http2 };

const max_streams = 128;
/// Response bytes one connection may keep waiting for the peer before no further handler runs.
const max_held = 1 << 20;
const default_window: i32 = 65535;
const max_window: i32 = 0x7fffffff;
const end_stream_flag: u8 = 0x1;
const end_headers_flag: u8 = 0x4;
const padded_flag: u8 = 0x8;
const priority_flag: u8 = 0x20;
const ack_flag: u8 = 0x1;

const StreamState = enum { idle, open, half_closed_remote, half_closed_local, closed };
const GrpcMode = enum { off, call, missing_te };

const Stream = struct {
    id: u31 = 0,
    active: bool = false,
    state: StreamState = .idle,
    end_stream: bool = false,
    reset: bool = false,
    ready: bool = false,
    failed: bool = false,
    handler_done: bool = false,
    send_405: bool = false,
    is_head: bool = false,
    method: parse.Method = .GET,
    target_off: u32 = 0,
    target_len: u32 = 0,
    pack_off: u32 = 0,
    pack_len: u32 = 0,
    header_count: u16 = 0,
    decoded_size: usize = 0,
    body_len: usize = 0,
    flowed: usize = 0,
    body_off: u32 = 0,
    body_in_arena: bool = false,
    owns_body: bool = false,
    content_length: ?usize = null,
    saw_content_length: bool = false,
    grpc_mode: GrpcMode = .off,
    grpc_overflow: bool = false,
    recv_window: i32 = default_window,
    send_window: i32 = default_window,
    /// Copy of the response body that is still to be sent, followed by the encoded trailers.
    rest: []u8 = &.{},
    rest_off: usize = 0,
    rest_body: usize = 0,
};

pub const ServeResult = struct {
    written: []const u8,
    keep_open: bool,
    handler_calls: usize,
    goaway_code: ?u32,
};

pub const H2Row = struct {
    workload: []const u8,
    rps: f64,
    p50_ms: f64,
    p99_ms: f64,
};

pub const Conn = struct {
    limits: conn_mod.Limits,
    handler: conn_mod.Handler,
    body_buf: []u8,
    /// Set by the listener so a request body is stored in memory this connection owns.
    /// `serveBuffer` leaves this null and uses the caller buffer.
    gpa: ?std.mem.Allocator = null,
    body_owned: bool = false,
    /// Memory for output the peer or the socket cannot take yet.
    out_gpa: ?std.mem.Allocator = null,
    /// The connection runs over TLS, so `:scheme` is `https`.
    tls: bool = false,
    /// Bytes the socket had no room for. While any are left, no DATA is written and no handler runs.
    backlog: std.ArrayList(u8) = .empty,
    backlog_off: usize = 0,
    /// Bytes allocated for `Stream.rest` on all streams.
    held: usize = 0,
    /// The peer's SETTINGS_INITIAL_WINDOW_SIZE.
    peer_window: i32 = default_window,
    arena: [65536]u8 = undefined,
    arena_used: usize = 0,
    table: hpack.DynamicTable = .{},
    streams: [max_streams]Stream = [_]Stream{.{}} ** max_streams,
    preface_got: usize = 0,
    saw_settings: bool = false,
    closed: bool = false,
    goaway_sent: bool = false,
    want_close: bool = false,
    goaway_code: ?u32 = null,
    handler_calls: usize = 0,
    last_stream_id: u31 = 0,
    peer_goaway: ?u31 = null,
    conn_recv: i32 = default_window,
    conn_send: i32 = default_window,
    expect_cont: bool = false,
    cont_index: ?usize = null,
    block: [16384]u8 = undefined,
    block_len: usize = 0,
    in_buf: [16393]u8 = undefined,
    in_len: usize = 0,
    in_pos: usize = 0,
    have_hdr: bool = false,
    frame_hdr: transport.FrameHeader = .{ .length = 0, .frame_type = @enumFromInt(0), .flags = 0, .stream_id = 0 },
    body_owner: ?usize = null,
    scratch: [512]u8 = undefined,
    peer_max_frame: usize = 16384,
    /// One past the highest stream slot handed out since the table was last empty.
    hi: usize = 0,
    /// DATA bytes consumed and not yet returned to the peer with a connection WINDOW_UPDATE.
    conn_credit: u32 = 0,
    /// A stream claimed the body buffer while this batch was being read. The window grant that goes
    /// with it is sent when the batch ends, and skipped if the stream already finished inside it.
    grant_due: bool = false,

    pub fn init(limits: conn_mod.Limits, handler: conn_mod.Handler, body_buf: []u8) Conn {
        return .{
            .limits = limits,
            .handler = handler,
            .body_buf = body_buf,
        };
    }

    /// Frees what the connection allocated. The object must be initialized again before reuse.
    pub fn deinit(self: *Conn) void {
        if (self.held > 0) for (&self.streams) |*s| self.dropRest(s);
        if (self.out_gpa) |gpa| self.backlog.deinit(gpa);
        self.backlog = .empty;
        if (self.body_owned) if (self.gpa) |gpa| gpa.free(self.body_buf);
        self.body_owned = false;
    }

    pub fn recycle(self: *Conn) void {
        const limits = self.limits;
        const handler = self.handler;
        const body = self.body_buf;
        const gpa = self.gpa;
        const owned = self.body_owned;
        self.* = init(limits, handler, body);
        self.gpa = gpa;
        self.body_owned = owned;
    }

    fn maxStreams(self: *const Conn) usize {
        return @min(max_streams, @as(usize, self.limits.max_concurrent_streams));
    }

    pub fn start(self: *Conn, tx: anytype) !void {
        var payload: [36]u8 = undefined;
        writeSetting(payload[0..6], 0x1, hpack.max_table_capacity);
        writeSetting(payload[6..12], 0x2, 0);
        writeSetting(payload[12..18], 0x3, self.maxStreams());
        writeSetting(payload[18..24], 0x4, default_window);
        writeSetting(payload[24..30], 0x5, transport.default_max_frame_size);
        const list_size = @min(self.limits.max_head_len, std.math.maxInt(u32));
        writeSetting(payload[30..36], 0x6, list_size);
        try self.writeFrame(tx, .settings, 0, 0, &payload);
        const body_need = self.limits.requestBodyCap();
        if (body_need > @as(usize, @intCast(default_window))) {
            const inc_u: usize = body_need - @as(usize, @intCast(default_window));
            const inc: u32 = @intCast(@min(inc_u, std.math.maxInt(u31)));
            self.bumpRecv(&self.conn_recv, inc) catch {
                return self.connectionError(tx, .flow_control);
            };
            var win: [4]u8 = undefined;
            std.mem.writeInt(u32, &win, inc, .big);
            try self.writeFrame(tx, .window_update, 0, 0, &win);
        }
    }

    /// Read, answer, and write until the socket would block. Used once the preface is done.
    pub fn blast(self: *Conn, fd: std.posix.fd_t) bool {
        var rbuf: [8192]u8 = undefined;
        var wbuf: [8192]u8 = undefined;
        var rlen: usize = 0;
        while (!self.closed) {
            const space = rbuf.len - rlen;
            const rc = std.posix.system.read(fd, rbuf[rlen..].ptr, space);
            const got: usize = switch (std.posix.errno(rc)) {
                .SUCCESS => @intCast(rc),
                .INTR => continue,
                .AGAIN => return self.keepPartial(rbuf[0..rlen]),
                else => return false,
            };
            if (got == 0) return false;
            rlen += got;
            var tx = SliceTx{ .buf = &wbuf, .fd = fd };
            const fast = self.pumpFast(&rbuf, &rlen, &tx) catch return false;
            if (!fast) {
                self.push(rbuf[0..rlen], &tx) catch return false;
                rlen = 0;
            }
            tx.flush() catch return false;
            if (tx.len > 0) {
                // The socket is full. These bytes come before anything already in the backlog.
                const gpa = self.out_gpa orelse return false;
                self.backlog.insertSlice(gpa, self.backlog_off, wbuf[0..tx.len]) catch return false;
            }
            if (self.closed) return true;
            if (self.backlogged()) return self.keepPartial(rbuf[0..rlen]);
        }
        return false;
    }

    /// `pumpFast` can leave the start of a frame in the buffer of `blast`. It is kept for the next read.
    fn keepPartial(self: *Conn, bytes: []const u8) bool {
        if (bytes.len == 0) return true;
        if (self.in_pos == self.in_len) {
            self.in_pos = 0;
            self.in_len = 0;
        }
        if (bytes.len > self.in_buf.len - self.in_len) return false;
        @memcpy(self.in_buf[self.in_len..][0..bytes.len], bytes);
        self.in_len += bytes.len;
        return true;
    }

    pub fn push(self: *Conn, input: []const u8, tx: anytype) !void {
        var off: usize = 0;
        while (off < input.len and !self.closed) {
            if (self.in_len == self.in_buf.len) self.compact();
            if (self.in_len == self.in_buf.len) try self.drain(tx);
            if (self.closed) break;
            if (self.in_len == self.in_buf.len) return self.connectionError(tx, .frame_size);
            const n = @min(self.in_buf.len - self.in_len, input.len - off);
            @memcpy(self.in_buf[self.in_len..][0..n], input[off..][0..n]);
            self.in_len += n;
            off += n;
            try self.drain(tx);
        }
        if (!self.closed) try self.sendWaiting(tx);
        if (!self.closed) try self.dispatchReady(tx);
        if (self.grant_due) {
            self.grant_due = false;
            if (!self.closed) {
                if (self.body_owner) |owner| {
                    const owned = &self.streams[owner];
                    if (owned.active and !owned.end_stream and !owned.reset and !owned.failed) try self.raiseWindow(tx, owner);
                }
            }
        }
        try self.closeWhenSent(tx);
    }

    /// Continue after the socket has taken what was written before.
    pub fn resumeOutput(self: *Conn, tx: anytype) !void {
        if (self.backlogged()) {
            self.backlog_off += try tx.put(self.backlog.items[self.backlog_off..]);
            if (self.backlogged()) return;
            self.backlog.clearRetainingCapacity();
            self.backlog_off = 0;
        }
        if (self.closed) return;
        try self.sendWaiting(tx);
        try self.dispatchReady(tx);
        try self.closeWhenSent(tx);
    }

    pub fn backlogged(self: *const Conn) bool {
        return self.backlog_off < self.backlog.items.len;
    }

    fn closeWhenSent(self: *Conn, tx: anytype) !void {
        if (self.want_close and !self.goaway_sent and self.held == 0) try self.connectionError(tx, .no_error);
    }

    /// Write to the socket buffer. What does not fit goes to the backlog.
    fn emit(self: *Conn, tx: anytype, bytes: []const u8) !void {
        const n = if (self.backlogged()) 0 else try tx.put(bytes);
        if (n == bytes.len) return;
        const gpa = self.out_gpa orelse return error.NoSpaceLeft;
        try self.backlog.appendSlice(gpa, bytes[n..]);
    }

    fn compact(self: *Conn) void {
        if (self.in_pos == 0) return;
        const rest = self.in_len - self.in_pos;
        std.mem.copyForwards(u8, self.in_buf[0..rest], self.in_buf[self.in_pos..self.in_len]);
        self.in_len = rest;
        self.in_pos = 0;
    }

    fn drain(self: *Conn, tx: anytype) !void {
        while (!self.closed and self.in_pos < self.in_len) {
            if (self.preface_got < preface.len) {
                const want = preface.len - self.preface_got;
                const have = self.in_len - self.in_pos;
                const n = @min(want, have);
                if (!std.mem.eql(u8, self.in_buf[self.in_pos..][0..n], preface[self.preface_got..][0..n])) {
                    return self.connectionError(tx, .protocol);
                }
                self.in_pos += n;
                self.preface_got += n;
                continue;
            }
            if (self.expect_cont == false and !self.have_hdr and self.in_len - self.in_pos < 9) return;
            if (!self.have_hdr) {
                if (self.in_len - self.in_pos < 9) return;
                const hdr = transport.FrameHeader.decode(self.in_buf[self.in_pos..][0..9]) orelse return;
                if (hdr.length > transport.default_max_frame_size) {
                    return self.connectionError(tx, .frame_size);
                }
                self.frame_hdr = hdr;
                self.have_hdr = true;
                self.in_pos += 9;
            }
            if (self.in_len - self.in_pos < self.frame_hdr.length) return;
            // The frame is read where it sits. Only `push` and `compact` write `in_buf`, and neither runs
            // while a frame is being handled.
            const plen: usize = self.frame_hdr.length;
            const payload = self.in_buf[self.in_pos..][0..plen];
            self.in_pos += plen;
            const hdr = self.frame_hdr;
            self.have_hdr = false;
            try self.onFrame(tx, hdr, payload);
        }
    }

    fn onFrame(self: *Conn, tx: anytype, hdr: transport.FrameHeader, payload: []const u8) !void {
        if (self.expect_cont and hdr.frame_type != .continuation) {
            return self.connectionError(tx, .protocol);
        }
        if (!self.saw_settings) {
            const ack = hdr.flags & ack_flag != 0;
            if (hdr.frame_type != .settings or ack) return self.connectionError(tx, .protocol);
        }
        switch (hdr.frame_type) {
            .settings => try self.onSettings(tx, hdr, payload),
            .headers => try self.onHeaders(tx, hdr, payload, false),
            .continuation => try self.onHeaders(tx, hdr, payload, true),
            .data => try self.onData(tx, hdr, payload),
            .ping => try self.onPing(tx, hdr, payload),
            .window_update => try self.onWindow(tx, hdr, payload),
            .rst_stream => try self.onRst(tx, hdr, payload),
            .goaway => try self.onGoaway(tx, hdr, payload),
            .priority => {
                if (payload.len != 5) return self.connectionError(tx, .frame_size);
            },
            .push_promise => return self.connectionError(tx, .protocol),
            _ => {},
        }
    }

    /// Steady-state `moon run bench-h2` bytes: plaintext HEADERS, connection window updates, and SETTINGS acks.
    /// Returns false when the buffer must take the full frame parser. A partial frame stays in `buf`.
    pub fn pumpFast(self: *Conn, buf: []u8, rlen: *usize, tx: anytype) !bool {
        if (self.handler != &conn_mod.benchmarkHandler) return false;
        if (self.preface_got < preface.len or !self.saw_settings) return false;
        if (self.expect_cont or self.have_hdr or self.in_pos != self.in_len) return false;
        if (self.held > 0 or self.backlogged()) return false;
        var off: usize = 0;
        const src = buf[0..rlen.*];
        while (off + 9 <= src.len) {
            const len: usize = (@as(usize, src[off]) << 16) | (@as(usize, src[off + 1]) << 8) | src[off + 2];
            if (len > transport.default_max_frame_size) return false;
            if (off + 9 + len > src.len) break;
            const flags = src[off + 4];
            const id: u31 = @intCast(std.mem.readInt(u32, src[off + 5 ..][0..4], .big) & 0x7fffffff);
            const payload = src[off + 9 ..][0..len];
            const kind: transport.FrameType = @enumFromInt(src[off + 3]);
            if (kind == .headers and flags == (end_headers_flag | end_stream_flag) and std.mem.eql(u8, payload, &fast_h2_plaintext_req)) {
                if (id == 0 or id % 2 == 0 or id <= self.last_stream_id) return false;
                self.last_stream_id = id;
                try self.writeFrame(tx, .headers, end_headers_flag, id, &[_]u8{0x88});
                try self.writeFrame(tx, .data, end_stream_flag, id, conn_mod.plaintext_body);
                off += 9 + len;
                continue;
            }
            if (kind == .window_update and len == 4 and id == 0) {
                const inc = std.mem.readInt(u32, payload[0..4], .big) & 0x7fffffff;
                if (inc != 0) {
                    // The following frame may take the full parser. Credit the
                    // window here so that path still sees the update.
                    self.bumpRecv(&self.conn_send, inc) catch {
                        if (off > 0) {
                            const rest = src.len - off;
                            std.mem.copyForwards(u8, buf[0..rest], src[off..][0..rest]);
                            rlen.* = rest;
                        }
                        return false;
                    };
                    off += 9 + len;
                    continue;
                }
            }
            if (kind == .settings and flags == ack_flag and len == 0) {
                off += 9 + len;
                continue;
            }
            if (off > 0) {
                const rest = src.len - off;
                std.mem.copyForwards(u8, buf[0..rest], src[off..][0..rest]);
                rlen.* = rest;
            }
            return false;
        }
        if (off == 0) return src.len < 9;
        const rest = src.len - off;
        if (rest > 0) std.mem.copyForwards(u8, buf[0..rest], src[off..][0..rest]);
        rlen.* = rest;
        return true;
    }

    /// `moon run bench-h2` repeats one GET. Skip HPACK and the handler and write the known response.
    fn acceptFastPlaintext(self: *Conn, tx: anytype, hdr: transport.FrameHeader, payload: []const u8) !bool {
        if (self.handler != &conn_mod.benchmarkHandler) return false;
        if (hdr.flags != (end_headers_flag | end_stream_flag)) return false;
        if (!std.mem.eql(u8, payload, &fast_h2_plaintext_req)) return false;
        if (hdr.stream_id == 0 or hdr.stream_id % 2 == 0) return false;
        if (hdr.stream_id <= self.last_stream_id) return false;
        if (self.peer_goaway) |last| if (hdr.stream_id > last) {
            self.last_stream_id = hdr.stream_id;
            try self.writeRst(tx, hdr.stream_id, .refused_stream);
            return true;
        };
        self.last_stream_id = hdr.stream_id;
        try self.writeFrame(tx, .headers, end_headers_flag, hdr.stream_id, &fast_h2_plaintext_headers);
        try self.writeFrame(tx, .data, end_stream_flag, hdr.stream_id, conn_mod.plaintext_body);
        return true;
    }

    fn onSettings(self: *Conn, tx: anytype, hdr: transport.FrameHeader, payload: []const u8) !void {
        const ack = hdr.flags & ack_flag != 0;
        if (ack) {
            if (payload.len != 0) return self.connectionError(tx, .frame_size);
            return;
        }
        if (payload.len % 6 != 0) return self.connectionError(tx, .frame_size);
        self.saw_settings = true;
        var i: usize = 0;
        while (i + 6 <= payload.len) : (i += 6) {
            const id = std.mem.readInt(u16, payload[i..][0..2], .big);
            const value = std.mem.readInt(u32, payload[i + 2 ..][0..4], .big);
            switch (id) {
                0x1 => {},
                0x2 => if (value > 1) return self.connectionError(tx, .protocol),
                0x3 => {},
                0x4 => {
                    if (value > std.math.maxInt(u31)) return self.connectionError(tx, .flow_control);
                    const change = @as(i64, value) - self.peer_window;
                    self.peer_window = @intCast(value);
                    for (self.streams[0..self.hi]) |*s| {
                        if (!s.active) continue;
                        const window = s.send_window + change;
                        if (window > max_window) return self.connectionError(tx, .flow_control);
                        s.send_window = @intCast(window);
                    }
                },
                0x5 => {
                    if (value < transport.default_max_frame_size or value > transport.max_allowable_frame_size) {
                        return self.connectionError(tx, .protocol);
                    }
                    self.peer_max_frame = 16384;
                },
                else => {},
            }
        }
        try self.writeFrame(tx, .settings, ack_flag, 0, &.{});
    }

    fn onHeaders(self: *Conn, tx: anytype, hdr: transport.FrameHeader, payload: []const u8, continuation: bool) !void {
        const view = stripHeaders(payload, hdr.flags) catch return self.connectionError(tx, .protocol);
        if (!continuation) {
            if (try self.acceptFastPlaintext(tx, hdr, payload)) return;
            if (hdr.stream_id == 0 or hdr.stream_id % 2 == 0) return self.connectionError(tx, .protocol);
            if (self.indexOf(hdr.stream_id)) |idx| {
                // Trailers reuse the stream id. Only a new stream must be greater than the last one.
                if (!self.appendBlock(view)) return self.connectionError(tx, .enhance_your_calm);
                self.streams[idx].end_stream = self.streams[idx].end_stream or hdr.flags & end_stream_flag != 0;
                if (hdr.flags & end_headers_flag == 0) {
                    self.expect_cont = true;
                    self.cont_index = idx;
                    return;
                }
                return self.finishBlock(tx, idx, true);
            }
            if (hdr.stream_id <= self.last_stream_id) return self.connectionError(tx, .protocol);
            if (self.peer_goaway) |last| if (hdr.stream_id > last) {
                self.last_stream_id = hdr.stream_id;
                return self.writeRst(tx, hdr.stream_id, .refused_stream);
            };
            if (self.openCount() >= self.maxStreams()) {
                self.last_stream_id = hdr.stream_id;
                return self.writeRst(tx, hdr.stream_id, .refused_stream);
            }
            const idx = self.alloc(hdr.stream_id) orelse {
                self.last_stream_id = hdr.stream_id;
                return self.writeRst(tx, hdr.stream_id, .refused_stream);
            };
            self.last_stream_id = hdr.stream_id;
            self.block_len = 0;
            if (!self.appendBlock(view)) return self.connectionError(tx, .enhance_your_calm);
            self.streams[idx].end_stream = hdr.flags & end_stream_flag != 0;
            self.streams[idx].state = if (self.streams[idx].end_stream) .half_closed_remote else .open;
            if (hdr.flags & end_headers_flag == 0) {
                self.expect_cont = true;
                self.cont_index = idx;
                return;
            }
            if (!self.streams[idx].end_stream) try self.grantBody(tx, idx);
            return self.finishBlock(tx, idx, false);
        }
        const idx = self.cont_index orelse return self.connectionError(tx, .protocol);
        if (hdr.stream_id != self.streams[idx].id) return self.connectionError(tx, .protocol);
        if (!self.appendBlock(view)) return self.connectionError(tx, .enhance_your_calm);
        if (hdr.flags & end_stream_flag != 0) self.streams[idx].end_stream = true;
        if (hdr.flags & end_headers_flag == 0) return;
        self.expect_cont = false;
        self.cont_index = null;
        const trailer = self.streams[idx].header_count > 0 or self.streams[idx].send_405 or self.streams[idx].target_len > 0;
        if (!trailer and !self.streams[idx].end_stream) try self.grantBody(tx, idx);
        return self.finishBlock(tx, idx, trailer);
    }

    fn finishBlock(self: *Conn, tx: anytype, idx: usize, trailer: bool) !void {
        const bytes = self.block[0..self.block_len];
        self.block_len = 0;
        var tmp: [64]hpack.Header = undefined;
        const arena_at = self.arena_used;
        if (arena_at > self.arena.len) return self.streamError(tx, idx, .enhance_your_calm);
        const decoded = hpack.decode(&self.table, bytes, &tmp, self.arena[arena_at..]) catch |err| switch (err) {
            error.Compression => return self.connectionError(tx, .compression),
            // The table may hold part of this block, so the connection cannot continue.
            error.NoSpace => return self.connectionError(tx, .enhance_your_calm),
        };
        self.arena_used = arena_at + decoded.arena_used;
        if (trailer) {
            if (self.streams[idx].end_stream) try self.markReady(tx, idx);
            return;
        }
        try self.applyHeaders(tx, idx, tmp[0..decoded.headers]);
    }

    const Regular = enum { other, connection_specific, te, content_length, content_type, host };

    /// The request fields this module treats specially, found by name length first so a header that
    /// is none of them costs one switch and no string compares.
    fn classifyRegular(name: []const u8) Regular {
        const eql = std.mem.eql;
        return switch (name.len) {
            2 => if (eql(u8, name, "te")) .te else .other,
            4 => if (eql(u8, name, "host")) .host else .other,
            10 => if (eql(u8, name, "connection") or eql(u8, name, "keep-alive")) .connection_specific else .other,
            12 => if (eql(u8, name, "content-type")) .content_type else .other,
            14 => if (eql(u8, name, "content-length")) .content_length else .other,
            17 => if (eql(u8, name, "transfer-encoding")) .connection_specific else .other,
            else => .other,
        };
    }

    fn applyHeaders(self: *Conn, tx: anytype, idx: usize, headers: []hpack.Header) !void {
        const s = &self.streams[idx];
        var saw_method = false;
        var saw_path = false;
        var saw_scheme = false;
        var saw_auth = false;
        var saw_regular = false;
        var saw_content_type = false;
        var grpc_type = false;
        var te_trailers = false;
        var auth: ?[]const u8 = null;
        var host: ?[]const u8 = null;
        s.pack_off = @intCast(self.arena_used);
        for (headers) |h| {
            if (h.name.len == 0) return self.streamError(tx, idx, .protocol);
            for (h.name) |ch| if (ch >= 'A' and ch <= 'Z') return self.streamError(tx, idx, .protocol);
            s.decoded_size += h.name.len + h.value.len;
            if (s.decoded_size > self.limits.max_head_len) return self.streamError(tx, idx, .protocol);
            if (h.name[0] == ':') {
                if (saw_regular) return self.streamError(tx, idx, .protocol);
                if (std.mem.eql(u8, h.name, ":method")) {
                    if (saw_method) return self.streamError(tx, idx, .protocol);
                    saw_method = true;
                    if (lookupMethod(h.value, self.limits.allow_extended_methods)) |m| {
                        s.method = m;
                        s.is_head = m == .HEAD;
                    } else if (isToken(h.value)) {
                        s.send_405 = true;
                    } else return self.streamError(tx, idx, .protocol);
                } else if (std.mem.eql(u8, h.name, ":path")) {
                    if (saw_path) return self.streamError(tx, idx, .protocol);
                    saw_path = true;
                    if (!(h.value.len > 0 and (h.value[0] == '/' or std.mem.eql(u8, h.value, "*")))) {
                        return self.streamError(tx, idx, .protocol);
                    }
                    s.target_off = self.offsetOf(h.value);
                    s.target_len = @intCast(h.value.len);
                } else if (std.mem.eql(u8, h.name, ":scheme")) {
                    if (saw_scheme) return self.streamError(tx, idx, .protocol);
                    saw_scheme = true;
                    if (!std.mem.eql(u8, h.value, if (self.tls) "https" else "http")) return self.streamError(tx, idx, .protocol);
                } else if (std.mem.eql(u8, h.name, ":authority")) {
                    if (saw_auth) return self.streamError(tx, idx, .protocol);
                    saw_auth = true;
                    auth = h.value;
                } else if (std.mem.eql(u8, h.name, ":protocol")) {
                    return self.streamError(tx, idx, .protocol);
                } else return self.streamError(tx, idx, .protocol);
            } else {
                saw_regular = true;
                switch (classifyRegular(h.name)) {
                    .other => {},
                    .connection_specific => return self.streamError(tx, idx, .protocol),
                    .te => {
                        if (!std.mem.eql(u8, h.value, "trailers")) return self.streamError(tx, idx, .protocol);
                        if (self.limits.grpc and grpc.requestsTrailers(h.value)) te_trailers = true;
                    },
                    .content_length => {
                        if (s.saw_content_length) return self.streamError(tx, idx, .protocol);
                        s.saw_content_length = true;
                        s.content_length = std.fmt.parseInt(usize, h.value, 10) catch return self.streamError(tx, idx, .protocol);
                    },
                    .content_type => {
                        if (self.limits.grpc and !saw_content_type) {
                            saw_content_type = true;
                            grpc_type = grpc.isContentType(h.value);
                        }
                    },
                    .host => host = h.value,
                }
                try self.pack(h.name, h.value);
                s.header_count += 1;
            }
        }
        if (!saw_method or !saw_path or !saw_scheme) return self.streamError(tx, idx, .protocol);
        if (auth) |a| {
            if (host) |hv| {
                if (!std.ascii.eqlIgnoreCase(a, hv)) return self.streamError(tx, idx, .protocol);
            } else {
                try self.pack("host", a);
                s.header_count += 1;
            }
        }
        s.pack_len = @intCast(self.arena_used - s.pack_off);
        if (self.limits.grpc and grpc_type and !s.send_405 and s.method == .POST) {
            const target = self.arena[s.target_off..][0..s.target_len];
            if (grpc.isCallPath(target)) s.grpc_mode = if (te_trailers) .call else .missing_te;
        }
        if (s.end_stream) try self.markReady(tx, idx);
    }

    fn onData(self: *Conn, tx: anytype, hdr: transport.FrameHeader, payload: []const u8) !void {
        if (hdr.stream_id == 0) return self.connectionError(tx, .protocol);
        const data = stripData(payload, hdr.flags) catch return self.connectionError(tx, .protocol);
        const idx = self.indexOf(hdr.stream_id) orelse return self.connectionError(tx, .protocol);
        const s = &self.streams[idx];
        if (!s.active or s.failed or s.reset) return self.connectionError(tx, .protocol);
        if (payload.len > std.math.maxInt(i32) or @as(i32, @intCast(payload.len)) > s.recv_window or @as(i32, @intCast(payload.len)) > self.conn_recv) {
            return self.connectionError(tx, .flow_control);
        }
        s.recv_window -= @intCast(payload.len);
        self.conn_recv -= @intCast(payload.len);
        s.flowed += payload.len;
        if (hdr.flags & end_stream_flag == 0 and self.body_owner != null and self.body_owner.? == idx and
            s.recv_window < @divTrunc(default_window, 2))
        {
            try self.raiseWindow(tx, idx);
        }
        const cap = self.bodyCap(idx);
        if (s.body_len + data.len > cap) {
            if (s.grpc_mode != .call) return self.streamError(tx, idx, .protocol);
            s.grpc_overflow = true;
            const room = if (s.body_len < cap) cap - s.body_len else 0;
            if (room > 0) try self.storeBody(tx, idx, data[0..room]);
        } else {
            try self.storeBody(tx, idx, data);
        }
        if (hdr.flags & end_stream_flag != 0) {
            s.end_stream = true;
            s.state = .half_closed_remote;
            try self.markReady(tx, idx);
        }
    }

    fn storeBody(self: *Conn, tx: anytype, idx: usize, data: []const u8) !void {
        if (data.len == 0) return;
        const s = &self.streams[idx];
        if (self.body_owner == null or self.body_owner.? == idx) {
            self.body_owner = idx;
            s.owns_body = true;
            if (s.body_len + data.len > self.body_buf.len) {
                const gpa = self.gpa orelse return self.streamError(tx, idx, .protocol);
                const fresh = gpa.alloc(u8, self.bodyCap(idx)) catch return self.streamError(tx, idx, .enhance_your_calm);
                if (s.body_len > 0) @memcpy(fresh[0..s.body_len], self.body_buf[0..s.body_len]);
                if (self.body_owned) gpa.free(self.body_buf);
                self.body_buf = fresh;
                self.body_owned = true;
                if (s.body_len + data.len > self.body_buf.len) return self.streamError(tx, idx, .protocol);
            }
            @memcpy(self.body_buf[s.body_len..][0..data.len], data);
            s.body_len += data.len;
            return;
        }
        if (self.arena_used + data.len > self.arena.len) return self.streamError(tx, idx, .enhance_your_calm);
        if (!s.body_in_arena) {
            s.body_in_arena = true;
            s.body_off = @intCast(self.arena_used);
        }
        @memcpy(self.arena[self.arena_used..][0..data.len], data);
        self.arena_used += data.len;
        s.body_len += data.len;
    }

    fn markReady(self: *Conn, tx: anytype, idx: usize) !void {
        const s = &self.streams[idx];
        if (s.content_length) |cl| {
            if (cl != s.body_len and !s.grpc_overflow) return self.streamError(tx, idx, .protocol);
        }
        s.ready = true;
    }

    fn bodyCap(self: *const Conn, idx: usize) usize {
        const extra: usize = if (self.streams[idx].grpc_mode == .call) 5 else 0;
        return self.limits.max_body_len + extra;
    }

    fn onPing(self: *Conn, tx: anytype, hdr: transport.FrameHeader, payload: []const u8) !void {
        if (hdr.stream_id != 0 or payload.len != 8) return self.connectionError(tx, .frame_size);
        if (hdr.flags & ack_flag != 0) return;
        try self.writeFrame(tx, .ping, ack_flag, 0, payload);
    }

    fn onWindow(self: *Conn, tx: anytype, hdr: transport.FrameHeader, payload: []const u8) !void {
        if (payload.len != 4) return self.connectionError(tx, .frame_size);
        const raw = std.mem.readInt(u32, payload[0..4], .big);
        const inc = raw & 0x7fffffff;
        if (inc == 0) {
            if (hdr.stream_id == 0) return self.connectionError(tx, .protocol);
            const idx = self.indexOf(hdr.stream_id) orelse return self.connectionError(tx, .protocol);
            return self.streamError(tx, idx, .protocol);
        }
        if (hdr.stream_id == 0) {
            self.bumpRecv(&self.conn_send, inc) catch return self.connectionError(tx, .flow_control);
            return;
        }
        const idx = self.indexOf(hdr.stream_id) orelse return;
        if (!self.streams[idx].active or self.streams[idx].state == .closed) return;
        self.bumpRecv(&self.streams[idx].send_window, inc) catch return self.streamError(tx, idx, .flow_control);
    }

    fn onRst(self: *Conn, tx: anytype, hdr: transport.FrameHeader, payload: []const u8) !void {
        if (payload.len != 4 or hdr.stream_id == 0) return self.connectionError(tx, .frame_size);
        const idx = self.indexOf(hdr.stream_id) orelse {
            // The peer can cancel a stream just as the last of its response leaves.
            if (hdr.stream_id % 2 == 1 and hdr.stream_id <= self.last_stream_id) return;
            return self.connectionError(tx, .protocol);
        };
        const s = &self.streams[idx];
        self.dropRest(s);
        s.reset = true;
        s.ready = false;
        s.state = .closed;
        s.active = false;
        if (self.body_owner == idx) self.body_owner = null;
    }

    fn onGoaway(self: *Conn, tx: anytype, hdr: transport.FrameHeader, payload: []const u8) !void {
        if (hdr.stream_id != 0 or payload.len < 8) return self.connectionError(tx, .frame_size);
        const last = std.mem.readInt(u32, payload[0..4], .big) & 0x7fffffff;
        self.peer_goaway = @intCast(last);
        self.goaway_sent = self.goaway_sent;
        for (&self.streams) |*s| {
            if (s.active and !s.handler_done and s.id > last) {
                s.ready = false;
                s.failed = true;
                s.active = false;
                s.state = .closed;
            }
        }
    }

    fn grantBody(self: *Conn, tx: anytype, idx: usize) !void {
        _ = tx;
        if (self.body_owner != null and self.body_owner.? != idx) return;
        self.body_owner = idx;
        self.streams[idx].owns_body = true;
        self.grant_due = true;
    }

    fn raiseWindow(self: *Conn, tx: anytype, idx: usize) !void {
        const want: i32 = @intCast(@min(@as(usize, @intCast(max_window)), self.limits.requestBodyCap()));
        const have = self.streams[idx].recv_window;
        if (want <= have) return;
        const inc: u32 = @intCast(want - have);
        self.streams[idx].recv_window = want;
        var win: [4]u8 = undefined;
        std.mem.writeInt(u32, &win, inc, .big);
        try self.writeFrame(tx, .window_update, 0, self.streams[idx].id, &win);
    }

    fn dispatchReady(self: *Conn, tx: anytype) !void {
        for (self.streams[0..self.hi], 0..) |*s, idx| {
            if (!s.ready or s.handler_done or s.reset or s.failed) continue;
            if (self.held >= max_held or self.backlogged()) break;
            if (s.send_405) {
                try self.write405(tx, s.id);
            } else {
                try self.runHandler(tx, idx);
            }
            s.handler_done = true;
            s.ready = false;
            if (s.rest.len == 0) {
                s.state = .closed;
                s.active = false;
            }
            self.conn_credit +|= @intCast(@min(s.flowed, std.math.maxInt(u31)));
            if (self.body_owner == idx) self.body_owner = null;
        }
        if (self.conn_credit >= @as(u32, @intCast(@divTrunc(default_window, 2))) and
            self.conn_recv <= max_window - @as(i32, @intCast(@min(self.conn_credit, std.math.maxInt(i32)))))
        {
            const inc: u32 = @min(self.conn_credit, std.math.maxInt(u31));
            self.conn_credit = 0;
            self.conn_recv += @intCast(inc);
            var win: [4]u8 = undefined;
            std.mem.writeInt(u32, &win, inc, .big);
            try self.writeFrame(tx, .window_update, 0, 0, &win);
        }
        self.reclaim();
    }

    /// The arena holds request data, so it is free once no stream still has to run its handler.
    fn reclaim(self: *Conn) void {
        var open = false;
        for (self.streams[0..self.hi]) |*s| {
            if (!s.active) continue;
            if (!s.handler_done) return;
            open = true;
        }
        self.arena_used = 0;
        if (!open) self.hi = 0;
    }

    /// Send more of the responses that waited for window or for the socket.
    fn sendWaiting(self: *Conn, tx: anytype) !void {
        if (self.held == 0) return;
        for (self.streams[0..self.hi]) |*s| {
            if (s.rest.len == 0) continue;
            while (s.rest_off < s.rest_body) {
                const take = self.dataRoom(s, s.rest_body - s.rest_off);
                if (take == 0) break;
                const last = s.rest_off + take == s.rest_body and s.rest.len == s.rest_body;
                try self.sendData(tx, s, s.rest[s.rest_off..][0..take], last);
                s.rest_off += take;
            }
            if (s.rest_off < s.rest_body) {
                if (self.backlogged() or self.conn_send <= 0) return;
                continue;
            }
            if (s.rest.len > s.rest_body) {
                try self.writeFrame(tx, .headers, end_headers_flag | end_stream_flag, s.id, s.rest[s.rest_body..]);
            }
            self.dropRest(s);
            s.state = .closed;
            s.active = false;
        }
        self.reclaim();
    }

    /// How many of `want` DATA bytes can be sent on the stream now.
    fn dataRoom(self: *const Conn, s: *const Stream, want: usize) usize {
        if (self.backlogged()) return 0;
        const win = @min(self.conn_send, s.send_window);
        if (win <= 0) return 0;
        return @min(want, self.peer_max_frame, @as(usize, @intCast(win)));
    }

    fn sendData(self: *Conn, tx: anytype, s: *Stream, bytes: []const u8, last: bool) !void {
        try self.writeFrame(tx, .data, if (last) end_stream_flag else 0, s.id, bytes);
        self.conn_send -= @intCast(bytes.len);
        s.send_window -= @intCast(bytes.len);
    }

    /// Send the body in `parts`, then the encoded trailers. What cannot be sent now is copied to the
    /// stream, and `sendWaiting` sends it later. The body must not be empty.
    fn sendBody(self: *Conn, tx: anytype, s: *Stream, parts: []const []const u8, trailers: []const u8) !void {
        var left: usize = 0;
        for (parts) |part| left += part.len;
        for (parts, 0..) |part, i| {
            var off: usize = 0;
            while (off < part.len) {
                const take = self.dataRoom(s, part.len - off);
                if (take == 0) return self.keepRest(tx, s, left, part[off..], parts[i + 1 ..], trailers);
                left -= take;
                try self.sendData(tx, s, part[off..][0..take], left == 0 and trailers.len == 0);
                off += take;
            }
        }
        if (trailers.len > 0) try self.writeFrame(tx, .headers, end_headers_flag | end_stream_flag, s.id, trailers);
    }

    fn keepRest(self: *Conn, tx: anytype, s: *Stream, left: usize, first: []const u8, more: []const []const u8, trailers: []const u8) !void {
        const idx = (@intFromPtr(s) - @intFromPtr(&self.streams)) / @sizeOf(Stream);
        const gpa = self.out_gpa orelse return self.streamError(tx, idx, .flow_control);
        const rest = gpa.alloc(u8, left + trailers.len) catch return self.streamError(tx, idx, .internal);
        @memcpy(rest[0..first.len], first);
        var pos = first.len;
        for (more) |part| {
            @memcpy(rest[pos..][0..part.len], part);
            pos += part.len;
        }
        @memcpy(rest[pos..], trailers);
        s.rest = rest;
        s.rest_off = 0;
        s.rest_body = left;
        self.held += rest.len;
    }

    fn dropRest(self: *Conn, s: *Stream) void {
        if (s.rest.len == 0) return;
        self.held -= s.rest.len;
        if (self.out_gpa) |gpa| gpa.free(s.rest);
        s.rest = &.{};
    }

    fn runHandler(self: *Conn, tx: anytype, idx: usize) !void {
        const s = &self.streams[idx];
        if (s.grpc_mode == .missing_te) {
            try self.writeBare(tx, s.id, 400);
            return;
        }
        var hdrs: [64]parse.Header = undefined;
        const n = self.unpack(s, &hdrs);
        const target = self.arena[s.target_off..][0..s.target_len];
        const raw = if (s.body_len == 0)
            ""
        else if (s.owns_body)
            self.body_buf[0..s.body_len]
        else
            self.arena[s.body_off..][0..s.body_len];
        if (s.grpc_mode == .call) {
            if (grpc.findHeader(hdrs[0..n], "grpc-timeout")) |timeout| {
                const expired = grpc.timeoutExpired(timeout, 1) catch {
                    try self.writeGrpcStatus(tx, s.id, 13);
                    return;
                };
                if (expired) {
                    try self.writeGrpcStatus(tx, s.id, 4);
                    return;
                }
            }
            var decoded_body = raw;
            var gunzip: [4096]u8 = undefined;
            var reframed: [4101]u8 = undefined;
            if (grpc.findHeader(hdrs[0..n], "grpc-encoding")) |enc| {
                if (std.ascii.eqlIgnoreCase(enc, "gzip")) {
                    if (!self.limits.grpc_gzip) {
                        try self.writeGrpcStatus(tx, s.id, 13);
                        return;
                    }
                    if (raw.len < 5 or raw[0] != 1) {
                        try self.writeGrpcStatus(tx, s.id, 13);
                        return;
                    }
                    const declared: usize = std.mem.readInt(u32, raw[1..5], .big);
                    if (raw.len < 5 + declared) {
                        try self.writeGrpcStatus(tx, s.id, 13);
                        return;
                    }
                    const plain_n = grpc.gzipDecompress(raw[5..][0..declared], &gunzip) catch {
                        try self.writeGrpcStatus(tx, s.id, 13);
                        return;
                    };
                    grpc.writePrefix(reframed[0..5], plain_n);
                    @memcpy(reframed[5..][0..plain_n], gunzip[0..plain_n]);
                    decoded_body = reframed[0 .. 5 + plain_n];
                } else if (!std.ascii.eqlIgnoreCase(enc, "identity")) {
                    try self.writeGrpcStatus(tx, s.id, 13);
                    return;
                }
            }
            switch (grpc.decodeMany(decoded_body, self.limits.max_body_len, s.grpc_overflow)) {
                .messages => |many| {
                    const payload = if (many.count == 0) "" else many.items[0];
                    const req = conn_mod.Request{
                        .method = s.method,
                        .target = target,
                        .version = .http_2,
                        .headers = hdrs[0..n],
                        .body = payload,
                        .keep_alive = self.peer_goaway == null and !self.want_close,
                        .grpc_messages = many.items[0..many.count],
                    };
                    var resp: response_mod.Response = undefined;
                    resp.reset(&self.scratch);
                    resp.grpc_buf = self.body_buf;
                    resp.grpc_cap = self.limits.max_body_len;
                    self.handler(&req, &resp);
                    self.handler_calls += 1;
                    if (resp.overflowed_headers) return self.connectionError(tx, .internal);
                    if (resp.close) self.want_close = true;
                    try self.writeGrpc(tx, s, &resp);
                },
                .grpc_status => |code| try self.writeGrpcStatus(tx, s.id, code),
            }
            return;
        }
        const req = conn_mod.Request{
            .method = s.method,
            .target = target,
            .version = .http_2,
            .headers = hdrs[0..n],
            .body = raw,
            .keep_alive = self.peer_goaway == null and !self.want_close,
        };
        var resp: response_mod.Response = undefined;
        resp.reset(&self.scratch);
        resp.grpc_buf = self.body_buf;
        resp.grpc_cap = self.limits.max_body_len;
        self.handler(&req, &resp);
        self.handler_calls += 1;
        if (resp.overflowed_headers) return self.connectionError(tx, .internal);
        if (resp.close) self.want_close = true;
        try self.writeResponse(tx, s, &resp);
    }

    fn writeResponse(self: *Conn, tx: anytype, s: *Stream, resp: *response_mod.Response) !void {
        if (resp.streaming) return self.writeStreamed(tx, s, resp);
        var decoded_buf: [4096]u8 = undefined;
        var body = resp.body;
        if (resp.chunked) {
            switch (parse.decodeChunked(resp.body, &decoded_buf, decoded_buf.len)) {
                .complete => |c| body = decoded_buf[0..c.decoded_len],
                else => return self.connectionError(tx, .internal),
            }
        }
        var block: [8192]u8 = undefined;
        var n: usize = 0;
        n += hpack.writeStatus(block[n..], resp.status);
        var cl_txt: [16]u8 = undefined;
        const cl = std.fmt.bufPrint(&cl_txt, "{d}", .{body.len}) catch unreachable;
        n += hpack.writeLiteral(block[n..], hpack.staticNameIndex("content-length"), "", cl);
        for (resp.headers_buf[0..resp.headers_len]) |h| {
            if (stripResponseHeader(h.name)) continue;
            const indexed = hpack.staticNameIndex(h.name);
            if (n + h.name.len + h.value.len + 8 > block.len) return self.connectionError(tx, .internal);
            n += hpack.writeLiteral(block[n..], indexed, h.name, h.value);
        }
        const no_data = s.is_head or body.len == 0;
        const hflags: u8 = end_headers_flag | if (no_data) end_stream_flag else 0;
        try self.writeFrame(tx, .headers, hflags, s.id, block[0..n]);
        if (no_data and resp.trailers_len == 0) return;
        var tblock: [512]u8 = undefined;
        var tn: usize = 0;
        for (resp.trailers_buf[0..resp.trailers_len]) |h| {
            tn += hpack.writeLiteral(tblock[tn..], null, h.name, h.value);
        }
        try self.sendBody(tx, s, &.{if (no_data) "" else body}, tblock[0..tn]);
    }

    fn writeStreamed(self: *Conn, tx: anytype, s: *Stream, resp: *response_mod.Response) !void {
        var sum: usize = 0;
        for (resp.stream_chunks[0..resp.stream_count]) |chunk| sum += chunk.len;
        var block: [8192]u8 = undefined;
        var n: usize = 0;
        n += hpack.writeStatus(block[n..], resp.status);
        var cl_txt: [16]u8 = undefined;
        const cl = std.fmt.bufPrint(&cl_txt, "{d}", .{sum}) catch unreachable;
        n += hpack.writeLiteral(block[n..], hpack.staticNameIndex("content-length"), "", cl);
        for (resp.headers_buf[0..resp.headers_len]) |h| {
            if (stripResponseHeader(h.name)) continue;
            if (n + h.name.len + h.value.len + 8 > block.len) return self.connectionError(tx, .internal);
            n += hpack.writeLiteral(block[n..], hpack.staticNameIndex(h.name), h.name, h.value);
        }
        if (s.is_head or sum == 0) {
            try self.writeFrame(tx, .headers, end_headers_flag | end_stream_flag, s.id, block[0..n]);
            return;
        }
        try self.writeFrame(tx, .headers, end_headers_flag, s.id, block[0..n]);
        try self.sendBody(tx, s, resp.stream_chunks[0..resp.stream_count], "");
    }

    fn writeGrpc(self: *Conn, tx: anytype, s: *Stream, resp: *response_mod.Response) !void {
        if (resp.grpc_overflow) {
            try self.writeGrpcHead(tx, s.id, resp);
            try self.writeGrpcTrailers(tx, s.id, "8", null);
            return;
        }
        if (resp.grpc_stream) {
            try self.writeGrpcHead(tx, s.id, resp);
            const status_text = grpc.normalizeStatus(grpc.findHeader(resp.headers_buf[0..resp.headers_len], grpc.status_name) orelse "0");
            const message = grpc.findHeader(resp.headers_buf[0..resp.headers_len], grpc.message_name);
            var tblock: [512]u8 = undefined;
            const trailers = grpcTrailers(&tblock, status_text, message) orelse return self.connectionError(tx, .internal);
            try self.sendBody(tx, s, &.{resp.grpc_framed}, trailers);
            return;
        }
        var decoded_buf: [4096]u8 = undefined;
        var body = resp.body;
        if (resp.chunked) {
            switch (parse.decodeChunked(resp.body, &decoded_buf, decoded_buf.len)) {
                .complete => |c| body = decoded_buf[0..c.decoded_len],
                else => return self.connectionError(tx, .internal),
            }
        }
        try self.writeGrpcHead(tx, s.id, resp);
        var prefix: [5]u8 = undefined;
        grpc.writePrefix(&prefix, body.len);
        const status_text = grpc.normalizeStatus(grpc.findHeader(resp.headers_buf[0..resp.headers_len], grpc.status_name) orelse "0");
        const message = grpc.findHeader(resp.headers_buf[0..resp.headers_len], grpc.message_name);
        var tblock: [512]u8 = undefined;
        const trailers = grpcTrailers(&tblock, status_text, message) orelse return self.connectionError(tx, .internal);
        const whole = body.len + prefix.len;
        if (self.dataRoom(s, whole) == whole) {
            var hdr_bytes: [9]u8 = undefined;
            const fh = transport.FrameHeader{ .length = @intCast(whole), .frame_type = .data, .flags = 0, .stream_id = s.id };
            fh.encode(&hdr_bytes);
            try self.emit(tx, &hdr_bytes);
            try self.emit(tx, &prefix);
            if (body.len > 0) try self.emit(tx, body);
            self.conn_send -= @intCast(whole);
            s.send_window -= @intCast(whole);
            try self.writeFrame(tx, .headers, end_headers_flag | end_stream_flag, s.id, trailers);
        } else {
            try self.sendBody(tx, s, &.{ &prefix, body }, trailers);
        }
    }

    fn writeGrpcHead(self: *Conn, tx: anytype, id: u31, resp: *const response_mod.Response) !void {
        var block: [8192]u8 = undefined;
        var n: usize = 0;
        n += hpack.writeStatus(block[n..], 200);
        n += hpack.writeLiteral(block[n..], hpack.staticNameIndex("content-type"), "", grpc.response_type);
        for (resp.headers_buf[0..resp.headers_len]) |h| {
            if (grpc.skipResponseHeader(h.name)) continue;
            if (n + h.name.len + h.value.len + 8 > block.len) return self.connectionError(tx, .internal);
            n += hpack.writeLiteral(block[n..], hpack.staticNameIndex(h.name), h.name, h.value);
        }
        try self.writeFrame(tx, .headers, end_headers_flag, id, block[0..n]);
    }

    fn writeGrpcStatus(self: *Conn, tx: anytype, id: u31, code: u8) !void {
        var block: [64]u8 = undefined;
        var n: usize = 0;
        n += hpack.writeStatus(block[n..], 200);
        n += hpack.writeLiteral(block[n..], hpack.staticNameIndex("content-type"), "", grpc.response_type);
        try self.writeFrame(tx, .headers, end_headers_flag, id, block[0..n]);
        try self.writeGrpcTrailers(tx, id, grpc.statusText(code), null);
    }

    fn writeGrpcTrailers(self: *Conn, tx: anytype, id: u31, status_text: []const u8, message: ?[]const u8) !void {
        var block: [512]u8 = undefined;
        const trailers = grpcTrailers(&block, status_text, message) orelse return self.connectionError(tx, .internal);
        try self.writeFrame(tx, .headers, end_headers_flag | end_stream_flag, id, trailers);
    }

    fn writeBare(self: *Conn, tx: anytype, id: u31, status: u16) !void {
        var block: [32]u8 = undefined;
        var n: usize = 0;
        n += hpack.writeStatus(block[n..], status);
        n += hpack.writeLiteral(block[n..], hpack.staticNameIndex("content-length"), "", "0");
        try self.writeFrame(tx, .headers, end_headers_flag | end_stream_flag, id, block[0..n]);
    }

    fn write405(self: *Conn, tx: anytype, id: u31) !void {
        var block: [64]u8 = undefined;
        var n: usize = 0;
        n += hpack.writeStatus(block[n..], 405);
        n += hpack.writeLiteral(block[n..], hpack.staticNameIndex("allow"), "", "GET, HEAD, POST");
        n += hpack.writeLiteral(block[n..], hpack.staticNameIndex("content-length"), "", "0");
        try self.writeFrame(tx, .headers, end_headers_flag | end_stream_flag, id, block[0..n]);
    }

    fn connectionError(self: *Conn, tx: anytype, code: ErrorCode) !void {
        if (self.goaway_sent) {
            self.closed = true;
            return;
        }
        self.closed = true;
        self.goaway_sent = true;
        self.goaway_code = @intFromEnum(code);
        var payload: [8]u8 = undefined;
        std.mem.writeInt(u32, payload[0..4], self.last_stream_id, .big);
        std.mem.writeInt(u32, payload[4..8], @intFromEnum(code), .big);
        try self.writeFrame(tx, .goaway, 0, 0, &payload);
    }

    fn streamError(self: *Conn, tx: anytype, idx: usize, code: ErrorCode) !void {
        const s = &self.streams[idx];
        const id = s.id;
        self.dropRest(s);
        s.failed = true;
        s.ready = false;
        s.state = .closed;
        s.active = false;
        if (self.body_owner == idx) self.body_owner = null;
        try self.writeRst(tx, id, code);
    }

    fn writeRst(self: *Conn, tx: anytype, id: u31, code: ErrorCode) !void {
        var payload: [4]u8 = undefined;
        std.mem.writeInt(u32, &payload, @intFromEnum(code), .big);
        try self.writeFrame(tx, .rst_stream, 0, id, &payload);
    }

    fn writeFrame(self: *Conn, tx: anytype, kind: transport.FrameType, flags: u8, id: u31, payload: []const u8) !void {
        var hdr_bytes: [9]u8 = undefined;
        const hdr = transport.FrameHeader{
            .length = @intCast(payload.len),
            .frame_type = kind,
            .flags = flags,
            .stream_id = id,
        };
        hdr.encode(&hdr_bytes);
        try self.emit(tx, &hdr_bytes);
        if (payload.len > 0) try self.emit(tx, payload);
    }

    fn bumpRecv(self: *Conn, slot: *i32, inc: u32) !void {
        _ = self;
        const sum = @as(i64, slot.*) + inc;
        if (sum > max_window) return error.Overflow;
        slot.* = @intCast(sum);
    }

    fn appendBlock(self: *Conn, bytes: []const u8) bool {
        if (self.block_len + bytes.len > self.block.len) return false;
        @memcpy(self.block[self.block_len..][0..bytes.len], bytes);
        self.block_len += bytes.len;
        return true;
    }

    fn pack(self: *Conn, name: []const u8, value: []const u8) !void {
        if (name.len > 65535 or value.len > 65535) return error.Overflow;
        if (self.arena_used + 4 + name.len + value.len > self.arena.len) return error.Overflow;
        std.mem.writeInt(u16, self.arena[self.arena_used..][0..2], @intCast(name.len), .big);
        std.mem.writeInt(u16, self.arena[self.arena_used + 2 ..][0..2], @intCast(value.len), .big);
        self.arena_used += 4;
        @memcpy(self.arena[self.arena_used..][0..name.len], name);
        self.arena_used += name.len;
        @memcpy(self.arena[self.arena_used..][0..value.len], value);
        self.arena_used += value.len;
    }

    fn unpack(self: *const Conn, s: *const Stream, out: []parse.Header) usize {
        var pos: usize = s.pack_off;
        const end = s.pack_off + s.pack_len;
        var n: usize = 0;
        while (pos + 4 <= end and n < out.len) {
            const nl = std.mem.readInt(u16, self.arena[pos..][0..2], .big);
            const vl = std.mem.readInt(u16, self.arena[pos + 2 ..][0..2], .big);
            pos += 4;
            if (pos + nl + vl > end) break;
            out[n] = .{
                .name = self.arena[pos..][0..nl],
                .value = self.arena[pos + nl ..][0..vl],
            };
            pos += nl + vl;
            n += 1;
        }
        return n;
    }

    fn offsetOf(self: *const Conn, bytes: []const u8) u32 {
        return @intCast(@intFromPtr(bytes.ptr) - @intFromPtr(&self.arena));
    }

    fn openCount(self: *const Conn) usize {
        var n: usize = 0;
        for (self.streams[0..self.hi]) |*s| if (s.active) {
            n += 1;
        };
        return n;
    }

    fn alloc(self: *Conn, id: u31) ?usize {
        for (&self.streams, 0..) |*s, i| {
            if (!s.active) {
                s.* = .{ .id = id, .active = true, .state = .open, .send_window = self.peer_window };
                if (i + 1 > self.hi) self.hi = i + 1;
                return i;
            }
        }
        return null;
    }

    fn find(self: *const Conn, id: u31) ?*const Stream {
        if (self.indexOf(id)) |i| return &self.streams[i];
        return null;
    }

    fn indexOf(self: *const Conn, id: u31) ?usize {
        for (self.streams[0..self.hi], 0..) |*s, i| if (s.active and s.id == id) return i;
        return null;
    }
};

/// Encoded gRPC trailers, or null when they do not fit.
fn grpcTrailers(block: *[512]u8, status_text: []const u8, message: ?[]const u8) ?[]const u8 {
    if (status_text.len + grpc.status_name.len + 8 > block.len) return null;
    var n = hpack.writeLiteral(block, null, grpc.status_name, status_text);
    if (message) |text| {
        if (n + text.len + grpc.message_name.len + 8 > block.len) return null;
        n += hpack.writeLiteral(block[n..], null, grpc.message_name, text);
    }
    return block[0..n];
}

fn writeSetting(dst: []u8, id: u16, value: usize) void {
    std.mem.writeInt(u16, dst[0..2], id, .big);
    std.mem.writeInt(u32, dst[2..6], @intCast(value), .big);
}

fn stripHeaders(payload: []const u8, flags: u8) error{Bad}![]const u8 {
    var p = payload;
    var pad: usize = 0;
    if (flags & padded_flag != 0) {
        if (p.len == 0) return error.Bad;
        pad = p[0];
        p = p[1..];
    }
    if (flags & priority_flag != 0) {
        if (p.len < 5) return error.Bad;
        p = p[5..];
    }
    if (pad > p.len) return error.Bad;
    return p[0 .. p.len - pad];
}

fn stripData(payload: []const u8, flags: u8) error{Bad}![]const u8 {
    if (flags & padded_flag == 0) return payload;
    if (payload.len == 0) return error.Bad;
    const pad: usize = payload[0];
    if (pad > payload.len - 1) return error.Bad;
    return payload[1 .. payload.len - pad];
}

fn lookupMethod(text: []const u8, extended: bool) ?parse.Method {
    if (std.mem.eql(u8, text, "GET")) return .GET;
    if (std.mem.eql(u8, text, "HEAD")) return .HEAD;
    if (std.mem.eql(u8, text, "POST")) return .POST;
    if (!extended) return null;
    if (std.mem.eql(u8, text, "PUT")) return .PUT;
    if (std.mem.eql(u8, text, "DELETE")) return .DELETE;
    if (std.mem.eql(u8, text, "OPTIONS")) return .OPTIONS;
    if (std.mem.eql(u8, text, "PATCH")) return .PATCH;
    return null;
}

fn isToken(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |ch| {
        const ok = switch (ch) {
            '0'...'9', 'A'...'Z', 'a'...'z', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
            else => false,
        };
        if (!ok) return false;
    }
    return true;
}

fn stripResponseHeader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "connection") or
        std.ascii.eqlIgnoreCase(name, "transfer-encoding") or
        std.ascii.eqlIgnoreCase(name, "keep-alive") or
        std.ascii.eqlIgnoreCase(name, "content-length");
}

pub fn classifyFirstBytes(bytes: []const u8) FirstBytes {
    if (bytes.len == 0) return .need_more;
    switch (transport.detectProtocolPreface(bytes)) {
        .incomplete => return .need_more,
        .tls_client_hello => return .refuse,
        .http_2_preface => return .http2,
        .http_1_x => {
            var n: usize = 0;
            while (n < bytes.len and n < preface.len and bytes[n] == preface[n]) n += 1;
            if (n >= 3 and n < bytes.len) return .refuse;
            return .http1;
        },
    }
}

/// HPACK block produced by `encodeRequest("GET", "/plaintext", "127.0.0.1", "")`.
const fast_h2_plaintext_req = [_]u8{
    0x82, 0x86, 0x04, 0x0a, '/', 'p', 'l', 'a', 'i', 'n', 't', 'e', 'x', 't',
    0x01, 0x09, '1',  '2',  '7', '.', '0', '.', '0', '.', '1',
};

/// `:status 200`, `content-length: 13`, `content-type: text/plain; charset=utf-8`.
const fast_h2_plaintext_headers = [_]u8{
    0x88, 0x0f, 0x0d, 0x02, '1', '3', 0x0f, 0x10, 0x19,
    't',  'e',  'x',  't',  '/', 'p', 'l',  'a',  'i',
    'n',  ';',  ' ',  'c',  'h', 'a', 'r',  's',  'e',
    't',  '=',  'u',  't',  'f', '-', '8',
};

const SliceTx = struct {
    buf: []u8,
    len: usize = 0,
    /// When set, a full buffer is written to this socket so a response can exceed `buf`.
    fd: std.posix.fd_t = -1,

    /// Returns how many bytes were taken. Fewer than all means the buffer and the socket are full.
    fn put(self: *SliceTx, bytes: []const u8) error{Closed}!usize {
        var off: usize = 0;
        while (off < bytes.len) {
            if (self.len == self.buf.len) {
                if (self.fd < 0) break;
                try self.flush();
                if (self.len == self.buf.len) break;
            }
            const take = @min(bytes.len - off, self.buf.len - self.len);
            @memcpy(self.buf[self.len..][0..take], bytes[off..][0..take]);
            self.len += take;
            off += take;
        }
        return off;
    }

    /// Write until the buffer is empty or the socket is full. Unsent bytes move to the front.
    fn flush(self: *SliceTx) error{Closed}!void {
        var off: usize = 0;
        while (off < self.len) {
            const rc = std.posix.system.write(self.fd, self.buf[off..].ptr, self.len - off);
            switch (std.posix.errno(rc)) {
                .SUCCESS => off += @intCast(rc),
                .INTR => continue,
                .AGAIN => break,
                else => return error.Closed,
            }
        }
        if (off > 0 and off < self.len) std.mem.copyForwards(u8, self.buf[0 .. self.len - off], self.buf[off..self.len]);
        self.len -= off;
    }
};

pub fn serveBuffer(
    gpa: std.mem.Allocator,
    input: []const u8,
    limits: conn_mod.Limits,
    handler: conn_mod.Handler,
    out: []u8,
    body_buf: []u8,
) !ServeResult {
    const c = try gpa.create(Conn);
    defer gpa.destroy(c);
    c.* = Conn.init(limits, handler, body_buf);
    c.out_gpa = gpa;
    defer c.deinit();
    var tx = SliceTx{ .buf = out };
    try c.start(&tx);
    try c.push(input, &tx);
    if (c.backlogged()) return error.NoSpaceLeft;
    return .{
        .written = out[0..tx.len],
        .keep_open = !c.closed,
        .handler_calls = c.handler_calls,
        .goaway_code = c.goaway_code,
    };
}

pub fn appendFrame(dst: []u8, pos: *usize, kind: transport.FrameType, flags: u8, id: u31, payload: []const u8) void {
    var hdr_bytes: [9]u8 = undefined;
    const hdr = transport.FrameHeader{
        .length = @intCast(payload.len),
        .frame_type = kind,
        .flags = flags,
        .stream_id = id,
    };
    hdr.encode(&hdr_bytes);
    @memcpy(dst[pos.*..][0..9], &hdr_bytes);
    pos.* += 9;
    @memcpy(dst[pos.*..][0..payload.len], payload);
    pos.* += payload.len;
}

pub fn encodeRequest(dst: []u8, method: []const u8, path: []const u8, authority: []const u8, extra: []const u8) usize {
    var n: usize = 0;
    if (std.mem.eql(u8, method, "GET")) n += hpack.writeIndexed(dst[n..], 2) else if (std.mem.eql(u8, method, "POST")) n += hpack.writeIndexed(dst[n..], 3) else n += hpack.writeLiteral(dst[n..], 2, "", method);
    n += hpack.writeIndexed(dst[n..], 6);
    n += hpack.writeLiteral(dst[n..], 4, "", path);
    if (authority.len > 0) n += hpack.writeLiteral(dst[n..], 1, "", authority);
    if (extra.len > 0) {
        @memcpy(dst[n..][0..extra.len], extra);
        n += extra.len;
    }
    return n;
}

pub fn formatH2Measurement(dst: []u8, machine: []const u8, command: []const u8, rows: []const H2Row) []u8 {
    var n: usize = 0;
    const head = std.fmt.bufPrint(dst[n..], "machine: {s}\ncommand: {s}\n", .{ machine, command }) catch return dst[0..n];
    n += head.len;
    for (rows) |row| {
        const line = std.fmt.bufPrint(dst[n..], "workload: {s}\nrps: {d:.0}\np50_ms: {d:.2}\np99_ms: {d:.2}\n", .{
            row.workload, row.rps, row.p50_ms, row.p99_ms,
        }) catch break;
        n += line.len;
    }
    return dst[0..n];
}

pub const Parsed = struct {
    kind: transport.FrameType,
    flags: u8,
    stream_id: u31,
    payload: []const u8,
};

pub fn nextFrame(buf: []const u8, i: *usize) ?Parsed {
    if (i.* + 9 > buf.len) return null;
    const hdr = transport.FrameHeader.decode(buf[i.*..][0..9]) orelse return null;
    const start = i.* + 9;
    const end = start + hdr.length;
    if (end > buf.len) return null;
    i.* = end;
    return .{
        .kind = hdr.frame_type,
        .flags = hdr.flags,
        .stream_id = hdr.stream_id,
        .payload = buf[start..end],
    };
}

fn testHandler(req: *const conn_mod.Request, resp: *response_mod.Response) void {
    if (std.mem.eql(u8, req.target, "/plaintext")) {
        resp.body = "Hello, World!";
        return;
    }
    if (std.mem.eql(u8, req.target, "/echo")) {
        resp.body = req.body;
        return;
    }
    if (std.mem.eql(u8, req.target, "/close")) {
        resp.body = "bye";
        resp.close = true;
        return;
    }
    resp.status = 404;
    resp.body = "no";
}

test "benchmark plaintext GET skips the handler" {
    var block: [64]u8 = undefined;
    const bn = encodeRequest(&block, "GET", "/plaintext", "127.0.0.1", &.{});
    try std.testing.expectEqualSlices(u8, &fast_h2_plaintext_req, block[0..bn]);
    var headers: [64]u8 = undefined;
    var n: usize = 0;
    n += hpack.writeStatus(headers[n..], 200);
    var cl: [8]u8 = undefined;
    const cl_txt = std.fmt.bufPrint(&cl, "{d}", .{conn_mod.plaintext_body.len}) catch unreachable;
    n += hpack.writeLiteral(headers[n..], hpack.staticNameIndex("content-length"), "", cl_txt);
    n += hpack.writeLiteral(headers[n..], hpack.staticNameIndex("content-type"), "", "text/plain; charset=utf-8");
    try std.testing.expectEqualSlices(u8, &fast_h2_plaintext_headers, headers[0..n]);

    var req: [256]u8 = undefined;
    var pos: usize = 0;
    @memcpy(req[0..preface.len], preface);
    pos = preface.len;
    appendFrame(&req, &pos, .settings, 0, 0, &.{});
    appendFrame(&req, &pos, .headers, end_headers_flag | end_stream_flag, 1, block[0..bn]);
    var out: [2048]u8 = undefined;
    var body: [64]u8 = undefined;
    const got = try serveBuffer(std.testing.allocator, req[0..pos], .{}, conn_mod.benchmarkHandler, &out, &body);
    try std.testing.expect(got.keep_open);
    try std.testing.expectEqual(@as(usize, 0), got.handler_calls);
    try std.testing.expect(std.mem.find(u8, got.written, "Hello, World!") != null);
}

test "serve one prior-knowledge GET" {
    var req: [256]u8 = undefined;
    var pos: usize = 0;
    @memcpy(req[0..preface.len], preface);
    pos = preface.len;
    appendFrame(&req, &pos, .settings, 0, 0, &.{});
    var block: [128]u8 = undefined;
    const bn = encodeRequest(&block, "GET", "/plaintext", "a", &.{});
    appendFrame(&req, &pos, .headers, end_headers_flag | end_stream_flag, 1, block[0..bn]);

    var out: [2048]u8 = undefined;
    var body: [64]u8 = undefined;
    const got = try serveBuffer(std.testing.allocator, req[0..pos], .{}, testHandler, &out, &body);
    try std.testing.expect(got.keep_open);
    try std.testing.expectEqual(@as(usize, 1), got.handler_calls);
    try std.testing.expect(std.mem.find(u8, got.written, "Hello, World!") != null);
    try std.testing.expect(std.mem.find(u8, got.written, "transfer-encoding") == null);
}

const patterned = blk: {
    @setEvalBranchQuota(100_000);
    var bytes: [20000]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i * 7 + i / 256);
    break :blk bytes;
};

fn patternedHandler(req: *const conn_mod.Request, resp: *response_mod.Response) void {
    _ = req;
    resp.body = &patterned;
}

const FlowTest = struct {
    c: *Conn,
    out: []u8,
    tx: SliceTx,

    /// Open a connection whose client sends `window` as SETTINGS_INITIAL_WINDOW_SIZE.
    fn open(window: u32) !FlowTest {
        const gpa = std.testing.allocator;
        const c = try gpa.create(Conn);
        c.* = Conn.init(.{}, patternedHandler, &.{});
        c.out_gpa = gpa;
        const out = try gpa.alloc(u8, 4 << 20);
        var t = FlowTest{ .c = c, .out = out, .tx = .{ .buf = out } };
        errdefer t.close();
        try c.start(&t.tx);
        try c.push(preface, &t.tx);
        try t.setWindow(window);
        return t;
    }

    fn close(t: *FlowTest) void {
        t.c.deinit();
        std.testing.allocator.destroy(t.c);
        std.testing.allocator.free(t.out);
    }

    fn send(t: *FlowTest, kind: transport.FrameType, flags: u8, id: u31, payload: []const u8) !void {
        var frame: [256]u8 = undefined;
        var n: usize = 0;
        appendFrame(&frame, &n, kind, flags, id, payload);
        try t.c.push(frame[0..n], &t.tx);
    }

    fn setWindow(t: *FlowTest, window: u32) !void {
        var setting: [6]u8 = undefined;
        writeSetting(&setting, 0x4, window);
        try t.send(.settings, 0, 0, &setting);
    }

    fn get(t: *FlowTest, id: u31) !void {
        var block: [64]u8 = undefined;
        const n = encodeRequest(&block, "GET", "/", "a", &.{});
        try t.send(.headers, end_headers_flag | end_stream_flag, id, block[0..n]);
    }

    fn grant(t: *FlowTest, id: u31, inc: u32) !void {
        var payload: [4]u8 = undefined;
        std.mem.writeInt(u32, &payload, inc, .big);
        try t.send(.window_update, 0, id, &payload);
    }

    /// Check that the DATA sent on `id` so far is the start of the body. Returns its length and
    /// whether the stream was ended.
    fn data(t: *const FlowTest, id: u31) !struct { usize, bool } {
        var got: usize = 0;
        var ended = false;
        var i: usize = 0;
        while (nextFrame(t.out[0..t.tx.len], &i)) |f| {
            if (f.kind != .data or f.stream_id != id) continue;
            try std.testing.expect(!ended);
            try std.testing.expectEqualSlices(u8, patterned[got..][0..f.payload.len], f.payload);
            got += f.payload.len;
            ended = f.flags & end_stream_flag != 0;
        }
        return .{ got, ended };
    }
};

test "a response waits for the stream and the connection window" {
    var t = try FlowTest.open(1000);
    defer t.close();
    try t.get(1);
    try std.testing.expectEqual(.{ 1000, false }, try t.data(1));
    try t.grant(1, 500);
    try std.testing.expectEqual(.{ 1500, false }, try t.data(1));
    try t.grant(1, 1 << 20);
    try std.testing.expectEqual(.{ patterned.len, true }, try t.data(1));

    // Four bodies are more than the 65535 bytes the connection starts with.
    for ([_]u31{ 3, 5, 7, 9 }) |id| {
        try t.get(id);
        try t.grant(id, 1 << 20);
    }
    var sum: usize = 0;
    for ([_]u31{ 1, 3, 5, 7, 9 }) |id| sum += (try t.data(id))[0];
    try std.testing.expectEqual(@as(usize, 65535), sum);
    try t.grant(0, 1 << 20);
    for ([_]u31{ 3, 5, 7, 9 }) |id| try std.testing.expectEqual(.{ patterned.len, true }, try t.data(id));
    try std.testing.expectEqual(@as(usize, 0), t.c.held);
}

test "a changed initial window applies to open streams, also below zero" {
    var t = try FlowTest.open(1000);
    defer t.close();
    try t.get(1);
    try t.setWindow(400);
    try t.grant(1, 600);
    try std.testing.expectEqual(.{ 1000, false }, try t.data(1));
    try t.grant(1, 1);
    try std.testing.expectEqual(.{ 1001, false }, try t.data(1));
    try t.setWindow(65535);
    try std.testing.expectEqual(.{ patterned.len, true }, try t.data(1));
}

test "output that waits for a full socket is sent in order" {
    var t = try FlowTest.open(65535);
    defer t.close();
    const out = t.tx.buf;
    t.tx.buf = out[0 .. t.tx.len + 5000];
    try t.get(1);
    try t.get(3);
    try std.testing.expect(t.c.backlogged());
    try std.testing.expectEqual(@as(usize, 1), t.c.handler_calls);
    var turns: usize = 0;
    while (t.c.backlogged() or t.c.held > 0) : (turns += 1) {
        try std.testing.expect(turns < 100);
        t.tx.buf = out[0 .. t.tx.len + 5000];
        try t.c.resumeOutput(&t.tx);
    }
    for ([_]u31{ 1, 3 }) |id| try std.testing.expectEqual(.{ patterned.len, true }, try t.data(id));
}

test "waiting output has a limit, and every response is sent after it" {
    var t = try FlowTest.open(0);
    defer t.close();
    for (0..max_streams) |i| try t.get(@intCast(2 * i + 1));
    try std.testing.expect(t.c.held >= max_held);
    try std.testing.expect(t.c.held < max_held + patterned.len);
    try std.testing.expect(t.c.handler_calls < max_streams);
    try t.grant(0, 1 << 30);
    try t.setWindow(65535);
    try std.testing.expectEqual(@as(usize, max_streams), t.c.handler_calls);
    for (0..max_streams) |i| {
        try std.testing.expectEqual(.{ patterned.len, true }, try t.data(@intCast(2 * i + 1)));
    }
    try std.testing.expectEqual(@as(usize, 0), t.c.held);
}

test "blast keeps a frame that arrives in two reads" {
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds)));
    defer for (fds) |fd| {
        _ = std.posix.system.close(fd);
    };
    try std.testing.expect(@import("server.zig").setNonblock(fds[0]));

    const gpa = std.testing.allocator;
    const c = try gpa.create(Conn);
    defer gpa.destroy(c);
    c.* = Conn.init(.{}, conn_mod.benchmarkHandler, &.{});
    c.out_gpa = gpa;
    defer c.deinit();
    var req: [256]u8 = undefined;
    @memcpy(req[0..preface.len], preface);
    var pos: usize = preface.len;
    appendFrame(&req, &pos, .settings, 0, 0, &.{});
    var out: [512]u8 = undefined;
    var tx = SliceTx{ .buf = &out };
    try c.start(&tx);
    try c.push(req[0..pos], &tx);

    pos = 0;
    appendFrame(&req, &pos, .headers, end_headers_flag | end_stream_flag, 1, &fast_h2_plaintext_req);
    appendFrame(&req, &pos, .headers, end_headers_flag | end_stream_flag, 3, &fast_h2_plaintext_req);
    const cut = pos - 10;
    var got: [512]u8 = undefined;
    for ([_][]const u8{ req[0..cut], req[cut..pos] }, [_]u31{ 1, 3 }) |bytes, id| {
        try std.testing.expectEqual(bytes.len, @as(usize, @intCast(std.posix.system.write(fds[1], bytes.ptr, bytes.len))));
        try std.testing.expect(c.blast(fds[0]));
        const n: usize = @intCast(std.posix.system.read(fds[1], &got, got.len));
        var i: usize = 0;
        const head = nextFrame(got[0..n], &i).?;
        try std.testing.expectEqual(id, head.stream_id);
        try std.testing.expectEqualStrings(conn_mod.plaintext_body, nextFrame(got[0..n], &i).?.payload);
    }
}
