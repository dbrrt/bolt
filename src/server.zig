const builtin = @import("builtin");
const std = @import("std");
const posix = std.posix;

const conn_mod = @import("conn.zig");
const h2 = @import("h2.zig");
const h3 = @import("h3.zig");
const quic = @import("quic.zig");
const quic_link = @import("quic_link.zig");
const quic_tls = @import("quic_tls.zig");
const tls_mod = @import("tls.zig");
const ws = @import("ws.zig");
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

/// Compact connection metadata (72 bytes on 64-bit targets) separated from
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
    /// io_uring: recv and send operations submitted whose completion has not been read yet.
    pending: u8 = 0,
    /// io_uring: the connection is over but `pending` operations still hold the socket.
    closing: bool = false,
    /// Requests or HTTP/2 output are held back until the waiting output has been sent.
    output_full: bool = false,
    /// kqueue: the read filter is disabled because `inputBlocked` was true.
    read_paused: bool = false,
    /// TLS: bytes at the start of `wbuf` that are already records.
    sealed: u16 = 0,

    pub inline fn hasPendingWrite(self: *const ConnMeta) bool {
        return self.woff < self.wlen or self.has_ext_body;
    }

    /// Reads stop while this is true, so responses stay in order and the buffers bounded.
    pub inline fn inputBlocked(self: *const ConnMeta) bool {
        return self.output_full or self.has_ext_body;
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
    /// Set when `slice` is a copy that has to be freed.
    owner: ?std.mem.Allocator = null,

    pub fn drop(self: *ExtBody) void {
        if (self.owner) |gpa| gpa.free(self.slice);
        self.* = .{};
    }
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
        for (self.metas, self.exts) |c, *ext| {
            ext.drop();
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

/// 1-RTT payload for a connection whose ALPN is not `h3`. Write QUIC frames into `out` and return how many bytes.
/// Other connections are reached with `quic.queueFrames`; the worker sends those after this returns.
pub const QuicApp = *const fn (conn: *quic.QuicConn, payload: []const u8, out: []u8) usize;

/// Fired from connection release, before the connection is wiped or freed.
/// The map lock may be held. The callback must not re-enter the UDP slot.
pub const QuicClose = *const fn (conn: *quic.QuicConn) void;

pub const Server = struct {
    address_text: []const u8,
    port: u16,
    handler: conn_mod.Handler,
    limits: conn_mod.Limits = .{},
    /// ALPNs selected in addition to `h3`. A client that offers only `h3` still gets HTTP/3.
    quic_alpn: []const []const u8 = &.{},
    /// Used when the negotiated ALPN is not `h3`. Null closes that connection.
    quic_app: ?QuicApp = null,
    /// Invoked when a QUIC connection leaves the table, while `conn` is still intact.
    quic_close: ?QuicClose = null,
    backend: Backend = .auto,
    stop_flag: std.atomic.Value(bool) = .init(false),
    bound_lfd: posix.fd_t = -1,
    /// UDP socket. Stays `-1` unless `Limits.http3` is set. `listen` does not bind it while HTTP/3 is off.
    udp_fd: posix.fd_t = -1,
    /// Parsed once in `listen` when `http3` is set. Workers share this value.
    http3_identity: quic_tls.Identity = .{},
    /// Parsed once in `listen` when `tls` is set. Separate from the HTTP/3 certificate.
    tls_identity: quic_tls.Identity = .{},
    bound_addr: posix.sockaddr.in = undefined,
    bound_addr6: posix.sockaddr.in6 = undefined,
    listen_ip6: bool = false,
    listen_unix: bool = false,
    unix_path: [104]u8 = undefined,
    unix_path_len: u8 = 0,
    /// Successful TCP accepts. Tests read this to confirm connection reuse.
    accepted: std.atomic.Value(u64) = .init(0),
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
    /// with `error.Crypto` before the socket is bound. A limit this version does
    /// not implement fails with `error.Unsupported` before the socket is bound.
    pub fn listen(self: *Server) !void {
        if (self.bound_lfd >= 0) return;
        if (self.limits.hasUnsupported()) return error.Unsupported;
        if (self.address_text.len > 0 and self.address_text[0] == '/' and self.limits.http3) return error.BadAddress;
        if (self.limits.http3 and self.http3_identity.cert_len == 0) {
            self.http3_identity = try quic_tls.loadIdentity(self.limits.http3_cert_pem, self.limits.http3_key_pem);
        }
        if (self.limits.tls and self.tls_identity.cert_len == 0) {
            self.tls_identity = try quic_tls.loadIdentity(self.limits.tls_cert_pem, self.limits.tls_key_pem);
        }
        ignoreSigpipe();

        self.listen_ip6 = false;
        self.listen_unix = false;
        var lfd: posix.fd_t = -1;
        if (self.address_text.len > 0 and self.address_text[0] == '/') {
            if (self.limits.http3) return error.BadAddress;
            if (self.address_text.len >= self.unix_path.len) return error.BadAddress;
            @memcpy(self.unix_path[0..self.address_text.len], self.address_text);
            self.unix_path_len = @intCast(self.address_text.len);
            self.listen_unix = true;
            lfd = bindUnix(self.unix_path[0..self.unix_path_len]) orelse return error.AddressInUse;
            self.bound_lfd = lfd;
            return;
        }
        if (std.mem.findScalar(u8, self.address_text, ':') != null) {
            const ip6 = std.Io.net.Ip6Address.parse(self.address_text, self.port) catch return error.BadAddress;
            const addr6 = sockaddr6(ip6);
            lfd = bindListener6(addr6, self.limits.dual_stack) orelse return error.AddressInUse;
            var bound6 = addr6;
            if (!localSockAddr6(lfd, &bound6)) {
                _ = posix.system.close(lfd);
                return error.AddressInUse;
            }
            self.listen_ip6 = true;
            self.bound_lfd = lfd;
            self.bound_addr6 = bound6;
            self.bound_addr.port = bound6.port;
            if (!self.limits.http3) return;
            const ufd = bindUdp6(bound6) orelse {
                _ = posix.system.close(lfd);
                self.bound_lfd = -1;
                return error.AddressInUse;
            };
            self.udp_fd = ufd;
            return;
        }
        const ip4 = std.Io.net.Ip4Address.parse(self.address_text, self.port) catch return error.BadAddress;
        const addr: posix.sockaddr.in = .{
            .port = std.mem.nativeToBig(u16, ip4.port),
            .addr = @bitCast(ip4.bytes),
        };
        lfd = bindListener(addr) orelse return error.AddressInUse;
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

/// `zig build test` runs the suite once per backend and names the backend in the environment.
pub fn testBackend() ?Backend {
    if (!builtin.is_test) return null;
    const name = std.c.getenv("BOLT_TEST_BACKEND") orelse return null;
    return std.meta.stringToEnum(Backend, std.mem.span(name)) orelse @panic("unknown BOLT_TEST_BACKEND");
}

fn workerEntry(srv: *Server, worker_id: usize) void {
    const chosen: Backend = switch (testBackend() orelse srv.backend) {
        .auto => switch (builtin.os.tag) {
            .macos => .kqueue,
            .linux => .io_uring,
            else => .poll,
        },
        .poll, .kqueue, .io_uring => |b| b,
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
    if (!socketIsUnix(cfd)) setSockOptInt(cfd, posix.IPPROTO.TCP, posix.TCP.NODELAY, 1);
    if (@hasDecl(posix.SO, "NOSIGPIPE")) {
        setSockOptInt(cfd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, 1);
    }
    return setNonblock(cfd);
}

pub fn bindWorkerListener(srv: *Server) ?posix.fd_t {
    if (srv.listen_unix) return bindUnix(srv.unix_path[0..srv.unix_path_len]);
    if (srv.listen_ip6) return bindListener6(srv.bound_addr6, srv.limits.dual_stack);
    return bindListener(srv.bound_addr);
}

fn sockaddr6(ip6: std.Io.net.Ip6Address) posix.sockaddr.in6 {
    return .{
        .port = std.mem.nativeToBig(u16, ip6.port),
        .flowinfo = 0,
        .addr = ip6.bytes,
        .scope_id = 0,
    };
}

pub fn bindListener6(addr: posix.sockaddr.in6, dual_stack: bool) ?posix.fd_t {
    const rc = posix.system.socket(posix.AF.INET6, posix.SOCK.STREAM, 0);
    if (posix.errno(rc) != .SUCCESS) return null;
    const fd: posix.fd_t = @intCast(rc);
    _ = posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
    setSockOptInt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, 1);
    if (@hasDecl(posix.SO, "REUSEPORT")) setSockOptInt(fd, posix.SOL.SOCKET, posix.SO.REUSEPORT, 1);
    setSockOptInt(fd, posix.IPPROTO.IPV6, ipv6V6Only(), if (dual_stack) 0 else 1);
    if (!setNonblock(fd)) {
        _ = posix.system.close(fd);
        return null;
    }
    if (posix.errno(posix.system.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in6))) != .SUCCESS) {
        _ = posix.system.close(fd);
        return null;
    }
    if (posix.errno(posix.system.listen(fd, 1024)) != .SUCCESS) {
        _ = posix.system.close(fd);
        return null;
    }
    return fd;
}

pub fn bindUdp6(addr: posix.sockaddr.in6) ?posix.fd_t {
    const rc = posix.system.socket(posix.AF.INET6, posix.SOCK.DGRAM, 0);
    if (posix.errno(rc) != .SUCCESS) return null;
    const fd: posix.fd_t = @intCast(rc);
    _ = posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
    setSockOptInt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, 1);
    if (@hasDecl(posix.SO, "REUSEPORT")) setSockOptInt(fd, posix.SOL.SOCKET, posix.SO.REUSEPORT, 1);
    setSockOptInt(fd, posix.IPPROTO.IPV6, ipv6V6Only(), 1);
    if (!setNonblock(fd)) {
        _ = posix.system.close(fd);
        return null;
    }
    if (posix.errno(posix.system.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in6))) != .SUCCESS) {
        _ = posix.system.close(fd);
        return null;
    }
    return fd;
}

