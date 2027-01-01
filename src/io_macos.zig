const builtin = @import("builtin");
const std = @import("std");
const posix = std.posix;

const conn_mod = @import("conn.zig");
const server = @import("server.zig");

pub fn runKqueueWorker(srv: *server.Server, worker_id: usize) void {
    if (builtin.os.tag != .macos) return;

    const kq = std.Io.Kqueue.createFileDescriptor() catch return;
    defer _ = posix.system.close(kq);

    const lfd: posix.fd_t = if (worker_id == 0)
        srv.bound_lfd
    else
        (server.bindWorkerListener(srv) orelse -1);
    defer if (worker_id != 0 and lfd >= 0) {
        _ = posix.system.close(lfd);
    };

    const gpa = std.heap.page_allocator;
    var slab = server.ConnSlab.init(gpa, server.max_conns) catch return;
    defer slab.deinit();

    const body_buf = gpa.alloc(u8, srv.limits.requestBodyCap()) catch return;
    defer gpa.free(body_buf);
    const phases = gpa.alloc(u8, server.max_dynamic_conns) catch return;
    defer gpa.free(phases);
    @memset(phases, 0);
    const h2s = gpa.alloc(?*@import("h2.zig").Conn, server.max_dynamic_conns) catch return;
    defer {
        for (h2s, 0..) |_, i| server.destroyH2(gpa, &h2s[i]);
        server.drainH2Spare(gpa);
        gpa.free(h2s);
    }
    @memset(h2s, null);
    if (srv.limits.tls) server.armTls(gpa, &srv.tls_identity, srv.limits);
    defer if (srv.limits.tls) server.disarmTls();

    const stream_buf = gpa.alloc(u8, server.streamCap(srv.limits)) catch return;
    defer gpa.free(stream_buf);
    var stream_owner: ?usize = null;

    if (lfd >= 0) {
        const add_listen = [1]posix.Kevent{.{
            .ident = @intCast(lfd),
            .filter = std.c.EVFILT.READ,
            .flags = std.c.EV.ADD | std.c.EV.ENABLE,
            .fflags = 0,
            .data = 0,
            .udata = server.listen_tag,
        }};
        _ = std.Io.Kqueue.kevent(kq, &add_listen, &.{}, null) catch return;
    }

    const inbox_rfd = srv.inbox_rfds[worker_id];
    if (inbox_rfd >= 0) {
        const add_inbox = [1]posix.Kevent{.{
            .ident = @intCast(inbox_rfd),
            .filter = std.c.EVFILT.READ,
            .flags = std.c.EV.ADD | std.c.EV.ENABLE,
            .fflags = 0,
            .data = 0,
            .udata = server.inbox_tag,
        }};
        _ = std.Io.Kqueue.kevent(kq, &add_inbox, &.{}, null) catch return;
    }

    var owned_udp: posix.fd_t = -1;
    defer if (owned_udp >= 0) {
        _ = posix.system.close(owned_udp);
    };
    const ufd = server.workerUdpFd(srv, worker_id, &owned_udp);
    var udp: server.UdpSlot = .{};
    defer udp.deinit();
    if (ufd >= 0) {
        udp = server.UdpSlot.init(gpa, ufd) catch return;
        const add_udp = [1]posix.Kevent{.{
            .ident = @intCast(ufd),
            .filter = std.c.EVFILT.READ,
            .flags = std.c.EV.ADD | std.c.EV.ENABLE,
            .fflags = 0,
            .data = 0,
            .udata = server.udp_tag,
        }};
        _ = std.Io.Kqueue.kevent(kq, &add_udp, &.{}, null) catch return;
    }

    var events: [128]posix.Kevent = undefined;
    var changes: [128]posix.Kevent = undefined;
    var change_len: usize = 0;
    var incomplete_count: usize = 0;
    var rr_next: usize = 0;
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
            if (ev.udata == server.udp_tag) {
                if (ev.filter == std.c.EVFILT.READ) udp.pump(srv);
                udp.runTimers();
                if (udp.waitMs()) |ms| {
                    // Adding the timer again replaces the one that is set.
                    const arm = [1]posix.Kevent{.{
                        .ident = @intCast(ufd),
                        .filter = std.c.EVFILT.TIMER,
                        .flags = std.c.EV.ADD | std.c.EV.ENABLE | std.c.EV.ONESHOT,
                        .fflags = 0,
                        .data = @intCast(@max(ms, 1)),
                        .udata = server.udp_tag,
                    }};
                    _ = std.Io.Kqueue.kevent(kq, &arm, &.{}, null) catch {};
                }
                continue;
            }
            if (ev.udata == server.inbox_tag) {
                if ((ev.flags & std.c.EV.EOF) != 0 and srv.stop_flag.load(.acquire)) return;
                var fd_bytes: [4]u8 = undefined;
                while (true) {
                    const rc = posix.system.read(inbox_rfd, &fd_bytes, 4);
                    if (posix.errno(rc) != .SUCCESS) break;
                    if (rc == 0) {
                        if (srv.stop_flag.load(.acquire)) return;
                        break;
                    }
                    if (rc != 4) break;
                    const cfd: posix.fd_t = @bitCast(fd_bytes);
                    const slot = slab.acquire() orelse {
                        _ = posix.system.close(cfd);
                        continue;
                    };
                    slab.metas[slot] = .{ .fd = cfd };
                    phases[slot] = 0;
                    server.dropTls(slot);
                    server.dropWs(slot);
                    server.destroyH2(gpa, &h2s[slot]);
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

            if (ev.udata == server.listen_tag) {
                while (true) {
                    const rc = posix.system.accept(lfd, null, null);
                    if (posix.errno(rc) != .SUCCESS) break;
                    const cfd: posix.fd_t = @intCast(rc);
                    if (!server.configureAcceptedSocket(cfd)) {
                        _ = posix.system.close(cfd);
                        continue;
                    }
                    _ = srv.accepted.fetchAdd(1, .monotonic);
                    const target = (rr_next / 32) % srv.worker_count;
                    rr_next +%= 1;

                    if (target != worker_id and server.dispatchToWorker(srv, target, cfd)) {
                        continue;
                    }

                    const slot = slab.acquire() orelse {
                        _ = posix.system.close(cfd);
                        continue;
                    };
                    slab.metas[slot] = .{ .fd = cfd };
                    phases[slot] = 0;
                    server.dropTls(slot);
                    server.dropWs(slot);
                    server.destroyH2(gpa, &h2s[slot]);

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
            const c = &slab.metas[slot];
            if (c.fd < 0) continue;
            const b = &slab.bufs[slot];
            const ext = &slab.exts[slot];

            var dead = (ev.flags & std.c.EV.ERROR) != 0;

            // EV_ONESHOT drops the write filter after it fires. Clear the flag
            // so a body that still does not fit can arm the filter again.
            if (ev.filter == std.c.EVFILT.WRITE) c.write_armed = false;

            if (!dead and ev.filter == std.c.EVFILT.READ) {
                if (phases[slot] == 2) {
                    if (h2s[slot]) |hc| {
                        if (!server.blastH2(slot, c, b, hc)) dead = true;
                    } else dead = true;
                } else if (!server.readAndProcessConn(
                    gpa,
                    slot,
                    c,
                    b,
                    ext,
                    body_buf,
                    stream_buf,
                    &stream_owner,
                    srv.limits,
                    srv.handler,
                    use_fast,
                    &phases[slot],
                    &h2s[slot],
                )) {
                    dead = true;
                }
            }

            const settle = ev.filter == std.c.EVFILT.READ or c.inputBlocked();
            if (c.hasPendingWrite()) {
                if (!server.flushAndResume(
                    gpa,
                    slot,
                    c,
                    b,
                    ext,
                    body_buf,
                    stream_buf,
                    &stream_owner,
                    srv.limits,
                    srv.handler,
                    use_fast,
                    &phases[slot],
                    h2s[slot],
                )) dead = true;
            }

            if (settle) {
                const was_incomplete = (c.incomplete_since_ms != 0);
                if ((phases[slot] == 2 or phases[slot] == 5) and !dead and !c.close_after) {
                    c.incomplete_since_ms = server.monotonicMs();
                    if (!was_incomplete) incomplete_count += 1;
                } else if (c.rlen > 0 and !c.inputBlocked() and !c.close_after and !dead) {
                    c.incomplete_since_ms = server.monotonicMs();
                    if (!was_incomplete) incomplete_count += 1;
                } else if (was_incomplete) {
                    c.incomplete_since_ms = 0;
                    incomplete_count -= 1;
                }
            }

            // The read filter is level-triggered, so it is off while requests wait for the output.
            if (!dead and c.inputBlocked() != c.read_paused) {
                c.read_paused = !c.read_paused;
                if (change_len == changes.len) {
                    _ = std.Io.Kqueue.kevent(kq, &changes, &.{}, null) catch {};
                    change_len = 0;
                }
                changes[change_len] = .{
                    .ident = @intCast(c.fd),
                    .filter = std.c.EVFILT.READ,
                    .flags = if (c.read_paused) std.c.EV.DISABLE else std.c.EV.ENABLE,
                    .fflags = 0,
                    .data = 0,
                    .udata = slot,
                };
                change_len += 1;
            }

            if (!dead and c.hasPendingWrite() and !c.write_armed) {
                c.write_armed = true;
                if (change_len == changes.len) {
                    _ = std.Io.Kqueue.kevent(kq, &changes, &.{}, null) catch {};
                    change_len = 0;
                }
                changes[change_len] = .{
                    .ident = @intCast(c.fd),
                    .filter = std.c.EVFILT.WRITE,
                    .flags = std.c.EV.ADD | std.c.EV.ONESHOT,
                    .fflags = 0,
                    .data = 0,
                    .udata = slot,
                };
                change_len += 1;
            } else if (!c.hasPendingWrite()) {
                c.write_armed = false;
            }

            if (c.close_after and !c.hasPendingWrite()) dead = true;

            if (dead) {
                if (c.incomplete_since_ms != 0) {
                    c.incomplete_since_ms = 0;
                    incomplete_count -= 1;
                }
                server.cleanupConnStream(gpa, slot, c, &stream_owner);
                slab.exts[slot].drop();
                server.dropTls(slot);
                server.dropWs(slot);
                server.destroyH2(gpa, &h2s[slot]);
                phases[slot] = 0;
                _ = posix.system.close(c.fd);
                c.fd = -1;
                slab.release(slot);
            }
        }

        if (incomplete_count > 0) {
            const now_ms = server.monotonicMs();
            for (slab.metas, 0..) |*c, slot| {
                if (c.fd >= 0 and c.incomplete_since_ms != 0 and (now_ms - c.incomplete_since_ms) >= timeout_ms) {
                    c.incomplete_since_ms = 0;
                    incomplete_count -= 1;
                    server.cleanupConnStream(gpa, slot, c, &stream_owner);
                    slab.exts[slot].drop();
                    server.dropTls(slot);
                    server.dropWs(slot);
                    server.destroyH2(gpa, &h2s[slot]);
                    phases[slot] = 0;
                    _ = posix.system.close(c.fd);
                    c.fd = -1;
                    slab.release(slot);
                    if (incomplete_count == 0) break;
                }
            }
        }
    }
}
