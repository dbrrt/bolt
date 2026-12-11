const builtin = @import("builtin");
const std = @import("std");
const posix = std.posix;

const conn_mod = @import("conn.zig");
const h2 = @import("h2.zig");
const h3 = @import("h3.zig");
const quic = @import("quic.zig");
const quic_tls = @import("quic_tls.zig");
const io_poll = @import("io_poll.zig");
const io_macos = @import("io_macos.zig");
const io_linux = @import("io_linux.zig");

pub const max_conns = 512;
pub const max_dynamic_conns = 16384;
pub const max_workers = 128;
pub const read_cap = 16384;
pub const write_cap = 16384;

pub const listen_tag: usize = std.math.maxInt(usize) - 1;
pub const inbox_tag: usize = std.math.maxInt(usize) - 2;
pub const udp_tag: usize = std.math.maxInt(usize) - 3;

pub const Backend = enum {
    auto,
    poll,
    kqueue,
    io_uring,
};

/// Compact connection metadata (exactly 64 bytes = 1 cache line) separated from
/// the 32 KiB I/O buffers so hot event loops stay in L1D cache.
pub const ConnMeta = struct {
    fd: posix.fd_t = -1,
    close_after: bool = false,
    write_armed: bool = false,
    sent_continue: bool = false,
    using_worker_stream: bool = false,
    rlen: usize = 0,
    woff: usize = 0,
    wlen: usize = 0,
    incomplete_since_ms: i64 = 0,
    extra_stream_buf: ?[]u8 = null,
    has_ext_body: bool = false,

    pub inline fn hasPendingWrite(self: *const ConnMeta) bool {
        return self.woff < self.wlen or self.has_ext_body;
    }
};

/// Exactly 32,768 bytes (2^15) so `bufs[slot]` compiles to `slot << 15` and stays
/// page-aligned without faulting untouched slots.
pub const ConnBufs = struct {
    rbuf: [read_cap]u8 = undefined,
    wbuf: [write_cap]u8 = undefined,
};

pub const ExtBody = struct {
    slice: []const u8 = "",
    off: usize = 0,
};

/// Growable per-worker connection slab. Preallocates `max_conns` (512) slots
/// at worker startup; never allocates on warm connections, and doubles capacity
/// up to `max_dynamic_conns` only when concurrent connections on a worker exceed
/// current slab capacity.
pub const ConnSlab = struct {
    gpa: std.mem.Allocator,
    metas: []ConnMeta,
    bufs: []ConnBufs,
    exts: []ExtBody,
    free_slots: []usize,
    free_len: usize,

    pub fn init(gpa: std.mem.Allocator, initial_cap: usize) !ConnSlab {
        const metas = try gpa.alloc(ConnMeta, initial_cap);
        errdefer gpa.free(metas);
        for (metas) |*m| m.* = .{};

        const bufs = try gpa.alloc(ConnBufs, initial_cap);
        errdefer gpa.free(bufs);

        const exts = try gpa.alloc(ExtBody, initial_cap);
        errdefer gpa.free(exts);
        for (exts) |*e| e.* = .{};

        const free_slots = try gpa.alloc(usize, initial_cap);
        for (0..initial_cap) |idx| {
            free_slots[idx] = initial_cap - 1 - idx;
        }

        return .{
            .gpa = gpa,
            .metas = metas,
            .bufs = bufs,
            .exts = exts,
            .free_slots = free_slots,
            .free_len = initial_cap,
        };
    }

    pub fn deinit(self: *ConnSlab) void {
        for (self.metas) |c| {
            if (c.extra_stream_buf) |eb| self.gpa.free(eb);
            if (c.fd >= 0) _ = posix.system.close(c.fd);
        }
        self.gpa.free(self.free_slots);
        self.gpa.free(self.exts);
        self.gpa.free(self.bufs);
        self.gpa.free(self.metas);
    }

    pub fn acquire(self: *ConnSlab) ?usize {
        if (self.free_len == 0) {
            if (!self.grow()) return null;
        }
        self.free_len -= 1;
        return self.free_slots[self.free_len];
    }

    pub fn release(self: *ConnSlab, slot: usize) void {
        self.free_slots[self.free_len] = slot;
        self.free_len += 1;
    }

    fn grow(self: *ConnSlab) bool {
        const old_cap = self.metas.len;
        if (old_cap >= max_dynamic_conns) return false;
        const new_cap = @min(max_dynamic_conns, old_cap * 2);

        const new_metas = self.gpa.alloc(ConnMeta, new_cap) catch return false;
        @memcpy(new_metas[0..old_cap], self.metas);
        for (new_metas[old_cap..new_cap]) |*m| m.* = .{};

        const new_bufs = self.gpa.alloc(ConnBufs, new_cap) catch {
            self.gpa.free(new_metas);
            return false;
        };
        @memcpy(new_bufs[0..old_cap], self.bufs);

        const new_exts = self.gpa.alloc(ExtBody, new_cap) catch {
            self.gpa.free(new_bufs);
            self.gpa.free(new_metas);
            return false;
        };
        @memcpy(new_exts[0..old_cap], self.exts);
        for (new_exts[old_cap..new_cap]) |*e| e.* = .{};

        const new_free = self.gpa.alloc(usize, new_cap) catch {
            self.gpa.free(new_exts);
            self.gpa.free(new_bufs);
            self.gpa.free(new_metas);
            return false;
        };
        @memcpy(new_free[0..self.free_len], self.free_slots[0..self.free_len]);
        const added = new_cap - old_cap;
        for (0..added) |idx| {
            new_free[self.free_len + idx] = new_cap - 1 - idx;
        }

        self.gpa.free(self.free_slots);
        self.gpa.free(self.exts);
        self.gpa.free(self.bufs);
        self.gpa.free(self.metas);

        self.metas = new_metas;
        self.bufs = new_bufs;
        self.exts = new_exts;
        self.free_slots = new_free;
        self.free_len += added;
        return true;
    }
};