pub fn bindUnix(path: []const u8) ?posix.fd_t {
    const rc = posix.system.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
    if (posix.errno(rc) != .SUCCESS) return null;
    const fd: posix.fd_t = @intCast(rc);
    _ = posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
    if (!setNonblock(fd)) {
        _ = posix.system.close(fd);
        return null;
    }
    var addr: posix.sockaddr.un = .{ .family = posix.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    if (path.len >= addr.path.len) {
        _ = posix.system.close(fd);
        return null;
    }
    @memcpy(addr.path[0..path.len], path);
    var zpath: [108]u8 = undefined;
    @memcpy(zpath[0..path.len], path);
    zpath[path.len] = 0;
    _ = posix.system.unlink(@ptrCast(&zpath));
    if (posix.errno(posix.system.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un))) != .SUCCESS) {
        _ = posix.system.close(fd);
        return null;
    }
    if (posix.errno(posix.system.listen(fd, 1024)) != .SUCCESS) {
        _ = posix.system.close(fd);
        return null;
    }
    return fd;
}

fn socketIsUnix(fd: posix.fd_t) bool {
    var addr: posix.sockaddr.un = undefined;
    var len: posix.socklen_t = @sizeOf(posix.sockaddr.un);
    if (posix.errno(posix.system.getsockname(fd, @ptrCast(&addr), &len)) != .SUCCESS) return false;
    return addr.family == posix.AF.UNIX;
}

fn ipv6V6Only() u32 {
    return if (builtin.os.tag == .linux) 26 else 27;
}

