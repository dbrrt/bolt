const builtin = @import("builtin");
const std = @import("std");
const posix = std.posix;

const conn_mod = @import("conn.zig");

pub const max_conns = 512;
pub const read_cap = 16384;
pub const write_cap = 16384;

pub const Backend = enum {
    auto,
    poll,
    kqueue,
    io_uring,
};

/// Compact connection metadata separated from the 16 KiB I/O buffers so hot
/// event loops stay in L1D cache.
const ConnMeta = struct {
    fd: posix.fd_t = -1,
    rlen: usize = 0,
    woff: usize = 0,
    wlen: usize = 0,
    incomplete_since_ms: i64 = 0,
    close_after: bool = false,
    write_armed: bool = false,
    sent_continue: bool = false,
};

const ConnBufs = struct {
    rbuf: [read_cap]u8 = undefined,
    wbuf: [write_cap]u8 = undefined,
};

pub const Server = struct {
    address_text: []const u8,
    port: u16,
    handler: conn_mod.Handler,
    limits: conn_mod.Limits = .{},
    backend: Backend = .auto,
    stop_flag: std.atomic.Value(bool) = .init(false),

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

    pub fn stop(self: *Server) void {
        self.stop_flag.store(true, .release);
    }

    pub fn run(self: *Server) !void {
        ignoreSigpipe();

        const ip4 = std.Io.net.Ip4Address.parse(self.address_text, self.port) catch return error.BadAddress;
        const addr: posix.sockaddr.in = .{
            .port = std.mem.nativeToBig(u16, ip4.port),
            .addr = @bitCast(ip4.bytes),
        };

        const workers = self.limits.workers orelse @max(1, std.Thread.getCpuCount() catch 4);
        const gpa = std.heap.page_allocator;
        const threads = try gpa.alloc(std.Thread, workers - 1);
        defer gpa.free(threads);

        for (threads) |*th| {
            th.* = try std.Thread.spawn(.{}, workerEntry, .{ self, addr });
        }
        workerEntry(self, addr);
        for (threads) |th| th.join();
    }
};

fn monotonicMs() i64 {
    var ts: posix.timespec = undefined;
    switch (posix.errno(posix.system.clock_gettime(.MONOTONIC, &ts))) {
        .SUCCESS => return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000),
        else => return 0,
    }
}