pub const Server = struct {
    address_text: []const u8,
    port: u16,
    handler: conn_mod.Handler,
    limits: conn_mod.Limits = .{},
    backend: Backend = .auto,
    stop_flag: std.atomic.Value(bool) = .init(false),
    bound_lfd: posix.fd_t = -1,
    /// UDP socket. Stays `-1` unless `Limits.http3` is set. `listen` does not bind it while HTTP/3 is off.
    udp_fd: posix.fd_t = -1,
    /// Parsed once in `listen` when `http3` is set. Workers share this value.
    http3_identity: quic_tls.Identity = .{},
    bound_addr: posix.sockaddr.in = undefined,
    worker_count: usize = 0,
    inbox_rfds: [max_workers]posix.fd_t = [_]posix.fd_t{-1} ** max_workers,
    inbox_wfds: [max_workers]std.atomic.Value(posix.fd_t) = [_]std.atomic.Value(posix.fd_t){.init(-1)} ** max_workers,

    pub fn init(
        address_text: []const u8,
        port: u16,
        handler: conn_mod.Handler,
        limits: conn_mod.Limits,
    ) Server {
        return .{
            .address_text = address_text,
            .port = port,
            .handler = handler,
            .limits = limits,
        };
    }

    /// Binds the primary listener socket synchronously. Returns `error.BadAddress`
    /// or `error.AddressInUse` if the address/port cannot be bound. When `http3`
    /// is set, a missing, non-PEM, non-P-256, or mismatched certificate fails
    /// with `error.Crypto` before the socket is bound.
    pub fn listen(self: *Server) !void {
        if (self.bound_lfd >= 0) return;
        if (self.limits.http3 and self.http3_identity.cert_len == 0) {
            self.http3_identity = try quic_tls.loadIdentity(self.limits.http3_cert_pem, self.limits.http3_key_pem);
        }
        ignoreSigpipe();

        const ip4 = std.Io.net.Ip4Address.parse(self.address_text, self.port) catch return error.BadAddress;
        const addr: posix.sockaddr.in = .{
            .port = std.mem.nativeToBig(u16, ip4.port),
            .addr = @bitCast(ip4.bytes),
        };
        const lfd = bindListener(addr) orelse return error.AddressInUse;
        var bound = addr;
        if (!localSockAddr(lfd, &bound)) {
            _ = posix.system.close(lfd);
            return error.AddressInUse;
        }
        self.bound_lfd = lfd;
        self.bound_addr = bound;
        if (!self.limits.http3) return;
        const ufd = bindUdp(bound) orelse {
            _ = posix.system.close(lfd);
            self.bound_lfd = -1;
            return error.AddressInUse;
        };
        self.udp_fd = ufd;
    }

    pub fn stop(self: *Server) void {
        self.stop_flag.store(true, .release);
        for (&self.inbox_wfds) |*wfd_slot| {
            const wfd = wfd_slot.swap(-1, .acq_rel);
            if (wfd >= 0) _ = posix.system.close(wfd);
        }
    }

    pub fn run(self: *Server) !void {
        try self.listen();
        defer {
            if (self.bound_lfd >= 0) {
                _ = posix.system.close(self.bound_lfd);
                self.bound_lfd = -1;
            }
            if (self.udp_fd >= 0) {
                _ = posix.system.close(self.udp_fd);
                self.udp_fd = -1;
            }
        }

        const raw_workers = self.limits.workers orelse @max(1, std.Thread.getCpuCount() catch 4);
        const workers = @min(max_workers, @max(1, raw_workers));
        self.worker_count = workers;

        for (0..workers) |w| {
            var pipe_fds: [2]posix.fd_t = .{ -1, -1 };
            if (posix.errno(posix.system.pipe(&pipe_fds)) == .SUCCESS) {
                _ = setNonblock(pipe_fds[0]);
                _ = setNonblock(pipe_fds[1]);
                self.inbox_rfds[w] = pipe_fds[0];
                self.inbox_wfds[w].store(pipe_fds[1], .release);
            }
        }
        defer {
            for (0..workers) |w| {
                if (self.inbox_rfds[w] >= 0) {
                    _ = posix.system.close(self.inbox_rfds[w]);
                    self.inbox_rfds[w] = -1;
                }
                const wfd = self.inbox_wfds[w].swap(-1, .acq_rel);
                if (wfd >= 0) _ = posix.system.close(wfd);
            }
        }

        const gpa = std.heap.page_allocator;
        const threads = try gpa.alloc(std.Thread, workers - 1);
        defer gpa.free(threads);

        for (threads, 1..) |*th, worker_id| {
            th.* = try std.Thread.spawn(.{}, workerEntry, .{ self, worker_id });
        }
        workerEntry(self, 0);
        for (threads) |th| th.join();
    }
};

pub fn monotonicMs() i64 {
    var ts: posix.timespec = undefined;
    switch (posix.errno(posix.system.clock_gettime(.MONOTONIC, &ts))) {
        .SUCCESS => return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000),
        else => return 0,
    }
}

fn workerEntry(srv: *Server, worker_id: usize) void {
    const chosen: Backend = switch (srv.backend) {
        .auto => switch (builtin.os.tag) {
            .macos => .kqueue,
            .linux => .io_uring,
            else => .poll,
        },
        else => |b| b,
    };

    switch (chosen) {
        .kqueue => if (builtin.os.tag == .macos) io_macos.runKqueueWorker(srv, worker_id) else io_poll.runPollWorker(srv, worker_id),
        .io_uring => if (builtin.os.tag == .linux) io_linux.runIoUringWorker(srv, worker_id) else io_poll.runPollWorker(srv, worker_id),
        .poll, .auto => io_poll.runPollWorker(srv, worker_id),
    }
}