fn localSockAddr6(fd: posix.fd_t, addr: *posix.sockaddr.in6) bool {
    var len: posix.socklen_t = @sizeOf(posix.sockaddr.in6);
    const rc = posix.system.getsockname(fd, @ptrCast(addr), &len);
    return posix.errno(rc) == .SUCCESS;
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
    const fd = if (srv.listen_ip6) bindUdp6(srv.bound_addr6) orelse return -1 else bindUdp(srv.bound_addr) orelse return -1;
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

/// Bytes a buffer for one whole request needs. Over TLS there is also room for one more record,
/// since a record is decrypted only when all of it has arrived.
pub fn streamCap(limits: conn_mod.Limits) usize {
    return limits.max_head_len + limits.max_body_len + 64 + if (limits.tls) @as(usize, tls_mod.max_record) else 0;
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
    if (c.rlen + tlsHeld(slot) < read_cap) return &b.rbuf;

    // Promote 16 KiB buffer to the worker's preallocated 1 MiB stream buffer
    if (stream_owner.* == null) {
        @memcpy(stream_buf[0..c.rlen], b.rbuf[0..c.rlen]);
        c.using_worker_stream = true;
        stream_owner.* = slot;
        return stream_buf;
    }

    const eb = gpa.alloc(u8, streamCap(limits)) catch return &b.rbuf;
    @memcpy(eb[0..c.rlen], b.rbuf[0..c.rlen]);
    c.extra_stream_buf = eb;
    return eb;
}

/// How much can be read into `rslice`. The part of a TLS record that is already held becomes
/// plaintext in the same buffer, so its room is left free.
pub inline fn readSpace(slot: usize, c: *const ConnMeta, rslice: []const u8) usize {
    return rslice.len -| c.rlen -| tlsHeld(slot);
}

/// Goes back to the 16 KiB buffer once what is left fits in it.
pub fn demoteStream(
    gpa: std.mem.Allocator,
    slot: usize,
    c: *ConnMeta,
    b: *ConnBufs,
    rslice: []const u8,
    stream_owner: *?usize,
) void {
    if ((c.using_worker_stream or c.extra_stream_buf != null) and c.rlen <= read_cap) {
        if (c.rlen > 0 and !c.close_after) {
            @memcpy(b.rbuf[0..c.rlen], rslice[0..c.rlen]);
        }
        cleanupConnStream(gpa, slot, c, stream_owner);
    }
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
    slot: usize,
    c: *ConnMeta,
    buf: []u8,

    /// Returns how many bytes were taken. Fewer than all means the buffer and the socket are full.
    pub fn put(self: *BufTx, bytes: []const u8) error{Closed}!usize {
        const c = self.c;
        const cap = if (tls_on) self.buf.len - tls_overhead else self.buf.len;
        var off: usize = 0;
        while (off < bytes.len) {
            if (c.wlen >= cap) {
                if (!self.flush()) return error.Closed;
                if (c.wlen >= cap) break;
            }
            const n = @min(cap - c.wlen, bytes.len - off);
            @memcpy(self.buf[c.wlen..][0..n], bytes[off..][0..n]);
            c.wlen += n;
            off += n;
        }
        return off;
    }

    fn flush(self: *BufTx) bool {
        const c = self.c;
        if (!sealOutgoing(self.slot, c, self.buf)) return false;
        // A send in the ring, or one that found the socket full, comes first.
        if (c.write_armed) return true;
        while (c.woff < c.wlen) {
            const slice = self.buf[c.woff..c.wlen];
            const rc = posix.system.write(c.fd, slice.ptr, slice.len);
            switch (posix.errno(rc)) {
                .SUCCESS => c.woff += @intCast(rc),
                .INTR => continue,
                .AGAIN => return true,
                else => return false,
            }
        }
        c.woff = 0;
        c.wlen = 0;
        c.sealed = 0;
        return true;
    }
};

/// Spare HTTP/2 connection objects, per worker thread. One is about 114 KiB, so allocating each
/// from the page allocator maps and unmaps memory for every connection. A spare keeps its pages.
/// Every user fully re-initializes the object with `h2.Conn.init`, and its buffers are only read
/// up to lengths that init resets.
threadlocal var h2_spare: [16]?*h2.Conn = [_]?*h2.Conn{null} ** 16;
threadlocal var h2_spare_len: usize = 0;

pub fn createH2(gpa: std.mem.Allocator) ?*h2.Conn {
    if (h2_spare_len > 0) {
        h2_spare_len -= 1;
        return h2_spare[h2_spare_len];
    }
    return gpa.create(h2.Conn) catch null;
}

pub fn destroyH2(gpa: std.mem.Allocator, slot: *?*h2.Conn) void {
    if (slot.*) |conn| {
        conn.deinit();
        slot.* = null;
        if (h2_spare_len < h2_spare.len) {
            h2_spare[h2_spare_len] = conn;
            h2_spare_len += 1;
        } else gpa.destroy(conn);
    }
}

/// Free this thread's spares. A worker calls it once, when it exits.
pub fn drainH2Spare(gpa: std.mem.Allocator) void {
    while (h2_spare_len > 0) {
        h2_spare_len -= 1;
        if (h2_spare[h2_spare_len]) |conn| gpa.destroy(conn);
        h2_spare[h2_spare_len] = null;
    }
}

/// Plaintext bytes sealed into one TLS record.
const tls_chunk = 4000;
/// Bytes a record adds: header, inner content type and tag.
const tls_record_extra = 22;
/// Space left free in a write buffer so that all of it can still be sealed in place.
const tls_overhead = 128;
comptime {
    std.debug.assert((write_cap / tls_chunk + 1) * tls_record_extra <= tls_overhead);
    std.debug.assert(write_cap <= std.math.maxInt(u16));
}

const WsHold = struct {
    path: [256]u8 = undefined,
    len: u16 = 0,
    live: bool = false,
};

threadlocal var tls_on: bool = false;
threadlocal var tls_broken: bool = false;
threadlocal var tls_id: ?*const quic_tls.Identity = null;
threadlocal var tls_gpa: std.mem.Allocator = std.heap.page_allocator;
threadlocal var tls_table: []?*tls_mod.Session = &.{};
/// Decrypted data of the read being processed.
threadlocal var tls_plain: []u8 = &.{};
threadlocal var ws_table: []WsHold = &.{};
threadlocal var ws_gpa: std.mem.Allocator = std.heap.page_allocator;

/// Allocate the per-worker TLS table. Call once at worker start when `Limits.tls` is set.
pub fn armTls(gpa: std.mem.Allocator, identity: *const quic_tls.Identity, limits: conn_mod.Limits) void {
    tls_on = true;
    tls_id = identity;
    tls_gpa = gpa;
    tls_broken = false;
    if (tls_table.len != 0) return;
    tls_plain = gpa.alloc(u8, streamCap(limits)) catch {
        tls_broken = true;
        return;
    };
    tls_table = gpa.alloc(?*tls_mod.Session, max_dynamic_conns) catch {
        tls_broken = true;
        return;
    };
    @memset(tls_table, null);
}

pub fn disarmTls() void {
    for (tls_table) |*slot| dropTlsPtr(slot);
    if (tls_table.len != 0) tls_gpa.free(tls_table);
    tls_table = &.{};
    if (tls_plain.len != 0) tls_gpa.free(tls_plain);
    tls_plain = &.{};
    if (ws_table.len != 0) ws_gpa.free(ws_table);
    ws_table = &.{};
    tls_on = false;
    tls_broken = false;
    tls_id = null;
}

pub fn dropTls(slot: usize) void {
    if (slot >= tls_table.len) return;
    dropTlsPtr(&tls_table[slot]);
}

fn dropTlsPtr(slot: *?*tls_mod.Session) void {
    if (slot.*) |session| {
        session.deinit();
        tls_gpa.destroy(session);
        slot.* = null;
    }
}

pub fn dropWs(slot: usize) void {
    if (slot < ws_table.len) ws_table[slot].live = false;
}

pub fn swapSide(a: usize, b: usize) void {
    if (a < tls_table.len and b < tls_table.len) {
        const tmp = tls_table[a];
        tls_table[a] = tls_table[b];
        tls_table[b] = tmp;
    }
    if (a < ws_table.len and b < ws_table.len) {
        const tmp = ws_table[a];
        ws_table[a] = ws_table[b];
        ws_table[b] = tmp;
    }
}

fn sessionAt(slot: usize) ?*tls_mod.Session {
    if (slot >= tls_table.len) return null;
    return tls_table[slot];
}

inline fn tlsHeld(slot: usize) usize {
    if (!tls_on) return 0;
    const session = sessionAt(slot) orelse return 0;
    return session.rec_len;
}

fn ensureTls(slot: usize) ?*tls_mod.Session {
    if (tls_id == null or slot >= tls_table.len) return null;
    if (tls_table[slot]) |have| return have;
    const session = tls_gpa.create(tls_mod.Session) catch return null;
    var seed: [32]u8 = undefined;
    var rnd: [32]u8 = undefined;
    quic.randomBytes(&seed);
    quic.randomBytes(&rnd);
    session.* = tls_mod.Session.initServer(tls_id.?, seed, rnd) catch {
        tls_gpa.destroy(session);
        return null;
    };
    tls_table[slot] = session;
    return session;
}

/// Decrypt ciphertext that was appended at `plain_at`. Handshake records are appended to `wbuf`.
pub fn tlsUnwrap(slot: usize, c: *ConnMeta, rbuf: []u8, plain_at: usize, wbuf: []u8) bool {
    if (!tls_on) return true;
    if (tls_broken or plain_at > c.rlen) return false;
    const cipher_len = c.rlen - plain_at;
    var session = sessionAt(slot);
    if (session == null) {
        if (cipher_len == 0) return true;
        if (rbuf[plain_at] != 0x16) return false;
        session = ensureTls(slot);
        if (session == null) return false;
    }
    const pushed = session.?.push(rbuf[plain_at..][0..cipher_len], wbuf[c.wlen..], tls_plain) catch return false;
    if (pushed.plain_len > rbuf.len - plain_at) return false;
    c.wlen += pushed.written;
    c.sealed = @intCast(c.wlen);
    if (pushed.plain_len > 0) {
        @memcpy(rbuf[plain_at..][0..pushed.plain_len], tls_plain[0..pushed.plain_len]);
    }
    c.rlen = plain_at + pushed.plain_len;
    return true;
}

/// Turn the plaintext at the end of `buf` into TLS records, in place.
pub fn sealOutgoing(slot: usize, c: *ConnMeta, buf: []u8) bool {
    if (!tls_on) return true;
    const session = sessionAt(slot) orelse return true;
    if (!session.ready or !session.write_app) return true;
    if (c.sealed >= c.wlen) return true;
    const nplain = c.wlen - c.sealed;
    var copy: [write_cap]u8 = undefined;
    if (nplain > copy.len) return false;
    @memcpy(copy[0..nplain], buf[c.sealed..][0..nplain]);
    var out_pos: usize = c.sealed;
    var in_pos: usize = 0;
    while (in_pos < nplain) {
        const take = @min(@as(usize, tls_chunk), nplain - in_pos);
        if (out_pos >= buf.len) return false;
        const n = session.seal(copy[in_pos..][0..take], buf[out_pos..]) catch return false;
        out_pos += n;
        in_pos += take;
    }
    c.wlen = out_pos;
    c.sealed = @intCast(out_pos);
    return true;
}

/// Fill the empty write buffer with records made from the next part of the external body. A record
/// stays there until the socket has taken all of it, since its sequence number cannot be used again.
fn sealExt(slot: usize, c: *ConnMeta, wbuf: []u8, ext: *ExtBody) bool {
    const session = sessionAt(slot) orelse return false;
    var pos: usize = 0;
    while (ext.off < ext.slice.len and wbuf.len - pos > tls_record_extra) {
        const take = @min(tls_chunk, ext.slice.len - ext.off, wbuf.len - pos - tls_record_extra);
        pos += session.seal(ext.slice[ext.off..][0..take], wbuf[pos..]) catch return false;
        ext.off += take;
    }
    c.woff = 0;
    c.wlen = pos;
    c.sealed = @intCast(pos);
    return true;
}

fn bumpTlsPhase(slot: usize, phase: *u8) void {
    const session = sessionAt(slot) orelse return;
    if (!session.ready) return;
    if (phase.* == 1) phase.* = 4 else if (phase.* == 2) phase.* = 5;
}

pub fn adoptWs(gpa: std.mem.Allocator, slot: usize, path: []const u8) void {
    if (ws_table.len == 0) {
        ws_table = gpa.alloc(WsHold, max_dynamic_conns) catch return;
        ws_gpa = gpa;
        for (ws_table) |*hold| hold.* = .{};
    }
    if (slot >= ws_table.len) return;
    const n = @min(path.len, ws_table[slot].path.len);
    @memcpy(ws_table[slot].path[0..n], path[0..n]);
    ws_table[slot].len = @intCast(n);
    ws_table[slot].live = true;
}

fn wsPath(slot: usize) []const u8 {
    if (slot >= ws_table.len or !ws_table[slot].live) return "/";
    return ws_table[slot].path[0..ws_table[slot].len];
}

pub fn pumpWebSocket(slot: usize, rbuf: []u8, rlen: *usize, wbuf: []u8, wlen: *usize, handler: conn_mod.Handler) bool {
    const step = ws.pump(rbuf, rlen, wbuf, wlen, wsPath(slot), handler);
    return step.keep_open;
}

/// Classifies the first bytes on a connection, or feeds an HTTP/2 connection.
/// `phase` is 0 until classified, then 1 (HTTP/1.1), 2 (HTTP/2), 4 (TLS HTTP/1.1),
/// or 5 (TLS HTTP/2). Phase 5 is not the cleartext blast path. ALPN chooses the
/// protocol; the HTTP/2 preface is still the first decrypted application data.
pub fn classifyAndMaybeH2(
    gpa: std.mem.Allocator,
    slot: usize,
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
    if (phase.* == 1 or phase.* == 4) return .http1;
    if (phase.* == 6) return .http1;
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
                bumpTlsPhase(slot, phase);
                return .http1;
            },
            .http2 => {
                const conn = createH2(gpa) orelse return .close;
                conn.* = h2.Conn.init(limits, handler, &.{});
                conn.gpa = gpa;
                conn.out_gpa = gpa;
                conn.tls = tls_on;
                h2_slot.* = conn;
                phase.* = 2;
                bumpTlsPhase(slot, phase);
            },
        }
    }
    const conn = h2_slot.* orelse return .close;
    var tx = BufTx{ .slot = slot, .c = c, .buf = wbuf };
    if ((phase.* == 2 or phase.* == 5) and conn.preface_got == 0) {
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
            c.output_full = conn.backlogged();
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
    c.output_full = conn.backlogged();
    if (conn.closed) c.close_after = true;
    if (c.close_after and c.wlen == c.woff) return .close;
    return .http2;
}