fn workerEntry(srv: *Server, addr: posix.sockaddr.in) void {
    const chosen: Backend = switch (srv.backend) {
        .auto => switch (builtin.os.tag) {
            .macos => .kqueue,
            .linux => .io_uring,
            else => .poll,
        },
        else => |b| b,
    };

    switch (chosen) {
        .kqueue => if (builtin.os.tag == .macos) runKqueueWorker(srv, addr) else runPollWorker(srv, addr),
        .io_uring => if (builtin.os.tag == .linux) runIoUringWorker(srv, addr) else runPollWorker(srv, addr),
        .poll, .auto => runPollWorker(srv, addr),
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

fn setNonblock(fd: posix.fd_t) bool {
    const fl = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
    if (posix.errno(fl) != .SUCCESS) return false;
    const nonblock_bit: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");
    const rc = posix.system.fcntl(fd, posix.F.SETFL, @as(usize, @intCast(fl)) | nonblock_bit);
    return posix.errno(rc) == .SUCCESS;
}

fn setSockOptInt(fd: posix.fd_t, level: i32, optname: u32, val: c_int) void {
    posix.setsockopt(fd, level, optname, std.mem.asBytes(&val)) catch {};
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

fn runKqueueWorker(srv: *Server, addr: posix.sockaddr.in) void {
    if (builtin.os.tag != .macos) return;

    const lfd = bindListener(addr) orelse return;
    defer _ = posix.system.close(lfd);

    const kq = std.Io.Kqueue.createFileDescriptor() catch return;
    defer _ = posix.system.close(kq);

    const gpa = std.heap.page_allocator;
    const metas = gpa.alloc(ConnMeta, max_conns) catch return;
    defer gpa.free(metas);
    for (metas) |*m| m.* = .{};

    const bufs = gpa.alloc(ConnBufs, max_conns) catch return;
    defer gpa.free(bufs);

    const body_buf = gpa.alloc(u8, srv.limits.max_body_len) catch return;
    defer gpa.free(body_buf);

    var free_slots: [max_conns]usize = undefined;
    var free_len: usize = max_conns;
    for (0..max_conns) |idx| {
        free_slots[idx] = max_conns - 1 - idx;
    }

    const listen_tag: usize = max_conns;
    const add_listen = [1]posix.Kevent{.{
        .ident = @intCast(lfd),
        .filter = std.c.EVFILT.READ,
        .flags = std.c.EV.ADD | std.c.EV.ENABLE,
        .fflags = 0,
        .data = 0,
        .udata = listen_tag,
    }};
    _ = std.Io.Kqueue.kevent(kq, &add_listen, &.{}, null) catch return;

    var events: [128]posix.Kevent = undefined;
    var changes: [128]posix.Kevent = undefined;
    var change_len: usize = 0;
    var incomplete_count: usize = 0;
    const use_fast = (srv.handler == &conn_mod.benchmarkHandler);
    const timeout_ms: i64 = @intCast(srv.limits.idle_timeout_ms);
    const ts_storage: posix.timespec = .{
        .sec = @intCast(@divTrunc(@max(@as(i64, 1), timeout_ms), 1000)),
        .nsec = @intCast(@mod(@max(@as(i64, 1), timeout_ms), 1000) * 1_000_000),
    };

    while (!srv.stop_flag.load(.acquire)) {
        const ts_ptr: ?*const posix.timespec = if (incomplete_count > 0) &ts_storage else null;

        const n = std.Io.Kqueue.kevent(kq, changes[0..change_len], &events, ts_ptr) catch continue;
        change_len = 0;

        for (events[0..n]) |ev| {
            if (ev.udata == listen_tag) {
                while (free_len > 0) {
                    const rc = posix.system.accept(lfd, null, null);
                    if (posix.errno(rc) != .SUCCESS) break;
                    const cfd: posix.fd_t = @intCast(rc);
                    setSockOptInt(cfd, posix.IPPROTO.TCP, posix.TCP.NODELAY, 1);
                    if (@hasDecl(posix.SO, "NOSIGPIPE")) {
                        setSockOptInt(cfd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, 1);
                    }
                    if (!setNonblock(cfd)) {
                        _ = posix.system.close(cfd);
                        continue;
                    }
                    free_len -= 1;
                    const slot = free_slots[free_len];
                    metas[slot] = .{ .fd = cfd };

                    if (change_len == changes.len) {
                        _ = std.Io.Kqueue.kevent(kq, &changes, &.{}, null) catch {};
                        change_len = 0;
                    }
                    changes[change_len] = .{
                        .ident = @intCast(cfd),
                        .filter = std.c.EVFILT.READ,
                        .flags = std.c.EV.ADD | std.c.EV.ENABLE,
                        .fflags = 0,
                        .data = 0,
                        .udata = slot,
                    };
                    change_len += 1;
                }
                continue;
            }

            const slot = ev.udata;
            const c = &metas[slot];
            if (c.fd < 0) continue;
            const b = &bufs[slot];

            var dead = (ev.flags & std.c.EV.ERROR) != 0;

            if (!dead and ev.filter == std.c.EVFILT.READ) {
                const was_incomplete = (c.incomplete_since_ms != 0);
                while (c.rlen < read_cap) {
                    const space = read_cap - c.rlen;
                    const rc = posix.system.read(c.fd, b.rbuf[c.rlen..].ptr, space);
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
                const step = conn_mod.processBuffer(
                    &b.rbuf,
                    &c.rlen,
                    &b.wbuf,
                    &c.wlen,
                    body_buf,
                    srv.limits,
                    srv.handler,
                    use_fast,
                    &c.sent_continue,
                );
                if (!step.keep_open) c.close_after = true;

                // Track FR-014 idle deadline ONLY when waiting for an incomplete message
                if (c.rlen > 0 and !c.close_after) {
                    c.incomplete_since_ms = monotonicMs();
                    if (!was_incomplete) incomplete_count += 1;
                } else if (was_incomplete) {
                    c.incomplete_since_ms = 0;
                    incomplete_count -= 1;
                }
            }

            if (c.woff < c.wlen) {
                if (!flushWrites(c, &b.wbuf)) dead = true;
            }

            if (!dead and c.woff < c.wlen and !c.write_armed and change_len < changes.len) {
                c.write_armed = true;
                changes[change_len] = .{
                    .ident = @intCast(c.fd),
                    .filter = std.c.EVFILT.WRITE,
                    .flags = std.c.EV.ADD | std.c.EV.ONESHOT,
                    .fflags = 0,
                    .data = 0,
                    .udata = slot,
                };
                change_len += 1;
            } else if (c.woff == c.wlen) {
                c.write_armed = false;
            }

            if (c.close_after and c.woff == c.wlen) dead = true;

            if (dead) {
                if (c.incomplete_since_ms != 0) {
                    c.incomplete_since_ms = 0;
                    incomplete_count -= 1;
                }
                _ = posix.system.close(c.fd);
                c.fd = -1;
                free_slots[free_len] = slot;
                free_len += 1;
            }
        }

        // Sweep expired incomplete connections (FR-014) only when at least one is pending
        if (incomplete_count > 0) {
            const now_ms = monotonicMs();
            for (metas, 0..) |*c, slot| {
                if (c.fd >= 0 and c.incomplete_since_ms != 0 and (now_ms - c.incomplete_since_ms) >= timeout_ms) {
                    c.incomplete_since_ms = 0;
                    incomplete_count -= 1;
                    _ = posix.system.close(c.fd);
                    c.fd = -1;
                    free_slots[free_len] = slot;
                    free_len += 1;
                    if (incomplete_count == 0) break;
                }
            }
        }
    }
}

fn runPollWorker(srv: *Server, addr: posix.sockaddr.in) void {
    const lfd = bindListener(addr) orelse return;
    defer _ = posix.system.close(lfd);

    const gpa = std.heap.page_allocator;
    const metas = gpa.alloc(ConnMeta, max_conns) catch return;
    defer gpa.free(metas);
    const bufs = gpa.alloc(ConnBufs, max_conns) catch return;
    defer gpa.free(bufs);
    const body_buf = gpa.alloc(u8, srv.limits.max_body_len) catch return;
    defer gpa.free(body_buf);

    var pfds: [max_conns + 1]posix.pollfd = undefined;
    pfds[0] = .{ .fd = lfd, .events = posix.POLL.IN, .revents = 0 };
    var count: usize = 0;
    var incomplete_count: usize = 0;
    const use_fast = (srv.handler == &conn_mod.benchmarkHandler);
    const timeout_ms: i64 = @intCast(srv.limits.idle_timeout_ms);

    while (!srv.stop_flag.load(.acquire)) {
        for (0..count) |i| {
            var ev: i16 = posix.POLL.IN;
            if (metas[i].woff < metas[i].wlen) ev |= posix.POLL.OUT;
            pfds[i + 1] = .{ .fd = metas[i].fd, .events = ev, .revents = 0 };
        }
        pfds[0].revents = 0;

        const poll_timeout: i32 = if (incomplete_count > 0) @intCast(@min(@as(i64, 1000), @max(@as(i64, 1), timeout_ms))) else -1;
        _ = posix.poll(pfds[0 .. count + 1], poll_timeout) catch continue;

        if ((pfds[0].revents & posix.POLL.IN) != 0) {
            while (count < max_conns) {
                const rc = posix.system.accept(lfd, null, null);
                if (posix.errno(rc) != .SUCCESS) break;
                const cfd: posix.fd_t = @intCast(rc);
                setSockOptInt(cfd, posix.IPPROTO.TCP, posix.TCP.NODELAY, 1);
                if (@hasDecl(posix.SO, "NOSIGPIPE")) {
                    setSockOptInt(cfd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, 1);
                }
                if (!setNonblock(cfd)) {
                    _ = posix.system.close(cfd);
                    continue;
                }
                metas[count] = .{ .fd = cfd };
                pfds[count + 1] = .{ .fd = cfd, .events = posix.POLL.IN, .revents = 0 };
                count += 1;
            }
        }

        const check_now = if (incomplete_count > 0) monotonicMs() else 0;
        var i: usize = 0;
        while (i < count) {
            const rev = pfds[i + 1].revents;
            const c = &metas[i];
            const b = &bufs[i];
            var dead = (rev & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL)) != 0;

            if (!dead and (rev & posix.POLL.IN) != 0) {
                const was_incomplete = (c.incomplete_since_ms != 0);
                while (c.rlen < read_cap) {
                    const space = read_cap - c.rlen;
                    const rc = posix.system.read(c.fd, b.rbuf[c.rlen..].ptr, space);
                    switch (posix.errno(rc)) {
                        .SUCCESS => {
                            const n: usize = @intCast(rc);
                            if (n == 0) {
                                dead = true;
                                break;
                            }
                            c.rlen += n;
                            if (n < space) break;
                        },
                        .INTR => continue,
                        .AGAIN => break,
                        else => {
                            dead = true;
                            break;
                        },
                    }
                }
                const step = conn_mod.processBuffer(
                    &b.rbuf,
                    &c.rlen,
                    &b.wbuf,
                    &c.wlen,
                    body_buf,
                    srv.limits,
                    srv.handler,
                    use_fast,
                    &c.sent_continue,
                );
                if (!step.keep_open) c.close_after = true;

                if (c.rlen > 0 and !c.close_after) {
                    c.incomplete_since_ms = monotonicMs();
                    if (!was_incomplete) incomplete_count += 1;
                } else if (was_incomplete) {
                    c.incomplete_since_ms = 0;
                    incomplete_count -= 1;
                }
            } else if (!dead and c.incomplete_since_ms != 0 and (check_now - c.incomplete_since_ms) >= timeout_ms) {
                dead = true;
            }

            if (c.woff < c.wlen) {
                if (!flushWrites(c, &b.wbuf)) dead = true;
            }

            if (c.close_after and c.woff == c.wlen) dead = true;

            if (dead) {
                if (c.incomplete_since_ms != 0) {
                    c.incomplete_since_ms = 0;
                    incomplete_count -= 1;
                }
                _ = posix.system.close(c.fd);
                const last = count - 1;
                if (i != last) {
                    metas[i] = metas[last];
                    bufs[i] = bufs[last];
                    pfds[i + 1] = pfds[last + 1];
                }
                count -= 1;
                continue;
            }
            i += 1;
        }
    }
}

fn runIoUringWorker(srv: *Server, addr: posix.sockaddr.in) void {
    if (builtin.os.tag != .linux) return;

    const linux = std.os.linux;
    var ring = linux.IoUring.init(1024, 0) catch {
        runPollWorker(srv, addr);
        return;
    };
    defer ring.deinit();

    const lfd = bindListener(addr) orelse return;
    defer _ = posix.system.close(lfd);

    const gpa = std.heap.page_allocator;
    const metas = gpa.alloc(ConnMeta, max_conns) catch return;
    defer gpa.free(metas);
    for (metas) |*m| m.* = .{};

    const bufs = gpa.alloc(ConnBufs, max_conns) catch return;
    defer gpa.free(bufs);

    const body_buf = gpa.alloc(u8, srv.limits.max_body_len) catch return;
    defer gpa.free(body_buf);

    var free_slots: [max_conns]usize = undefined;
    var free_len: usize = max_conns;
    for (0..max_conns) |idx| {
        free_slots[idx] = max_conns - 1 - idx;
    }

    const tag_accept: u64 = 1 << 62;
    const tag_read: u64 = 1 << 61;
    const tag_write: u64 = 1 << 60;
    const use_fast = (srv.handler == &conn_mod.benchmarkHandler);

    _ = ring.accept_multishot(tag_accept, lfd, null, null, 0) catch {
        _ = ring.accept(tag_accept, lfd, null, null, 0) catch return;
    };

    var cqes: [128]linux.io_uring_cqe = undefined;
    while (!srv.stop_flag.load(.acquire)) {
        _ = ring.submit_and_wait(1) catch continue;
        const count = ring.copy_cqes(&cqes, 0) catch continue;

        for (cqes[0..count]) |cqe| {
            if (cqe.user_data == tag_accept) {
                if (cqe.res >= 0 and free_len > 0) {
                    const cfd: posix.fd_t = @intCast(cqe.res);
                    setSockOptInt(cfd, posix.IPPROTO.TCP, posix.TCP.NODELAY, 1);
                    free_len -= 1;
                    const slot = free_slots[free_len];
                    metas[slot] = .{ .fd = cfd };
                    _ = ring.recv(tag_read | slot, cfd, .{ .buffer = bufs[slot].rbuf[0..read_cap] }, 0) catch {};
                } else if (cqe.res >= 0) {
                    _ = posix.system.close(@intCast(cqe.res));
                }
                if ((cqe.flags & linux.IORING_CQE_F_MORE) == 0) {
                    _ = ring.accept_multishot(tag_accept, lfd, null, null, 0) catch {
                        _ = ring.accept(tag_accept, lfd, null, null, 0) catch {};
                    };
                }
                continue;
            }

            const slot: usize = @intCast(cqe.user_data & 0xffff_ffff);
            const c = &metas[slot];
            if (c.fd < 0) continue;
            const b = &bufs[slot];

            if ((cqe.user_data & tag_read) != 0) {
                if (cqe.res <= 0) {
                    _ = posix.system.close(c.fd);
                    c.fd = -1;
                    free_slots[free_len] = slot;
                    free_len += 1;
                    continue;
                }
                c.rlen += @intCast(cqe.res);
                const step = conn_mod.processBuffer(
                    &b.rbuf,
                    &c.rlen,
                    &b.wbuf,
                    &c.wlen,
                    body_buf,
                    srv.limits,
                    srv.handler,
                    use_fast,
                    &c.sent_continue,
                );
                if (!step.keep_open) c.close_after = true;

                if (c.woff < c.wlen) {
                    _ = ring.send(tag_write | slot, c.fd, b.wbuf[c.woff..c.wlen], 0) catch {};
                } else if (!c.close_after) {
                    _ = ring.recv(tag_read | slot, c.fd, .{ .buffer = b.rbuf[c.rlen..read_cap] }, 0) catch {};
                } else {
                    _ = posix.system.close(c.fd);
                    c.fd = -1;
                    free_slots[free_len] = slot;
                    free_len += 1;
                }
            } else if ((cqe.user_data & tag_write) != 0) {
                if (cqe.res <= 0) {
                    _ = posix.system.close(c.fd);
                    c.fd = -1;
                    free_slots[free_len] = slot;
                    free_len += 1;
                    continue;
                }
                c.woff += @intCast(cqe.res);
                if (c.woff < c.wlen) {
                    _ = ring.send(tag_write | slot, c.fd, b.wbuf[c.woff..c.wlen], 0) catch {};
                } else {
                    c.woff = 0;
                    c.wlen = 0;
                    if (c.close_after) {
                        _ = posix.system.close(c.fd);
                        c.fd = -1;
                        free_slots[free_len] = slot;
                        free_len += 1;
                    } else {
                        _ = ring.recv(tag_read | slot, c.fd, .{ .buffer = b.rbuf[c.rlen..read_cap] }, 0) catch {};
                    }
                }
            }
        }
    }
}

fn flushWrites(c: *ConnMeta, wbuf: *[write_cap]u8) bool {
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