fn ignoreSigpipe() void {
    if (@hasDecl(posix.SIG, "PIPE")) {
        const act: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.IGN },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(posix.SIG.PIPE, &act, null);
    }
}

pub fn setNonblock(fd: posix.fd_t) bool {
    const fl = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
    if (posix.errno(fl) != .SUCCESS) return false;
    const nonblock_bit: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");
    const rc = posix.system.fcntl(fd, posix.F.SETFL, @as(usize, @intCast(fl)) | nonblock_bit);
    return posix.errno(rc) == .SUCCESS;
}

pub fn setSockOptInt(fd: posix.fd_t, level: i32, optname: u32, val: c_int) void {
    posix.setsockopt(fd, level, optname, std.mem.asBytes(&val)) catch {};
}

pub fn configureAcceptedSocket(cfd: posix.fd_t) bool {
    _ = posix.system.fcntl(cfd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
    setSockOptInt(cfd, posix.IPPROTO.TCP, posix.TCP.NODELAY, 1);
    if (@hasDecl(posix.SO, "NOSIGPIPE")) {
        setSockOptInt(cfd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, 1);
    }
    return setNonblock(cfd);
}

pub fn bindListener(addr: posix.sockaddr.in) ?posix.fd_t {
    const rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    if (posix.errno(rc) != .SUCCESS) return null;
    const fd: posix.fd_t = @intCast(rc);
    _ = posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));

    setSockOptInt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, 1);
    if (@hasDecl(posix.SO, "REUSEPORT")) {
        setSockOptInt(fd, posix.SOL.SOCKET, posix.SO.REUSEPORT, 1);
    }
    if (@hasDecl(posix.SO, "NOSIGPIPE")) {
        setSockOptInt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, 1);
    }

    if (!setNonblock(fd)) {
        _ = posix.system.close(fd);
        return null;
    }

    if (posix.errno(posix.system.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in))) != .SUCCESS) {
        _ = posix.system.close(fd);
        return null;
    }
    if (posix.errno(posix.system.listen(fd, 1024)) != .SUCCESS) {
        _ = posix.system.close(fd);
        return null;
    }
    return fd;
}

/// IPv4 UDP socket for HTTP/3. `FD_CLOEXEC` and `O_NONBLOCK` come from `fcntl`.
/// `SO_REUSEPORT` shares the TCP port. Darwin delivers a copy of each datagram
/// to every `SO_REUSEPORT` UDP socket, so only Linux workers bind a second one.
pub fn bindUdp(addr: posix.sockaddr.in) ?posix.fd_t {
    const rc = posix.system.socket(posix.AF.INET, posix.SOCK.DGRAM, 0);
    if (posix.errno(rc) != .SUCCESS) return null;
    const fd: posix.fd_t = @intCast(rc);
    _ = posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));

    setSockOptInt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, 1);
    if (@hasDecl(posix.SO, "REUSEPORT")) {
        setSockOptInt(fd, posix.SOL.SOCKET, posix.SO.REUSEPORT, 1);
    }
    if (@hasDecl(posix.SO, "NOSIGPIPE")) {
        setSockOptInt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, 1);
    }
    setSockOptInt(fd, posix.SOL.SOCKET, posix.SO.RCVBUF, 4 * 1024 * 1024);
    setSockOptInt(fd, posix.SOL.SOCKET, posix.SO.SNDBUF, 4 * 1024 * 1024);
    if (!setNonblock(fd)) {
        _ = posix.system.close(fd);
        return null;
    }
    if (posix.errno(posix.system.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in))) != .SUCCESS) {
        _ = posix.system.close(fd);
        return null;
    }
    return fd;
}

fn localSockAddr(fd: posix.fd_t, addr: *posix.sockaddr.in) bool {
    var len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
    const rc = posix.system.getsockname(fd, @ptrCast(addr), &len);
    return posix.errno(rc) == .SUCCESS;
}

/// Worker 0 uses the socket from `listen`. Extra Linux workers bind their own.
/// Other systems keep a single UDP socket so a datagram is not handled twice.
pub fn workerUdpFd(srv: *Server, worker_id: usize, owned: *posix.fd_t) posix.fd_t {
    if (!srv.limits.http3 or srv.udp_fd < 0) return -1;
    if (worker_id == 0) return srv.udp_fd;
    if (builtin.os.tag != .linux) return -1;
    const fd = bindUdp(srv.bound_addr) orelse return -1;
    owned.* = fd;
    return fd;
}

pub fn dispatchToWorker(srv: *Server, target_worker: usize, cfd: posix.fd_t) bool {
    const wfd = srv.inbox_wfds[target_worker].load(.acquire);
    if (wfd < 0) return false;
    const bytes: [4]u8 = @bitCast(@as(i32, cfd));
    const rc = posix.system.write(wfd, &bytes, 4);
    return posix.errno(rc) == .SUCCESS and rc == 4;
}

/// Returns the active receive buffer for connection `c`, promoting from the
/// 16 KiB `b.rbuf` to the worker's 1 MiB `stream_buf` when an incomplete body
/// exceeds `read_cap`.
pub inline fn activeReadSlice(
    gpa: std.mem.Allocator,
    slot: usize,
    c: *ConnMeta,
    b: *ConnBufs,
    stream_buf: []u8,
    stream_owner: *?usize,
    limits: conn_mod.Limits,
) []u8 {
    if (c.using_worker_stream) return stream_buf;
    if (c.extra_stream_buf) |eb| return eb;
    if (c.rlen < read_cap) return &b.rbuf;

    // Promote 16 KiB buffer to the worker's preallocated 1 MiB stream buffer
    if (stream_owner.* == null) {
        @memcpy(stream_buf[0..c.rlen], b.rbuf[0..c.rlen]);
        c.using_worker_stream = true;
        stream_owner.* = slot;
        return stream_buf;
    }

    const cap = limits.max_head_len + limits.max_body_len + 64;
    const eb = gpa.alloc(u8, cap) catch return &b.rbuf;
    @memcpy(eb[0..c.rlen], b.rbuf[0..c.rlen]);
    c.extra_stream_buf = eb;
    return eb;
}