/// Serve a cleartext HTTP/2 connection straight from its socket.
pub fn blastH2(slot: usize, c: *ConnMeta, b: *ConnBufs, conn: *h2.Conn) bool {
    if (c.inputBlocked()) return true;
    if (!conn.blast(c.fd)) return false;
    return !conn.backlogged() or resumeH2(slot, c, &b.wbuf, conn);
}

fn resumeH2(slot: usize, c: *ConnMeta, wbuf: []u8, conn: *h2.Conn) bool {
    var tx = BufTx{ .slot = slot, .c = c, .buf = wbuf };
    conn.resumeOutput(&tx) catch return false;
    c.output_full = conn.backlogged();
    if (conn.closed) c.close_after = true;
    return sealOutgoing(slot, c, wbuf);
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
    if (c.inputBlocked()) return true;
    var dead = false;
    const plain_at = c.rlen;
    var rslice = activeReadSlice(gpa, slot, c, b, stream_buf, stream_owner, limits);
    while (true) {
        var space = readSpace(slot, c, rslice);
        if (space == 0) {
            rslice = activeReadSlice(gpa, slot, c, b, stream_buf, stream_owner, limits);
            space = readSpace(slot, c, rslice);
            if (space == 0) break;
        }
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

    if (!tlsUnwrap(slot, c, rslice, plain_at, &b.wbuf)) return false;
    if (phase.* == 6) {
        if (!pumpWebSocket(slot, rslice, &c.rlen, &b.wbuf, &c.wlen, handler)) c.close_after = true;
        if (!sealOutgoing(slot, c, &b.wbuf)) return false;
        return !dead and !c.close_after;
    }

    if (!dead or c.rlen > 0) {
        switch (classifyAndMaybeH2(gpa, slot, phase, h2_slot, c, &b.wbuf, rslice, limits, handler, body_buf)) {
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
                demoteStream(gpa, slot, c, b, rslice, stream_owner);
                return true;
            },
            .http1 => {},
        }
    } else return false;

    processHttp1(gpa, slot, c, b, ext, rslice, body_buf, stream_owner, limits, handler, use_fast, phase);
    if (!sealOutgoing(slot, c, &b.wbuf)) return false;
    return !dead;
}

