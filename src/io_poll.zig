const std = @import("std");
const posix = std.posix;

const conn_mod = @import("conn.zig");
const h2_mod = @import("h2.zig");
const server = @import("server.zig");

pub fn runPollWorker(srv: *server.Server, worker_id: usize) void {
    const gpa = std.heap.page_allocator;
    var cap: usize = server.max_conns;
    var metas = gpa.alloc(server.ConnMeta, cap) catch return;
    var stream_owner: ?usize = null;
    defer {
        for (metas, 0..) |*c, idx| {
            server.cleanupConnStream(gpa, idx, c, &stream_owner);
            if (c.fd >= 0) _ = posix.system.close(c.fd);
        }
        gpa.free(metas);
    }
    for (metas) |*m| m.* = .{};

    var bufs = gpa.alloc(server.ConnBufs, cap) catch return;
    defer gpa.free(bufs);

    var exts = gpa.alloc(server.ExtBody, cap) catch return;
    defer {
        for (exts) |*e| e.drop();
        gpa.free(exts);
    }
    for (exts) |*e| e.* = .{};

    var pfds = gpa.alloc(posix.pollfd, cap + 3) catch return;
    defer gpa.free(pfds);

    const body_buf = gpa.alloc(u8, srv.limits.requestBodyCap()) catch return;
    defer gpa.free(body_buf);
    const phases = gpa.alloc(u8, server.max_dynamic_conns) catch return;
    defer gpa.free(phases);
    @memset(phases, 0);
    const h2s = gpa.alloc(?*h2_mod.Conn, server.max_dynamic_conns) catch return;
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

    var owned_udp: posix.fd_t = -1;
    defer if (owned_udp >= 0) {
        _ = posix.system.close(owned_udp);
    };
    const ufd = server.workerUdpFd(srv, worker_id, &owned_udp);
    var udp: server.UdpSlot = .{};
    defer udp.deinit();
    if (ufd >= 0) udp = server.UdpSlot.init(gpa, ufd) catch return;

    const lfd: posix.fd_t = if (worker_id == 0)
        srv.bound_lfd
    else
        (server.bindWorkerListener(srv) orelse -1);
    defer if (worker_id != 0 and lfd >= 0) {
        _ = posix.system.close(lfd);
    };

    const inbox_rfd = srv.inbox_rfds[worker_id];
    pfds[0] = .{ .fd = lfd, .events = posix.POLL.IN, .revents = 0 };
    pfds[1] = .{ .fd = inbox_rfd, .events = posix.POLL.IN, .revents = 0 };
    pfds[2] = .{ .fd = ufd, .events = posix.POLL.IN, .revents = 0 };

    var count: usize = 0;
    var incomplete_count: usize = 0;
    var rr_next: usize = 0;
    const use_fast = (srv.handler == &conn_mod.benchmarkHandler);
    const timeout_ms: i64 = @intCast(srv.limits.idle_timeout_ms);
    var udp_wait: i32 = -1;

    while (!srv.stop_flag.load(.acquire)) {
        for (0..count) |i| {
            var ev: i16 = if (metas[i].inputBlocked()) 0 else posix.POLL.IN;
            if (metas[i].hasPendingWrite()) ev |= posix.POLL.OUT;
            pfds[i + 3] = .{ .fd = metas[i].fd, .events = ev, .revents = 0 };
        }
        pfds[0].revents = 0;
        pfds[1].revents = 0;
        pfds[2].revents = 0;

        const tcp_wait: i32 = if (incomplete_count > 0) @intCast(@min(@as(i64, 1000), @max(@as(i64, 1), timeout_ms))) else -1;
        // As unsigned numbers, "no timeout" is the largest, so the shorter wait wins.
        const poll_timeout: i32 = @bitCast(@min(@as(u32, @bitCast(tcp_wait)), @as(u32, @bitCast(udp_wait))));
        _ = posix.poll(pfds[0 .. count + 3], poll_timeout) catch continue;

        if (udp.fd >= 0) {
            if ((pfds[2].revents & posix.POLL.IN) != 0) udp.pump(srv);
            udp.runTimers();
            udp_wait = if (udp.waitMs()) |ms| @intCast(@min(ms, 60_000)) else -1;
        }

        if (pfds[1].revents != 0) {
            if ((pfds[1].revents & posix.POLL.HUP) != 0 and srv.stop_flag.load(.acquire)) return;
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
                if (count == cap) {
                    if (!growPollSlab(gpa, &cap, &metas, &bufs, &exts, &pfds)) {
                        _ = posix.system.close(cfd);
                        continue;
                    }
                }
                metas[count] = .{ .fd = cfd };
                phases[count] = 0;
                server.dropTls(count);
                server.dropWs(count);
                server.destroyH2(gpa, &h2s[count]);
                pfds[count + 3] = .{ .fd = cfd, .events = posix.POLL.IN, .revents = 0 };
                count += 1;
            }
        }

        if (lfd >= 0 and (pfds[0].revents & posix.POLL.IN) != 0) {
            while (true) {
                const rc = posix.system.accept(lfd, null, null);
                if (posix.errno(rc) != .SUCCESS) break;
                const cfd: posix.fd_t = @intCast(rc);
                if (!server.configureAcceptedSocket(cfd)) {
                    _ = posix.system.close(cfd);
                    continue;
                }
                _ = srv.accepted.fetchAdd(1, .monotonic);
                const target = rr_next % srv.worker_count;
                rr_next +%= 1;

                if (target != worker_id and server.dispatchToWorker(srv, target, cfd)) {
                    continue;
                }

                if (count == cap) {
                    if (!growPollSlab(gpa, &cap, &metas, &bufs, &exts, &pfds)) {
                        _ = posix.system.close(cfd);
                        continue;
                    }
                }
                metas[count] = .{ .fd = cfd };
                phases[count] = 0;
                server.dropTls(count);
                server.dropWs(count);
                server.destroyH2(gpa, &h2s[count]);
                pfds[count + 3] = .{ .fd = cfd, .events = posix.POLL.IN, .revents = 0 };
                count += 1;
            }
        }

        const check_now = if (incomplete_count > 0) server.monotonicMs() else 0;
        var i: usize = 0;
        while (i < count) {
            const rev = pfds[i + 3].revents;
            const c = &metas[i];
            const b = &bufs[i];
            const ext = &exts[i];
            var dead = (rev & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL)) != 0;

            const readable = !dead and (rev & posix.POLL.IN) != 0;
            if (readable) {
                if (!server.readAndProcessConn(
                    gpa,
                    i,
                    c,
                    b,
                    ext,
                    body_buf,
                    stream_buf,
                    &stream_owner,
                    srv.limits,
                    srv.handler,
                    use_fast,
                    &phases[i],
                    &h2s[i],
                )) {
                    dead = true;
                }
            } else if (!dead and c.incomplete_since_ms != 0 and (check_now - c.incomplete_since_ms) >= timeout_ms) {
                dead = true;
            }

            const settle = readable or c.inputBlocked();
            if (c.hasPendingWrite()) {
                if (!server.flushAndResume(
                    gpa,
                    i,
                    c,
                    b,
                    ext,
                    body_buf,
                    stream_buf,
                    &stream_owner,
                    srv.limits,
                    srv.handler,
                    use_fast,
                    &phases[i],
                    h2s[i],
                )) dead = true;
            }

            if (settle) {
                const was_incomplete = (c.incomplete_since_ms != 0);
                if ((phases[i] == 2 or phases[i] == 5) and !dead and !c.close_after) {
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

            if (c.close_after and !c.hasPendingWrite()) dead = true;

            if (dead) {
                if (c.incomplete_since_ms != 0) {
                    c.incomplete_since_ms = 0;
                    incomplete_count -= 1;
                }
                server.cleanupConnStream(gpa, i, c, &stream_owner);
                ext.drop();
                server.dropTls(i);
                server.dropWs(i);
                server.destroyH2(gpa, &h2s[i]);
                phases[i] = 0;
                _ = posix.system.close(c.fd);
                c.fd = -1;
                const last = count - 1;
                if (i != last) {
                    if (stream_owner != null and stream_owner.? == last) {
                        stream_owner = i;
                    }
                    metas[i] = metas[last];
                    metas[last] = .{};
                    phases[i] = phases[last];
                    phases[last] = 0;
                    server.swapSide(i, last);
                    h2s[i] = h2s[last];
                    h2s[last] = null;
                    bufs[i] = bufs[last];
                    exts[i] = exts[last];
                    exts[last] = .{};
                    pfds[i + 3] = pfds[last + 3];
                }
                count -= 1;
                continue;
            }
            i += 1;
        }
    }
}