pub inline fn cleanupConnStream(
    gpa: std.mem.Allocator,
    slot: usize,
    c: *ConnMeta,
    stream_owner: *?usize,
) void {
    if (c.using_worker_stream) {
        c.using_worker_stream = false;
        if (stream_owner.* != null and stream_owner.*.? == slot) {
            stream_owner.* = null;
        }
    }
    if (c.extra_stream_buf) |eb| {
        gpa.free(eb);
        c.extra_stream_buf = null;
    }
}

pub const Inbound = enum { http1, pending, close, http2 };

const BufTx = struct {
    fd: posix.fd_t,
    buf: []u8,
    len: *usize,
    off: *usize,

    pub fn write(self: *BufTx, bytes: []const u8) error{ NoSpaceLeft, Closed }!void {
        var rest = bytes;
        while (rest.len > 0) {
            if (self.len.* == self.buf.len) {
                if (!self.flush()) return error.Closed;
            }
            const space = self.buf.len - self.len.*;
            if (space == 0) return error.NoSpaceLeft;
            const n = @min(space, rest.len);
            @memcpy(self.buf[self.len.*..][0..n], rest[0..n]);
            self.len.* += n;
            rest = rest[n..];
        }
    }

    fn flush(self: *BufTx) bool {
        while (self.off.* < self.len.*) {
            const slice = self.buf[self.off.*..self.len.*];
            const rc = posix.system.write(self.fd, slice.ptr, slice.len);
            switch (posix.errno(rc)) {
                .SUCCESS => self.off.* += @intCast(rc),
                .INTR => continue,
                .AGAIN => return true,
                else => return false,
            }
        }
        self.off.* = 0;
        self.len.* = 0;
        return true;
    }
};

pub fn destroyH2(gpa: std.mem.Allocator, slot: *?*h2.Conn) void {
    if (slot.*) |conn| {
        if (conn.body_owned) gpa.free(conn.body_buf);
        gpa.destroy(conn);
        slot.* = null;
    }
}

/// Classifies the first bytes on a connection, or feeds an HTTP/2 connection.
/// HTTP/1.1 bytes stay in the caller buffer for `processBuffer`. `phase` is
/// 0 until classified, then 1 (HTTP/1.1) or 2 (HTTP/2).
pub fn classifyAndMaybeH2(
    gpa: std.mem.Allocator,
    phase: *u8,
    h2_slot: *?*h2.Conn,
    c: *ConnMeta,
    wbuf: []u8,
    bytes: []const u8,
    limits: conn_mod.Limits,
    handler: conn_mod.Handler,
    body_buf: []u8,
) Inbound {
    _ = body_buf;
    if (phase.* == 1) return .http1;
    if (phase.* == 0) {
        if (c.rlen == 0) return .pending;
        switch (h2.classifyFirstBytes(bytes[0..c.rlen])) {
            .need_more => return .pending,
            .refuse => {
                c.rlen = 0;
                return .close;
            },
            .http1 => {
                phase.* = 1;
                return .http1;
            },
            .http2 => {
                const conn = gpa.create(h2.Conn) catch return .close;
                conn.* = h2.Conn.init(limits, handler, &.{});
                conn.gpa = gpa;
                h2_slot.* = conn;
                phase.* = 2;
            },
        }
    }
    const conn = h2_slot.* orelse return .close;
    var tx = BufTx{ .fd = c.fd, .buf = wbuf, .len = &c.wlen, .off = &c.woff };
    if (phase.* == 2 and conn.preface_got == 0) {
        conn.start(&tx) catch {
            c.close_after = true;
            return .close;
        };
    }
    if (c.rlen > 0) {
        const fast = conn.pumpFast(@constCast(bytes), &c.rlen, &tx) catch {
            c.close_after = true;
            c.rlen = 0;
            return if (c.wlen > c.woff) .http2 else .close;
        };
        if (fast) {
            if (conn.closed) c.close_after = true;
            if (c.close_after and c.wlen == c.woff) return .close;
            return .http2;
        }
        conn.push(bytes[0..c.rlen], &tx) catch {
            c.close_after = true;
            c.rlen = 0;
            return if (c.wlen > c.woff) .http2 else .close;
        };
        c.rlen = 0;
    }
    if (conn.closed) c.close_after = true;
    if (c.close_after and c.wlen == c.woff) return .close;
    return .http2;
}