/// Answers the HTTP/1.1 requests in `rslice`, as far as there is room for the responses. Sets
/// `output_full` when requests are left that have to wait for the output to be sent.
pub fn processHttp1(
    gpa: std.mem.Allocator,
    slot: usize,
    c: *ConnMeta,
    b: *ConnBufs,
    ext: *ExtBody,
    rslice: []u8,
    body_buf: []u8,
    stream_owner: *?usize,
    limits: conn_mod.Limits,
    handler: conn_mod.Handler,
    use_fast: bool,
    phase: *u8,
) void {
    const cap: usize = if (tls_on) write_cap - tls_overhead else write_cap;
    if (c.wlen >= cap) {
        c.output_full = c.rlen > 0;
        return;
    }
    var ext_body: []const u8 = "";
    var ext_owned = false;
    const step = conn_mod.processBufferAlloc(
        gpa,
        rslice,
        &c.rlen,
        b.wbuf[0..cap],
        &c.wlen,
        body_buf,
        limits,
        handler,
        use_fast,
        &c.sent_continue,
        &ext_body,
        &ext_owned,
    );
    c.output_full = step.output_full;
    if (!step.keep_open) c.close_after = true;
    if (step.websocket) {
        if (conn_mod.takeWebSocket()) |path| adoptWs(gpa, slot, path);
        phase.* = 6;
        if (c.rlen > 0 and !pumpWebSocket(slot, rslice, &c.rlen, &b.wbuf, &c.wlen, handler)) c.close_after = true;
    }
    if (ext_body.len > 0) {
        ext.* = .{ .slice = ext_body, .owner = if (ext_owned) gpa else null };
        c.has_ext_body = true;
    }

    demoteStream(gpa, slot, c, b, rslice, stream_owner);
}

/// Sends the waiting output. Each time that empties the buffers, the requests or HTTP/2 frames held
/// back by `output_full` are next. Returns `false` if the connection is broken.
pub fn flushAndResume(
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
    h2_conn: ?*h2.Conn,
) bool {
    while (true) {
        if (!flushWrites(slot, c, &b.wbuf, ext)) return false;
        if (c.hasPendingWrite()) {
            // HTTP/2 reads wait for the socket too, since its input produces output.
            if (h2_conn != null) c.output_full = true;
            return true;
        }
        if (!c.output_full) return true;
        if (h2_conn) |conn| {
            if (!resumeH2(slot, c, &b.wbuf, conn)) return false;
            continue;
        }
        const rslice = activeReadSlice(gpa, slot, c, b, stream_buf, stream_owner, limits);
        processHttp1(gpa, slot, c, b, ext, rslice, body_buf, stream_owner, limits, handler, use_fast, phase);
    }
}

/// The next bytes to send, or `null` if they could not be sealed.
pub fn nextOutput(slot: usize, c: *ConnMeta, wbuf: *[write_cap]u8, ext: *ExtBody) ?[]const u8 {
    if (c.woff >= c.wlen and tls_on and ext.off < ext.slice.len) {
        if (!sealExt(slot, c, wbuf, ext)) return null;
    }
    if (c.woff < c.wlen) return wbuf[c.woff..c.wlen];
    return ext.slice[ext.off..];
}

pub fn outputSent(c: *ConnMeta, ext: *ExtBody) void {
    c.woff = 0;
    c.wlen = 0;
    c.sealed = 0;
    ext.drop();
    c.has_ext_body = false;
}

pub fn flushWrites(slot: usize, c: *ConnMeta, wbuf: *[write_cap]u8, ext: *ExtBody) bool {
    if (!sealOutgoing(slot, c, wbuf)) return false;
    if (!c.has_ext_body or tls_on) {
        while (true) {
            while (c.woff < c.wlen) {
                const slice = wbuf[c.woff..c.wlen];
                const rc = posix.system.write(c.fd, slice.ptr, slice.len);
                switch (posix.errno(rc)) {
                    .SUCCESS => c.woff += @intCast(rc),
                    .INTR => continue,
                    .AGAIN => return true,
                    else => return false,
                }
            }
            if (!c.has_ext_body or ext.off >= ext.slice.len) break;
            if (!sealExt(slot, c, wbuf, ext)) return false;
        }
        outputSent(c, ext);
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
    outputSent(c, ext);
    return true;
}

pub const udp_scratch_len = 65535;
const udp_conn_cap = 512;
/// Slots in the connection-id table. A power of two, and at least four times the ids a full worker holds.
const cid_table_cap = 4096;
const cid_table_mask = cid_table_cap - 1;
/// Ids one connection can own: its own, the client's first destination id, and one spare.
const cids_per_conn = 3;
const sweep_interval_ms = 1000;
const reply_cap = 8192;
const max_fans = 12;

const CidEntry = struct {
    cid: [20]u8 = undefined,
    len: u8 = 0,
    idx: u16 = 0,
    hash: u32 = 0,
};

const CidKey = struct {
    cid: [20]u8 = undefined,
    len: u8 = 0,
};

fn hashCid(cid: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(0, cid));
}