fn growPollSlab(
    gpa: std.mem.Allocator,
    cap: *usize,
    metas: *[]server.ConnMeta,
    bufs: *[]server.ConnBufs,
    exts: *[]server.ExtBody,
    pfds: *[]posix.pollfd,
) bool {
    if (cap.* >= server.max_dynamic_conns) return false;
    const new_cap = @min(server.max_dynamic_conns, cap.* * 2);

    const new_metas = gpa.alloc(server.ConnMeta, new_cap) catch return false;
    @memcpy(new_metas[0..cap.*], metas.*);
    for (new_metas[cap.*..new_cap]) |*m| m.* = .{};

    const new_bufs = gpa.alloc(server.ConnBufs, new_cap) catch {
        gpa.free(new_metas);
        return false;
    };
    @memcpy(new_bufs[0..cap.*], bufs.*);

    const new_exts = gpa.alloc(server.ExtBody, new_cap) catch {
        gpa.free(new_bufs);
        gpa.free(new_metas);
        return false;
    };
    @memcpy(new_exts[0..cap.*], exts.*);
    for (new_exts[cap.*..new_cap]) |*e| e.* = .{};

    const new_pfds = gpa.alloc(posix.pollfd, new_cap + 3) catch {
        gpa.free(new_exts);
        gpa.free(new_bufs);
        gpa.free(new_metas);
        return false;
    };
    @memcpy(new_pfds[0 .. cap.* + 3], pfds.*);

    gpa.free(pfds.*);
    gpa.free(exts.*);
    gpa.free(bufs.*);
    gpa.free(metas.*);

    metas.* = new_metas;
    bufs.* = new_bufs;
    exts.* = new_exts;
    pfds.* = new_pfds;
    cap.* = new_cap;
    return true;
}