/// Reads available socket bytes into the connection's active receive buffer
/// (promoting to the 1 MiB worker stream buffer when a request exceeds 16 KiB)
/// and runs `conn_mod.processBuffer`. Returns `false` if the socket EOF'd or errored.
pub inline fn readAndProcessConn(
    gpa: std.mem.Allocator,
    slot: usize,
    c: *ConnMeta,
    b: *ConnBufs,
    ext: *ExtBody,
    body_buf: []u8,
    stream_buf: []u8,
    stream_owner: *?usize,
    limits: conn_mod.Limits,
    handler: conn_mod.Handler,
    use_fast: bool,
    phase: *u8,
    h2_slot: *?*h2.Conn,
) bool {
    var dead = false;
    var rslice = activeReadSlice(gpa, slot, c, b, stream_buf, stream_owner, limits);
    while (true) {
        if (c.rlen >= rslice.len) {
            rslice = activeReadSlice(gpa, slot, c, b, stream_buf, stream_owner, limits);
            if (c.rlen >= rslice.len) break;
        }
        const space = rslice.len - c.rlen;
        const rc = posix.system.read(c.fd, rslice[c.rlen..].ptr, space);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                const got: usize = @intCast(rc);
                if (got == 0) {
                    dead = true;
                    break;
                }
                c.rlen += got;
                if (got < space) break;
            },
            .INTR => continue,
            .AGAIN => break,
            else => {
                dead = true;
                break;
            },
        }
    }

    if (!dead or c.rlen > 0) {
        switch (classifyAndMaybeH2(gpa, phase, h2_slot, c, &b.wbuf, rslice, limits, handler, body_buf)) {
            .pending => return !dead,
            .close => {
                destroyH2(gpa, h2_slot);
                phase.* = 0;
                return false;
            },
            .http2 => {
                if (dead or (c.close_after and c.woff >= c.wlen and !c.has_ext_body)) {
                    destroyH2(gpa, h2_slot);
                    phase.* = 0;
                    return false;
                }
                return true;
            },
            .http1 => {},
        }
    } else return false;

    var ext_body: []const u8 = "";
    const step = conn_mod.processBuffer(
        rslice,
        &c.rlen,
        &b.wbuf,
        &c.wlen,
        body_buf,
        limits,
        handler,
        use_fast,
        &c.sent_continue,
        &ext_body,
    );
    if (!step.keep_open) c.close_after = true;
    if (ext_body.len > 0) {
        ext.slice = ext_body;
        ext.off = 0;
        c.has_ext_body = true;
    }

    // If the large message finished or left <= read_cap bytes, demote back to b.rbuf
    if ((c.using_worker_stream or c.extra_stream_buf != null) and c.rlen <= read_cap) {
        if (c.rlen > 0 and !c.close_after) {
            @memcpy(b.rbuf[0..c.rlen], rslice[0..c.rlen]);
        }
        cleanupConnStream(gpa, slot, c, stream_owner);
    }

    return !dead;
}

pub fn flushWrites(c: *ConnMeta, wbuf: *[write_cap]u8, ext: *ExtBody) bool {
    if (!c.has_ext_body) {
        while (c.woff < c.wlen) {
            const slice = wbuf[c.woff..c.wlen];
            const rc = posix.system.write(c.fd, slice.ptr, slice.len);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    c.woff += @intCast(rc);
                },
                .INTR => continue,
                .AGAIN => return true,
                else => return false,
            }
        }
        c.woff = 0;
        c.wlen = 0;
        return true;
    }

    while (c.woff < c.wlen or ext.off < ext.slice.len) {
        var iov: [2]posix.iovec_const = undefined;
        var iov_len: usize = 0;
        if (c.woff < c.wlen) {
            const head_slice = wbuf[c.woff..c.wlen];
            iov[iov_len] = .{ .base = head_slice.ptr, .len = head_slice.len };
            iov_len += 1;
        }
        if (ext.off < ext.slice.len) {
            const body_slice = ext.slice[ext.off..];
            iov[iov_len] = .{ .base = body_slice.ptr, .len = body_slice.len };
            iov_len += 1;
        }
        const rc = posix.system.writev(c.fd, &iov, @intCast(iov_len));
        switch (posix.errno(rc)) {
            .SUCCESS => {
                var written: usize = @intCast(rc);
                if (c.woff < c.wlen) {
                    const head_rem = c.wlen - c.woff;
                    const take = @min(written, head_rem);
                    c.woff += take;
                    written -= take;
                }
                if (written > 0 and ext.off < ext.slice.len) {
                    ext.off += written;
                }
            },
            .INTR => continue,
            .AGAIN => return true,
            else => return false,
        }
    }
    c.woff = 0;
    c.wlen = 0;
    ext.slice = "";
    ext.off = 0;
    c.has_ext_body = false;
    return true;
}

pub const udp_scratch_len = 65535;
const udp_conn_cap = 256;
const udp_map_cap = 512;