/// One worker's UDP socket, datagram scratch, and connection-id table.
pub const UdpSlot = struct {
    fd: posix.fd_t = -1,
    gpa: std.mem.Allocator = undefined,
    scratch: []u8 = &.{},
    reply: []u8 = &.{},
    copy: []u8 = &.{},
    plain: []u8 = &.{},
    conns: []?*quic.QuicConn = &.{},
    conn_count: u16 = 0,
    /// Open-addressed table keyed by connection id. Deletion shifts entries back, so there are no tombstones.
    cids: []CidEntry = &.{},
    cid_count: usize = 0,
    /// The ids each connection slot put in `cids`, so freeing the slot removes exactly those.
    slot_keys: [][cids_per_conn]CidKey = &.{},
    slot_key_count: [udp_conn_cap]u8 = [_]u8{0} ** udp_conn_cap,
    free_stack: [udp_conn_cap]u16 = undefined,
    free_len: usize = 0,
    next_sweep_ms: i64 = 0,
    map_mu: std.c.pthread_mutex_t = .{},
    /// Which fan-out worker owns each connection slot. Used only when `fans` is set.
    home: [udp_conn_cap]u8 = [_]u8{0} ** udp_conn_cap,
    inflight: [udp_conn_cap]u8 = [_]u8{0} ** udp_conn_cap,
    closing: [udp_conn_cap]bool = [_]bool{false} ** udp_conn_cap,
    rr: u8 = 0,
    fans: ?*FanState = null,
    /// When each connection slot needs its recovery timer, in monotonic milliseconds. 0 means never.
    due: [udp_conn_cap]i64 = [_]i64{0} ** udp_conn_cap,
    /// The earliest `due` of each owner. Only the owner touches its entry. Entry 0 is the worker when there are no fans.
    wake: [max_fans]i64 = [_]i64{0} ** max_fans,
    /// Wiped connection objects kept for the next handshake so each one is not a fresh mapping.
    spare: [32]?*quic.QuicConn = [_]?*quic.QuicConn{null} ** 32,
    spare_len: usize = 0,
    send_seen: u32 = 0,
    on_close: ?QuicClose = null,
    pub fn init(gpa: std.mem.Allocator, fd: posix.fd_t) !UdpSlot {
        const scratch = try gpa.alloc(u8, udp_scratch_len);
        errdefer gpa.free(scratch);
        const reply = try gpa.alloc(u8, reply_cap);
        errdefer gpa.free(reply);
        const copy = try gpa.alloc(u8, 4096);
        errdefer gpa.free(copy);
        const plain = try gpa.alloc(u8, 8192);
        errdefer gpa.free(plain);
        const conns = try gpa.alloc(?*quic.QuicConn, udp_conn_cap);
        errdefer gpa.free(conns);
        @memset(conns, null);
        const cids = try gpa.alloc(CidEntry, cid_table_cap);
        errdefer gpa.free(cids);
        for (cids) |*e| e.len = 0;
        const slot_keys = try gpa.alloc([cids_per_conn]CidKey, udp_conn_cap);
        errdefer gpa.free(slot_keys);
        return .{
            .fd = fd,
            .gpa = gpa,
            .scratch = scratch,
            .reply = reply,
            .copy = copy,
            .plain = plain,
            .conns = conns,
            .cids = cids,
            .slot_keys = slot_keys,
        };
    }

    pub fn deinit(self: *UdpSlot) void {
        stopFans(self);
        if (self.scratch.len == 0) return;
        var i: usize = 0;
        while (i < self.conn_count) : (i += 1) {
            const conn = self.conns[i] orelse continue;
            self.conns[i] = null;
            if (self.on_close) |hook| hook(conn);
            quic.destroy(self.gpa, conn);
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
        self.gpa.free(self.cids);
        self.gpa.free(self.slot_keys);
        self.scratch = &.{};
        self.conn_count = 0;
        self.cid_count = 0;
    }

    /// The map lock only matters when fan-out threads share the table. Without them it is skipped.
    inline fn lock(self: *UdpSlot) void {
        if (self.fans != null) _ = std.c.pthread_mutex_lock(&self.map_mu);
    }

    inline fn unlock(self: *UdpSlot) void {
        if (self.fans != null) _ = std.c.pthread_mutex_unlock(&self.map_mu);
    }

    /// Drain every datagram already queued, then demux on the destination connection id.
    pub fn pump(self: *UdpSlot, srv: *Server) void {
        self.on_close = srv.quic_close;
        if (self.fd < 0 or self.scratch.len == 0 or !srv.limits.http3) return;
        ensureFans(self, srv);
        self.maybeSweep(monotonicMs());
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
                if (vn != 0) _ = posix.system.sendto(self.fd, reply.ptr, vn, 0, @ptrCast(&src), slen);
                return;
            }
            if (!isNewInitial(dgram)) return;
            conn = self.spawn(srv) orelse return;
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
            if (flight != 0) _ = posix.system.sendto(self.fd, reply.ptr, flight, 0, @ptrCast(&src), slen);
            self.lock();
            if (self.fans == null) {
                self.release(c);
            } else if (self.indexOf(c)) |i| {
                self.inflight[i] -|= 1;
                self.closing[i] = true;
                if (self.inflight[i] == 0) self.release(c);
            }
            self.unlock();
            return;
        }
        if (c.handshake_done and c.link.gpa == null and c.isHttp3()) {
            c.link.gpa = std.heap.smp_allocator;
            c.link.setPeer(c.hs.peer_max_data, c.hs.peer_max_stream, c.hs.peer_max_uni);
            // HANDSHAKE_DONE. RFC 9001 section 4.1.2.
            c.link.blob = &.{0x1e};
            c.link.blob_due = true;
        }
        const src_addr = addrBits(src);
        const on_path = c.path.verified and src_addr == c.path.addr and src.port == c.path.port;
        var total: usize = flight;
        if ((dgram[0] & 0x80) == 0 and c.handshake_done and on_path) {
            total += replyApplication(c, dgram, srv, flight, reply, copy, plain);
        }
        if (c.early_plain_len > 0 and c.handshake_done and on_path) {
            const early = c.early_plain[0..c.early_plain_len];
            total += replyPayload(c, early, srv, total, reply);
            c.early_plain_len = 0;
        }
        if (total != 0) _ = posix.system.sendto(self.fd, reply.ptr, total, 0, @ptrCast(&src), slen);
        if (!c.discard) self.flushLink(c, monotonicMs());
        self.lock();
        _ = self.remember(c, &c.local_cid);
        if (c.original_dcid.len != 0) _ = self.remember(c, c.original_dcid.slice());
        if (c.extra_cid_set) _ = self.remember(c, &c.extra_cid);
        // A finished response leaves the connection in place so the next datagram
        // on this connection id can carry another request. Discard, idle expiry,
        // and server stop are what free the slot.
        if (self.fans == null) {
            if (c.discard) self.release(c) else self.noteDue(c);
        } else if (self.indexOf(c)) |i| {
            self.inflight[i] -|= 1;
            if (c.discard) self.closing[i] = true;
            if (self.closing[i] and self.inflight[i] == 0) self.release(c) else self.noteDue(c);
        }
        self.unlock();
        if (srv.quic_app != null) self.flushQueued();
    }

    /// Send what the link may send now on the validated path.
    fn flushLink(self: *UdpSlot, c: *quic.QuicConn, now_ms: i64) void {
        if (c.link.gpa == null or !c.levels[2].installed or c.peer_cid_count == 0 or !c.path.verified) return;
        const dst = posix.sockaddr.in{ .port = c.path.port, .addr = @bitCast(c.path.addr) };
        var pkt: [quic.max_datagram]u8 = undefined;
        while (c.link.nextPacket(c.peer_cids[0].slice(), c.levels[2].server, &c.spaces[2].next_send, now_ms, &pkt)) |n| {
            _ = posix.system.sendto(self.fd, &pkt, n, 0, @ptrCast(&dst), @sizeOf(posix.sockaddr.in));
        }
    }

    /// Record when `c` needs its timer. A blocked response is dropped at the idle deadline. The caller holds the map lock.
    fn noteDue(self: *UdpSlot, c: *quic.QuicConn) void {
        const i = self.indexOf(c) orelse return;
        var at = if (c.handshake_done) c.link.deadline() else quic.flightDeadline(c);
        const idle = c.idle_deadline_ms;
        if (idle != 0 and (at != 0 or c.link.held != 0)) at = if (at == 0) idle else @min(at, idle);
        self.due[i] = at;
        const wake = &self.wake[self.home[i]];
        if (at != 0 and (wake.* == 0 or at < wake.*)) wake.* = at;
    }

    /// Milliseconds until `runTimers` has work for this worker, or null. Fan-out threads wait on their own.
    pub fn waitMs(self: *const UdpSlot) ?i64 {
        if (self.fans != null) return null;
        return self.waitFor(0);
    }

    fn waitFor(self: *const UdpSlot, home: usize) ?i64 {
        const at = self.wake[home];
        if (at == 0) return null;
        return @max(at - monotonicMs(), 0);
    }

    /// Run the due recovery timers of this worker's connections.
    pub fn runTimers(self: *UdpSlot) void {
        if (self.fans == null) self.runTimersOf(0);
    }

    fn runTimersOf(self: *UdpSlot, home: usize) void {
        if (self.wake[home] == 0) return;
        const now = monotonicMs();
        if (now < self.wake[home]) return;
        self.wake[home] = 0;
        self.lock();
        defer self.unlock();
        var i: usize = 0;
        while (i < self.conn_count) : (i += 1) {
            const c = self.conns[i] orelse continue;
            const at = self.due[i];
            if (at == 0 or self.home[i] != home) continue;
            if (now < at) {
                if (self.wake[home] == 0 or at < self.wake[home]) self.wake[home] = at;
                continue;
            }
            // Counted as in flight, so a sweep on another thread leaves the connection alone.
            self.inflight[i] +|= 1;
            self.unlock();
            const gone = quic.idleReapable(c, now) or c.link.rec.pto_count > quic_link.max_probes;
            if (!gone and !c.handshake_done) {
                var flight: [4096]u8 = undefined;
                const n = quic.repeatFlight(c, now, &flight);
                const dst = posix.sockaddr.in{ .port = c.path.port, .addr = @bitCast(c.path.addr) };
                if (n != 0) _ = posix.system.sendto(self.fd, &flight, n, 0, @ptrCast(&dst), @sizeOf(posix.sockaddr.in));
            } else if (!gone) {
                c.link.onTimer(now);
                self.flushLink(c, now);
            }
            self.lock();
            self.inflight[i] -|= 1;
            if (gone) self.closing[i] = true;
            if (self.closing[i] and self.inflight[i] == 0) {
                self.release(c);
            } else if (gone) {
                self.due[i] = 0;
            } else self.noteDue(c);
        }
    }

    fn replyApplication(c: *quic.QuicConn, dgram: []const u8, srv: *Server, at: usize, reply: []u8, copy: []u8, plain: []u8) usize {
        if (!c.levels[2].installed or c.peer_cid_count == 0) return 0;
        if (dgram.len > copy.len or at >= reply.len) return 0;
        @memcpy(copy[0..dgram.len], dgram);
        const opened = quic.openShortNext(copy[0..dgram.len], 8, c.levels[2].client, c.link.recv.next(), plain) catch return 0;
        const payload = plain[0..opened.payload_len];
        if (quic.closesConnection(payload)) c.discard = true;
        if (c.link.gpa != null) {
            if (!c.link.recv.add(opened.packet_number)) {
                // A repeat: the peer missed the ACK.
                c.link.ack_due = true;
                return 0;
            }
            c.link.take(payload, monotonicMs(), c.spaces[2].next_send) catch |e| {
                c.discard = true;
                return sealFrames(c, &.{ 0x1c, if (e == error.Packet) 0x07 else 0x0a, 0x00, 0x00 }, reply[at..]);
            };
        }
        return replyPayload(c, payload, srv, at, reply);
    }

    fn replyPayload(c: *quic.QuicConn, payload: []const u8, srv: *Server, at: usize, reply: []u8) usize {
        if (!c.levels[2].installed or c.peer_cid_count == 0 or at >= reply.len) return 0;
        var frames: [8192]u8 = undefined;
        const framed: usize = if (c.isHttp3()) blk: {
            const n = h3.serve(c, srv.limits, payload, srv.handler, &frames) catch return 0;
            h3.releaseAnswered(c);
            // With the link on, `serve` only writes a CONNECTION_CLOSE here.
            if (n != 0 and c.link.gpa != null) c.discard = true;
            break :blk n;
        } else blk: {
            c.request_done = true;
            const app = srv.quic_app orelse {
                c.discard = true;
                return 0;
            };
            break :blk app(c, payload, &frames);
        };
        if (framed == 0) return 0;
        return sealFrames(c, frames[0..framed], reply[at..]);
    }

    fn sealFrames(c: *quic.QuicConn, frames: []const u8, out: []u8) usize {
        const pn = c.spaces[2].next_send;
        const n = quic.writeShortPacket(out, c.peer_cids[0].slice(), frames, c.levels[2].server, pn) catch return 0;
        c.spaces[2].next_send = pn + 1;
        return n;
    }

    fn flushQueued(self: *UdpSlot) void {
        const epoch = quic.send_epoch.load(.acquire);
        if (epoch == self.send_seen) return;
        var i: usize = 0;
        while (i < self.conn_count) : (i += 1) {
            const c = self.conns[i] orelse continue;
            if (!c.want_send or c.send_len == 0) continue;
            if (!c.levels[2].installed or c.peer_cid_count == 0 or !c.path.verified) continue;
            var pkt: [2048]u8 = undefined;
            const pn = c.spaces[2].next_send;
            const n = quic.writeShortPacket(&pkt, c.peer_cids[0].slice(), c.send_buf[0..c.send_len], c.levels[2].server, pn) catch continue;
            c.spaces[2].next_send = pn + 1;
            c.send_len = 0;
            c.want_send = false;
            const dst = posix.sockaddr.in{
                .port = c.path.port,
                .addr = @bitCast(c.path.addr),
            };
            _ = posix.system.sendto(self.fd, &pkt, n, 0, @ptrCast(&dst), @sizeOf(posix.sockaddr.in));
        }
        self.send_seen = quic.send_epoch.load(.acquire);
    }

    /// Free connections whose idle timer ran out. Runs at most once per `sweep_interval_ms`, and only
    /// when a datagram arrives, so a quiet server keeps its slots until it hears from anyone.
    fn maybeSweep(self: *UdpSlot, now_ms: i64) void {
        if (now_ms < self.next_sweep_ms) return;
        self.next_sweep_ms = now_ms + sweep_interval_ms;
        self.lock();
        defer self.unlock();
        self.sweepIdle(now_ms);
    }

    /// The caller holds the map lock when there is one.
    fn sweepIdle(self: *UdpSlot, now_ms: i64) void {
        var i: usize = 0;
        while (i < self.conn_count) : (i += 1) {
            const c = self.conns[i] orelse continue;
            if (!quic.idleReapable(c, now_ms)) continue;
            if (self.fans == null or self.inflight[i] == 0) {
                self.release(c);
            } else {
                self.closing[i] = true;
            }
        }
    }

    fn spawn(self: *UdpSlot, srv: *Server) ?*quic.QuicConn {
        const idx = self.freeSlot() orelse blk: {
            // Full: a sweep may free the slots of clients that left without a CONNECTION_CLOSE.
            self.sweepIdle(monotonicMs());
            break :blk self.freeSlot() orelse return null;
        };
        const conn = blk: {
            if (self.spare_len > 0) {
                self.spare_len -= 1;
                break :blk self.spare[self.spare_len].?;
            }
            break :blk quic.create(self.gpa) catch {
                self.returnSlot(idx);
                return null;
            };
        };
        // One draw covers the connection id, the key-share seed, and the ServerHello random.
        var rnd: [72]u8 = undefined;
        quic.randomBytes(&rnd);
        quic.startServer(conn, &srv.http3_identity, rnd[0..8].*, rnd[8..40].*, rnd[40..72].*) catch {
            quic.destroy(self.gpa, conn);
            self.returnSlot(idx);
            return null;
        };
        var names: [quic_tls.max_alpn][]const u8 = undefined;
        names[0] = "h3";
        var name_count: usize = 1;
        for (srv.quic_alpn) |name| {
            if (name_count == names.len) break;
            if (name.len == 0 or name.len > quic_tls.max_alpn_len) continue;
            names[name_count] = name;
            name_count += 1;
        }
        conn.hs.setAlpn(names[0..name_count]) catch {};
        conn.want_retry = srv.limits.http3_retry;
        conn.slot = idx;
        self.conns[idx] = conn;
        _ = self.remember(conn, rnd[0..8]);
        return conn;
    }

    fn freeSlot(self: *UdpSlot) ?u16 {
        if (self.free_len > 0) {
            self.free_len -= 1;
            return self.free_stack[self.free_len];
        }
        if (self.conn_count >= self.conns.len) return null;
        const idx: u16 = self.conn_count;
        self.conn_count += 1;
        return idx;
    }

    fn returnSlot(self: *UdpSlot, idx: u16) void {
        self.free_stack[self.free_len] = idx;
        self.free_len += 1;
    }

    fn release(self: *UdpSlot, conn: *quic.QuicConn) void {
        const idx = self.indexOf(conn) orelse return;
        var k: usize = 0;
        while (k < self.slot_key_count[idx]) : (k += 1) {
            const key = &self.slot_keys[idx][k];
            self.removeCid(key.cid[0..key.len]);
        }
        self.slot_key_count[idx] = 0;
        self.conns[idx] = null;
        self.inflight[idx] = 0;
        self.closing[idx] = false;
        self.due[idx] = 0;
        conn.slot = quic.no_slot;
        self.returnSlot(idx);
        if (self.on_close) |hook| hook(conn);
        if (self.spare_len < self.spare.len) {
            conn.wipe();
            self.spare[self.spare_len] = conn;
            self.spare_len += 1;
        } else quic.destroy(self.gpa, conn);
    }

    fn find(self: *UdpSlot, cid: []const u8) ?*quic.QuicConn {
        const at = self.probe(cid, hashCid(cid)) orelse return null;
        return self.conns[self.cids[at].idx];
    }

    /// Table position holding `cid`, or null.
    fn probe(self: *const UdpSlot, cid: []const u8, hash: u32) ?usize {
        var i: usize = hash & cid_table_mask;
        while (true) : (i = (i + 1) & cid_table_mask) {
            const e = &self.cids[i];
            if (e.len == 0) return null;
            if (e.hash == hash and e.len == cid.len and std.mem.eql(u8, e.cid[0..cid.len], cid)) return i;
        }
    }

    fn remember(self: *UdpSlot, conn: *quic.QuicConn, cid: []const u8) bool {
        if (cid.len == 0 or cid.len > 20) return false;
        const hash = hashCid(cid);
        if (self.probe(cid, hash) != null) return true;
        if (self.cid_count >= cid_table_cap / 2) return false;
        const idx = self.indexOf(conn) orelse return false;
        if (self.slot_key_count[idx] >= cids_per_conn) return false;
        var i: usize = hash & cid_table_mask;
        while (self.cids[i].len != 0) i = (i + 1) & cid_table_mask;
        self.cids[i].len = @intCast(cid.len);
        @memcpy(self.cids[i].cid[0..cid.len], cid);
        self.cids[i].idx = idx;
        self.cids[i].hash = hash;
        self.cid_count += 1;
        const key = &self.slot_keys[idx][self.slot_key_count[idx]];
        key.len = @intCast(cid.len);
        @memcpy(key.cid[0..cid.len], cid);
        self.slot_key_count[idx] += 1;
        return true;
    }

    /// Delete `cid` and close the gap so every later entry in its run stays reachable.
    fn removeCid(self: *UdpSlot, cid: []const u8) void {
        var hole = self.probe(cid, hashCid(cid)) orelse return;
        var j = hole;
        while (true) {
            j = (j + 1) & cid_table_mask;
            const e = &self.cids[j];
            if (e.len == 0) break;
            const from_ideal = (j -% (e.hash & cid_table_mask)) & cid_table_mask;
            const from_hole = (j -% hole) & cid_table_mask;
            if (from_ideal >= from_hole) {
                self.cids[hole] = e.*;
                hole = j;
            }
        }
        self.cids[hole].len = 0;
        self.cid_count -= 1;
    }

    fn indexOf(self: *UdpSlot, conn: *quic.QuicConn) ?u16 {
        const i = conn.slot;
        if (i >= self.conn_count or self.conns[i] != conn) return null;
        return i;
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

fn fanMain(slot: *UdpSlot, home: usize, srv: *Server) void {
    var reply: [reply_cap]u8 = undefined;
    var copy: [4096]u8 = undefined;
    var plain: [8192]u8 = undefined;
    const fans = slot.fans orelse return;
    const q = &fans.qs[home];
    while (true) {
        slot.runTimersOf(home);
        const wait = slot.waitFor(home);
        _ = std.c.pthread_mutex_lock(&q.mu);
        while (q.len == 0 and !fans.stop.load(.acquire)) {
            if (wait) |ms| {
                condWaitMs(&q.cv, &q.mu, ms);
                break;
            }
            _ = std.c.pthread_cond_wait(&q.cv, &q.mu);
        }
        if (q.len == 0) {
            _ = std.c.pthread_mutex_unlock(&q.mu);
            if (fans.stop.load(.acquire)) return;
            continue;
        }
        const job = q.slots[q.head];
        q.head = @intCast((@as(usize, q.head) + 1) % fan_queue_cap);
        q.len -= 1;
        _ = std.c.pthread_cond_signal(&q.cv);
        _ = std.c.pthread_mutex_unlock(&q.mu);
        slot.finishConn(srv, job.conn, job.bytes[0..job.n], job.src, job.slen, &reply, &copy, &plain);
    }
}

/// `pthread_cond_timedwait` takes a wall clock time. A clock step only makes one timer early or late.
fn condWaitMs(cv: *std.c.pthread_cond_t, mu: *std.c.pthread_mutex_t, ms: i64) void {
    var ts: posix.timespec = undefined;
    if (posix.errno(posix.system.clock_gettime(.REALTIME, &ts)) != .SUCCESS) return;
    const ns = @as(i64, ts.nsec) + @rem(ms, 1000) * 1_000_000;
    ts.sec += @intCast(@divTrunc(ms, 1000) + @divTrunc(ns, 1_000_000_000));
    ts.nsec = @intCast(@rem(ns, 1_000_000_000));
    _ = std.c.pthread_cond_timedwait(cv, mu, &ts);
}

fn ensureFans(self: *UdpSlot, srv: *Server) void {
    if (self.fans != null or builtin.os.tag == .linux or srv.worker_count <= 1) return;
    const n = @min(srv.worker_count, max_fans);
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
    for (threads, 0..) |*th, i| {
        th.* = std.Thread.spawn(.{}, fanMain, .{ self, i, srv }) catch break;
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
    // `quic.recvDatagram` opens packets up to 2048 bytes, and only a connection's own thread may touch it.
    if (dgram.len > fan_job_cap) return;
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
            conn = self.spawn(srv) orelse {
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

test "release notifies quic_close before the connection is wiped" {
    const gpa = std.testing.allocator;
    var slot = try UdpSlot.init(gpa, -1);
    defer slot.deinit();
    const conn = try quic.create(gpa);
    conn.used = true;
    conn.local_cid = .{ 9, 9, 9, 9, 9, 9, 9, 9 };
    conn.slot = 0;
    slot.conn_count = 1;
    slot.conns[0] = conn;
    const Seen = struct {
        var cid_ok = false;
        fn see(c: *quic.QuicConn) void {
            cid_ok = c.used and c.local_cid[0] == 9;
        }
    };
    Seen.cid_ok = false;
    slot.on_close = Seen.see;
    slot.release(conn);
    try std.testing.expect(Seen.cid_ok);
    try std.testing.expect(slot.conns[0] == null);
    try std.testing.expect(!conn.used);
}
