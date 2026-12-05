const builtin = @import("builtin");
const std = @import("std");
const posix = std.posix;

const conn_mod = @import("conn.zig");
const h2 = @import("h2.zig");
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
    /// or `error.AddressInUse` if the address/port cannot be bound.
    pub fn listen(self: *Server) !void {
        if (self.bound_lfd >= 0) return;
        ignoreSigpipe();

        const ip4 = std.Io.net.Ip4Address.parse(self.address_text, self.port) catch return error.BadAddress;
        const addr: posix.sockaddr.in = .{
            .port = std.mem.nativeToBig(u16, ip4.port),
            .addr = @bitCast(ip4.bytes),
        };
        const lfd = bindListener(addr) orelse return error.AddressInUse;
        self.bound_lfd = lfd;
        self.bound_addr = addr;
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