/// One worker's UDP socket, datagram scratch, and connection-id map.
pub const UdpSlot = struct {
    fd: posix.fd_t = -1,
    gpa: std.mem.Allocator = undefined,
    scratch: []u8 = &.{},
    reply: []u8 = &.{},
    copy: []u8 = &.{},
    plain: []u8 = &.{},
    conns: []?*quic.QuicConn = &.{},
    conn_count: u16 = 0,
    map_cid: [][20]u8 = &.{},
    map_cid_len: []u8 = &.{},
    map_idx: []u16 = &.{},
    map_used: usize = 0,
    map_mu: std.c.pthread_mutex_t = .{},
    /// Which fan-out worker owns each connection slot. Used only when `fans` is set.
    home: [udp_conn_cap]u8 = [_]u8{0} ** udp_conn_cap,
    inflight: [udp_conn_cap]u8 = [_]u8{0} ** udp_conn_cap,
    closing: [udp_conn_cap]bool = [_]bool{false} ** udp_conn_cap,
    rr: u8 = 0,
    fans: ?*FanState = null,
    /// Wiped connection objects kept for the next handshake so each one is not a fresh mapping.
    spare: [32]?*quic.QuicConn = [_]?*quic.QuicConn{null} ** 32,
    spare_len: usize = 0,

    pub fn init(gpa: std.mem.Allocator, fd: posix.fd_t) !UdpSlot {
        const scratch = try gpa.alloc(u8, udp_scratch_len);
        errdefer gpa.free(scratch);
        const reply = try gpa.alloc(u8, 8192);
        errdefer gpa.free(reply);
        const copy = try gpa.alloc(u8, 4096);
        errdefer gpa.free(copy);
        const plain = try gpa.alloc(u8, 8192);
        errdefer gpa.free(plain);
        const conns = try gpa.alloc(?*quic.QuicConn, udp_conn_cap);
        errdefer gpa.free(conns);
        @memset(conns, null);
        const map_cid = try gpa.alloc([20]u8, udp_map_cap);
        errdefer gpa.free(map_cid);
        const map_cid_len = try gpa.alloc(u8, udp_map_cap);
        errdefer gpa.free(map_cid_len);
        @memset(map_cid_len, 0);
        const map_idx = try gpa.alloc(u16, udp_map_cap);
        return .{
            .fd = fd,
            .gpa = gpa,
            .scratch = scratch,
            .reply = reply,
            .copy = copy,
            .plain = plain,
            .conns = conns,
            .map_cid = map_cid,
            .map_cid_len = map_cid_len,
            .map_idx = map_idx,
        };
    }

    pub fn deinit(self: *UdpSlot) void {
        stopFans(self);
        if (self.scratch.len == 0) return;
        var i: usize = 0;
        while (i < self.conn_count) : (i += 1) {
            if (self.conns[i]) |conn| quic.destroy(self.gpa, conn);
            self.conns[i] = null;
        }
        while (self.spare_len > 0) {
            self.spare_len -= 1;
            quic.destroy(self.gpa, self.spare[self.spare_len].?);
        }
        self.gpa.free(self.scratch);
        self.gpa.free(self.reply);
        self.gpa.free(self.copy);
        self.gpa.free(self.plain);
        self.gpa.free(self.conns);
        self.gpa.free(self.map_cid);
        self.gpa.free(self.map_cid_len);
        self.gpa.free(self.map_idx);
        self.scratch = &.{};
        self.conn_count = 0;
        self.map_used = 0;
    }

    /// Drain every datagram already queued, then demux on the destination connection id.
    pub fn pump(self: *UdpSlot, srv: *Server) void {
        if (self.fd < 0 or self.scratch.len == 0 or !srv.limits.http3) return;
        ensureFans(self, srv);
        while (true) {
            var src: posix.sockaddr.in = undefined;
            var slen: posix.socklen_t = @sizeOf(posix.sockaddr.in);
            const rc = posix.system.recvfrom(self.fd, self.scratch.ptr, self.scratch.len, 0, @ptrCast(&src), &slen);
            if (posix.errno(rc) != .SUCCESS) return;
            const n: usize = @intCast(rc);
            if (n == 0) continue;
            const dgram = self.scratch[0..n];
            if (self.fans == null) {
                self.handleDatagram(srv, dgram, src, slen, self.reply, self.copy, self.plain);
            } else {
                dispatch(self, srv, dgram, src, slen);
            }
        }
    }

    fn handleDatagram(
        self: *UdpSlot,
        srv: *Server,
        dgram: []const u8,
        src: posix.sockaddr.in,
        slen: posix.socklen_t,
        reply: []u8,
        copy: []u8,
        plain: []u8,
    ) void {
        const dcid = destinationCid(dgram) orelse return;
        var conn = self.find(dcid);
        if (conn == null) {
            if (quic.negotiateVersion(dgram, reply)) |vn| {
                if (vn != 0) {
                    _ = posix.system.sendto(self.fd, reply.ptr, vn, 0, @ptrCast(&src), slen);
                }
                return;
            }
            if (!isNewInitial(dgram)) return;
            conn = self.spawn(&srv.http3_identity) orelse return;
            _ = self.remember(conn.?, dcid);
        }
        self.finishConn(srv, conn.?, dgram, src, slen, reply, copy, plain);
    }

    fn finishConn(
        self: *UdpSlot,
        srv: *Server,
        c: *quic.QuicConn,
        dgram: []const u8,
        src: posix.sockaddr.in,
        slen: posix.socklen_t,
        reply: []u8,
        copy: []u8,
        plain: []u8,
    ) void {
        const flight = quic.recvDatagram(c, .{
            .addr = addrBits(src),
            .port = src.port,
            .idle_timeout_ms = srv.limits.idle_timeout_ms,
        }, dgram, reply) catch 0;
        if (c.discard) {
            if (flight != 0) {
                _ = posix.system.sendto(self.fd, reply.ptr, flight, 0, @ptrCast(&src), slen);
            }
            _ = std.c.pthread_mutex_lock(&self.map_mu);
            if (self.fans == null) {
                self.release(c);
            } else if (self.indexOf(c)) |i| {
                self.inflight[i] -|= 1;
                self.closing[i] = true;
                if (self.inflight[i] == 0) self.release(c);
            }
            _ = std.c.pthread_mutex_unlock(&self.map_mu);
            return;
        }
        var total: usize = flight;
        if ((dgram[0] & 0x80) == 0 and c.handshake_done) {
            total += replyApplication(c, dgram, srv, flight, reply, copy, plain);
        }
        _ = std.c.pthread_mutex_lock(&self.map_mu);
        _ = self.remember(c, &c.local_cid);
        if (c.original_dcid.len != 0) _ = self.remember(c, c.original_dcid.slice());
        // A finished response leaves the connection in place so the next datagram
        // on this connection id can carry another request. Discard, idle expiry,
        // and server stop are what free the slot.
        if (self.fans == null) {
            if (c.discard) self.release(c);
        } else if (self.indexOf(c)) |i| {
            self.inflight[i] -|= 1;
            if (c.discard) self.closing[i] = true;
            if (self.closing[i] and self.inflight[i] == 0) self.release(c);
        }
        _ = std.c.pthread_mutex_unlock(&self.map_mu);
        if (total != 0) {
            _ = posix.system.sendto(self.fd, reply.ptr, total, 0, @ptrCast(&src), slen);
        }
    }

    fn replyApplication(c: *quic.QuicConn, dgram: []const u8, srv: *Server, at: usize, reply: []u8, copy: []u8, plain: []u8) usize {
        if (!c.levels[2].installed or c.peer_cid_count == 0) return 0;
        if (dgram.len > copy.len or at >= reply.len) return 0;
        @memcpy(copy[0..dgram.len], dgram);
        const opened = quic.openShortPayload(copy[0..dgram.len], 8, c.levels[2].client, plain) catch return 0;
        const payload = plain[0..opened.payload_len];
        if (quic.closesConnection(payload)) c.discard = true;
        var frames: [8192]u8 = undefined;
        const framed = h3.serve(c, srv.limits, payload, srv.handler, &frames) catch return 0;
        if (framed == 0) return 0;
        h3.releaseAnswered(c);
        const pn = c.spaces[2].next_send;
        const n = quic.writeShortPacket(reply[at..], c.peer_cids[0].slice(), frames[0..framed], c.levels[2].server, pn) catch return 0;
        c.spaces[2].next_send = pn + 1;
        return n;
    }

    fn spawn(self: *UdpSlot, identity: *const quic_tls.Identity) ?*quic.QuicConn {
        const idx = self.freeSlot() orelse return null;
        const conn = blk: {
            if (self.spare_len > 0) {
                self.spare_len -= 1;
                break :blk self.spare[self.spare_len].?;
            }
            break :blk quic.create(self.gpa) catch return null;
        };
        var cid: [8]u8 = undefined;
        var seed: [32]u8 = undefined;
        var rnd: [32]u8 = undefined;
        quic.randomBytes(&cid);
        quic.randomBytes(&seed);
        quic.randomBytes(&rnd);
        quic.startServer(conn, identity, cid, seed, rnd) catch {
            quic.destroy(self.gpa, conn);
            return null;
        };
        self.conns[idx] = conn;
        _ = self.remember(conn, &cid);
        return conn;
    }

    fn freeSlot(self: *UdpSlot) ?u16 {
        var i: usize = 0;
        while (i < self.conn_count) : (i += 1) {
            if (self.conns[i] == null) return @intCast(i);
        }
        if (self.conn_count >= self.conns.len) return null;
        const idx: u16 = self.conn_count;
        self.conn_count += 1;
        return idx;
    }

    fn release(self: *UdpSlot, conn: *quic.QuicConn) void {
        const idx = self.indexOf(conn) orelse return;
        var i: usize = 0;
        while (i < self.map_used) {
            if (self.map_idx[i] != idx) {
                i += 1;
                continue;
            }
            self.map_used -= 1;
            const last = self.map_used;
            self.map_idx[i] = self.map_idx[last];
            self.map_cid_len[i] = self.map_cid_len[last];
            self.map_cid[i] = self.map_cid[last];
            self.map_cid_len[last] = 0;
        }
        self.conns[idx] = null;
        self.inflight[idx] = 0;
        self.closing[idx] = false;
        if (self.spare_len < self.spare.len) {
            conn.wipe();
            self.spare[self.spare_len] = conn;
            self.spare_len += 1;
        } else quic.destroy(self.gpa, conn);
    }

    fn find(self: *UdpSlot, cid: []const u8) ?*quic.QuicConn {
        var i: usize = 0;
        while (i < self.map_used) : (i += 1) {
            if (self.map_cid_len[i] != cid.len) continue;
            if (!std.mem.eql(u8, self.map_cid[i][0..cid.len], cid)) continue;
            return self.conns[self.map_idx[i]];
        }
        return null;
    }

    fn remember(self: *UdpSlot, conn: *quic.QuicConn, cid: []const u8) bool {
        if (cid.len == 0 or cid.len > 20) return false;
        if (self.find(cid) != null) return true;
        if (self.map_used >= self.map_idx.len) return false;
        const idx = self.indexOf(conn) orelse return false;
        const i = self.map_used;
        self.map_cid_len[i] = @intCast(cid.len);
        @memcpy(self.map_cid[i][0..cid.len], cid);
        self.map_idx[i] = idx;
        self.map_used += 1;
        return true;
    }

    fn indexOf(self: *UdpSlot, conn: *quic.QuicConn) ?u16 {
        var i: usize = 0;
        while (i < self.conn_count) : (i += 1) {
            if (self.conns[i] == conn) return @intCast(i);
        }
        return null;
    }
};

const fan_queue_cap = 32;
const fan_job_cap = 4096;

const FanJob = struct {
    conn: *quic.QuicConn,
    src: posix.sockaddr.in,
    slen: posix.socklen_t,
    n: u16,
    bytes: [fan_job_cap]u8,
};

const FanQ = struct {
    mu: std.c.pthread_mutex_t = .{},
    cv: std.c.pthread_cond_t = .{},
    slots: [fan_queue_cap]FanJob = undefined,
    head: u8 = 0,
    len: u8 = 0,
};

const FanState = struct {
    stop: std.atomic.Value(bool) = .init(false),
    threads: []std.Thread,
    qs: []FanQ,
};

fn fanMain(slot: *UdpSlot, q: *FanQ, srv: *Server) void {
    var reply: [8192]u8 = undefined;
    var copy: [4096]u8 = undefined;
    var plain: [8192]u8 = undefined;
    const fans = slot.fans orelse return;
    while (true) {
        _ = std.c.pthread_mutex_lock(&q.mu);
        while (q.len == 0 and !fans.stop.load(.acquire)) _ = std.c.pthread_cond_wait(&q.cv, &q.mu);
        if (q.len == 0 and fans.stop.load(.acquire)) {
            _ = std.c.pthread_mutex_unlock(&q.mu);
            return;
        }
        const job = q.slots[q.head];
        q.head = @intCast((@as(usize, q.head) + 1) % fan_queue_cap);
        q.len -= 1;
        _ = std.c.pthread_cond_signal(&q.cv);
        _ = std.c.pthread_mutex_unlock(&q.mu);
        slot.finishConn(srv, job.conn, job.bytes[0..job.n], job.src, job.slen, &reply, &copy, &plain);
    }
}

fn ensureFans(self: *UdpSlot, srv: *Server) void {
    if (self.fans != null or builtin.os.tag == .linux or srv.worker_count <= 1) return;
    const n = @min(srv.worker_count, 12);
    const qs = self.gpa.alloc(FanQ, n) catch return;
    for (qs) |*q| q.* = .{};
    const threads = self.gpa.alloc(std.Thread, n) catch {
        self.gpa.free(qs);
        return;
    };
    const fans = self.gpa.create(FanState) catch {
        self.gpa.free(threads);
        self.gpa.free(qs);
        return;
    };
    fans.* = .{ .threads = threads, .qs = qs };
    self.fans = fans;
    var started: usize = 0;
    for (threads, qs) |*th, *q| {
        th.* = std.Thread.spawn(.{}, fanMain, .{ self, q, srv }) catch break;
        started += 1;
    }
    if (started != n) {
        fans.stop.store(true, .release);
        for (qs) |*q| {
            _ = std.c.pthread_mutex_lock(&q.mu);
            _ = std.c.pthread_cond_broadcast(&q.cv);
            _ = std.c.pthread_mutex_unlock(&q.mu);
        }
        for (threads[0..started]) |th| th.join();
        self.fans = null;
        self.gpa.destroy(fans);
        self.gpa.free(threads);
        self.gpa.free(qs);
        return;
    }
}

fn stopFans(self: *UdpSlot) void {
    const fans = self.fans orelse return;
    fans.stop.store(true, .release);
    for (fans.qs) |*q| {
        _ = std.c.pthread_mutex_lock(&q.mu);
        _ = std.c.pthread_cond_broadcast(&q.cv);
        _ = std.c.pthread_mutex_unlock(&q.mu);
    }
    for (fans.threads) |th| th.join();
    self.gpa.free(fans.threads);
    self.gpa.free(fans.qs);
    self.gpa.destroy(fans);
    self.fans = null;
}

fn dispatch(self: *UdpSlot, srv: *Server, dgram: []const u8, src: posix.sockaddr.in, slen: posix.socklen_t) void {
    if (dgram.len > fan_job_cap) {
        self.handleDatagram(srv, dgram, src, slen, self.reply, self.copy, self.plain);
        return;
    }
    while (true) {
        _ = std.c.pthread_mutex_lock(&self.map_mu);
        const dcid = destinationCid(dgram) orelse {
            _ = std.c.pthread_mutex_unlock(&self.map_mu);
            return;
        };
        var conn = self.find(dcid);
        if (conn == null) {
            if (quic.negotiateVersion(dgram, self.reply)) |vn| {
                _ = std.c.pthread_mutex_unlock(&self.map_mu);
                if (vn != 0) {
                    _ = posix.system.sendto(self.fd, self.reply.ptr, vn, 0, @ptrCast(&src), slen);
                }
                return;
            }
            if (!isNewInitial(dgram)) {
                _ = std.c.pthread_mutex_unlock(&self.map_mu);
                return;
            }
            conn = self.spawn(&srv.http3_identity) orelse {
                _ = std.c.pthread_mutex_unlock(&self.map_mu);
                return;
            };
            _ = self.remember(conn.?, dcid);
            const idx = self.indexOf(conn.?) orelse {
                _ = std.c.pthread_mutex_unlock(&self.map_mu);
                return;
            };
            const fans = self.fans.?;
            self.home[idx] = @intCast(self.rr % fans.qs.len);
            self.rr +%= 1;
        }
        const idx = self.indexOf(conn.?) orelse {
            _ = std.c.pthread_mutex_unlock(&self.map_mu);
            return;
        };
        const q = &self.fans.?.qs[self.home[idx]];
        _ = std.c.pthread_mutex_lock(&q.mu);
        if (q.len == fan_queue_cap) {
            _ = std.c.pthread_mutex_unlock(&q.mu);
            _ = std.c.pthread_mutex_unlock(&self.map_mu);
            _ = std.c.pthread_mutex_lock(&q.mu);
            while (q.len == fan_queue_cap) _ = std.c.pthread_cond_wait(&q.cv, &q.mu);
            _ = std.c.pthread_mutex_unlock(&q.mu);
            continue;
        }
        const at: u8 = @intCast((@as(usize, q.head) + q.len) % fan_queue_cap);
        q.slots[at] = .{
            .conn = conn.?,
            .src = src,
            .slen = slen,
            .n = @intCast(dgram.len),
            .bytes = undefined,
        };
        @memcpy(q.slots[at].bytes[0..dgram.len], dgram);
        q.len += 1;
        self.inflight[idx] +|= 1;
        _ = std.c.pthread_cond_signal(&q.cv);
        _ = std.c.pthread_mutex_unlock(&q.mu);
        _ = std.c.pthread_mutex_unlock(&self.map_mu);
        return;
    }
}

fn destinationCid(dgram: []const u8) ?[]const u8 {
    if (dgram.len < 1) return null;
    if ((dgram[0] & 0x80) == 0) {
        if (dgram.len < 9) return null;
        return dgram[1..9];
    }
    const hdr = quic.peekLong(dgram) catch return null;
    if (hdr.dcid.len == 0 or hdr.dcid.len > 20) return null;
    return hdr.dcid;
}

fn isNewInitial(dgram: []const u8) bool {
    const hdr = quic.peekLong(dgram) catch return false;
    return hdr.kind == .initial and hdr.version == quic.version_1 and hdr.dcid.len == 8 and hdr.scid.len == 8;
}

fn addrBits(src: posix.sockaddr.in) u32 {
    return @bitCast(src.addr);
}
