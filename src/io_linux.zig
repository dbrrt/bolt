const builtin = @import("builtin");
const std = @import("std");
const posix = std.posix;

const conn_mod = @import("conn.zig");
const server = @import("server.zig");
const io_poll = @import("io_poll.zig");

pub fn runIoUringWorker(srv: *server.Server, worker_id: usize) void {
    if (builtin.os.tag != .linux) return;

    const linux = std.os.linux;
    const fast_flags: u32 = linux.IORING_SETUP_SINGLE_ISSUER |
        linux.IORING_SETUP_COOP_TASKRUN |
        linux.IORING_SETUP_DEFER_TASKRUN;
    var ring = linux.IoUring.init(2048, fast_flags) catch
        linux.IoUring.init(2048, linux.IORING_SETUP_COOP_TASKRUN) catch
        linux.IoUring.init(1024, 0) catch {
        io_poll.runPollWorker(srv, worker_id);
        return;
    };
    defer ring.deinit();

    const lfd: posix.fd_t = if (worker_id == 0)
        srv.bound_lfd
    else
        (server.bindListener(srv.bound_addr) orelse -1);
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
        gpa.free(h2s);
    }
    @memset(h2s, null);

    const stream_cap = srv.limits.max_head_len + srv.limits.max_body_len + 64;
    const stream_buf = gpa.alloc(u8, stream_cap) catch return;
    defer gpa.free(stream_buf);
    var stream_owner: ?usize = null;

    const tag_accept: u64 = 1 << 62;
    const tag_read: u64 = 1 << 61;
    const tag_write: u64 = 1 << 60;
    const tag_inbox: u64 = 1 << 59;
    const tag_timer: u64 = 1 << 58;
    const tag_udp: u64 = 1 << 57;
    const use_fast = (srv.handler == &conn_mod.benchmarkHandler);

    const timeout_ms: i64 = @intCast(srv.limits.idle_timeout_ms);
    const ts_kernel: linux.kernel_timespec = .{
        .sec = @divTrunc(@max(@as(i64, 1), timeout_ms), 1000),
        .nsec = @mod(@max(@as(i64, 1), timeout_ms), 1000) * 1_000_000,
    };
    var incomplete_count: usize = 0;
    var timer_armed = false;

    var inbox_buf: [64]u8 = undefined;
    const inbox_rfd = srv.inbox_rfds[worker_id];
    if (inbox_rfd >= 0) {
        _ = ring.read(tag_inbox, inbox_rfd, .{ .buffer = &inbox_buf }, 0) catch {};
    }

    if (lfd >= 0) {
        _ = ring.accept_multishot(tag_accept, lfd, null, null, 0) catch {
            _ = ring.accept(tag_accept, lfd, null, null, 0) catch return;
        };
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
        _ = ring.poll_add(tag_udp, ufd, posix.POLL.IN) catch {};
    }

    var cqes: [256]linux.io_uring_cqe = undefined;
    while (!srv.stop_flag.load(.acquire)) {
        _ = ring.submit_and_wait(1) catch continue;
        const count = ring.copy_cqes(&cqes, 0) catch continue;

        for (cqes[0..count]) |cqe| {
            if (cqe.user_data == tag_udp) {
                if (cqe.res >= 0) udp.pump(srv);
                if (ufd >= 0 and !srv.stop_flag.load(.acquire)) {
                    _ = ring.poll_add(tag_udp, ufd, posix.POLL.IN) catch {};
                }
                continue;
            }
            if (cqe.user_data == tag_inbox) {
                if (cqe.res <= 0) {
                    if (srv.stop_flag.load(.acquire)) return;
                } else {
                    const n_bytes: usize = @intCast(cqe.res);
                    var off: usize = 0;
                    while (off + 4 <= n_bytes) : (off += 4) {
                        const cfd: posix.fd_t = @bitCast(inbox_buf[off..][0..4].*);
                        if (slab.acquire()) |slot| {
                            slab.metas[slot] = .{ .fd = cfd };
                            phases[slot] = 0;
                            server.destroyH2(gpa, &h2s[slot]);
                            _ = ring.recv(tag_read | slot, cfd, .{ .buffer = slab.bufs[slot].rbuf[0..server.read_cap] }, 0) catch {};
                        } else {
                            _ = posix.system.close(cfd);
                        }
                    }
                }
                if (inbox_rfd >= 0 and !srv.stop_flag.load(.acquire)) {
                    _ = ring.read(tag_inbox, inbox_rfd, .{ .buffer = &inbox_buf }, 0) catch {};
                }
                continue;
            }

            if (cqe.user_data == tag_timer) {
                timer_armed = false;
                if (incomplete_count > 0) {
                    const now_ms = server.monotonicMs();
                    for (slab.metas, 0..) |*c, slot| {
                        if (c.fd >= 0 and c.incomplete_since_ms != 0 and (now_ms - c.incomplete_since_ms) >= timeout_ms) {
                            c.incomplete_since_ms = 0;
                            incomplete_count -= 1;
                            server.cleanupConnStream(gpa, slot, c, &stream_owner);
                            server.destroyH2(gpa, &h2s[slot]);
                            phases[slot] = 0;
                            _ = posix.system.close(c.fd);
                            c.fd = -1;
                            slab.release(slot);
                            if (incomplete_count == 0) break;
                        }
                    }
                    if (incomplete_count > 0) {
                        if (ring.timeout(tag_timer, &ts_kernel, 0, 0)) |_| {
                            timer_armed = true;
                        } else |_| {}
                    }
                }
                continue;
            }

            if (cqe.user_data == tag_accept) {
                if (cqe.res >= 0) {
                    const cfd: posix.fd_t = @intCast(cqe.res);
                    server.setSockOptInt(cfd, posix.IPPROTO.TCP, posix.TCP.NODELAY, 1);
                    if (slab.acquire()) |slot| {
                        slab.metas[slot] = .{ .fd = cfd };
                        phases[slot] = 0;
                        server.destroyH2(gpa, &h2s[slot]);
                        _ = ring.recv(tag_read | slot, cfd, .{ .buffer = slab.bufs[slot].rbuf[0..server.read_cap] }, 0) catch {};
                    } else {
                        _ = posix.system.close(cfd);
                    }
                }
                if (lfd >= 0 and (cqe.flags & linux.IORING_CQE_F_MORE) == 0) {
                    _ = ring.accept_multishot(tag_accept, lfd, null, null, 0) catch {
                        _ = ring.accept(tag_accept, lfd, null, null, 0) catch {};
                    };
                }
                continue;
            }

            const slot: usize = @intCast(cqe.user_data & 0xffff_ffff);
            const c = &slab.metas[slot];
            if (c.fd < 0) continue;
            const b = &slab.bufs[slot];
            const ext = &slab.exts[slot];

            if ((cqe.user_data & tag_read) != 0) {
                if (cqe.res <= 0) {
                    if (c.incomplete_since_ms != 0) {
                        c.incomplete_since_ms = 0;
                        incomplete_count -= 1;
                    }
                    server.cleanupConnStream(gpa, slot, c, &stream_owner);
                            server.destroyH2(gpa, &h2s[slot]);
                            phases[slot] = 0;
                    _ = posix.system.close(c.fd);
                    c.fd = -1;
                    slab.release(slot);
                    continue;
                }
                const was_incomplete = (c.incomplete_since_ms != 0);
                c.rlen += @intCast(cqe.res);
                const active_rbuf = server.activeReadSlice(gpa, slot, c, b, stream_buf, &stream_owner, srv.limits);
                const inbound = server.classifyAndMaybeH2(
                    gpa,
                    &phases[slot],
                    &h2s[slot],
                    c,
                    &b.wbuf,
                    active_rbuf,
                    srv.limits,
                    srv.handler,
                    body_buf,
                );
                if (inbound == .close) {
                    if (c.incomplete_since_ms != 0) {
                        c.incomplete_since_ms = 0;
                        incomplete_count -= 1;
                    }
                    if (c.hasPendingWrite() or c.has_ext_body) {
                        _ = server.flushWrites(c, &b.wbuf, ext);
                    }
                    server.cleanupConnStream(gpa, slot, c, &stream_owner);
                    server.destroyH2(gpa, &h2s[slot]);
                    phases[slot] = 0;
                    _ = posix.system.close(c.fd);
                    c.fd = -1;
                    slab.release(slot);
                    continue;
                }
                if (inbound == .http1) {
                    var ext_body: []const u8 = "";
                    const step = conn_mod.processBuffer(
                        active_rbuf,
                        &c.rlen,
                        &b.wbuf,
                        &c.wlen,
                        body_buf,
                        srv.limits,
                        srv.handler,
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
                    if (c.rlen == 0 or c.close_after) {
                        server.cleanupConnStream(gpa, slot, c, &stream_owner);
                    }
                }

                if ((phases[slot] == 2 or c.rlen > 0) and !c.close_after) {
                    c.incomplete_since_ms = server.monotonicMs();
                    if (!was_incomplete) incomplete_count += 1;
                    if (!timer_armed) {
                        if (ring.timeout(tag_timer, &ts_kernel, 0, 0)) |_| {
                            timer_armed = true;
                        } else |_| {}
                    }
                } else if (was_incomplete) {
                    c.incomplete_since_ms = 0;
                    incomplete_count -= 1;
                }

                if (c.has_ext_body) {
                    if (!server.flushWrites(c, &b.wbuf, ext)) {
                        if (c.incomplete_since_ms != 0) {
                            c.incomplete_since_ms = 0;
                            incomplete_count -= 1;
                        }
                        server.cleanupConnStream(gpa, slot, c, &stream_owner);
                            server.destroyH2(gpa, &h2s[slot]);
                            phases[slot] = 0;
                        _ = posix.system.close(c.fd);
                        c.fd = -1;
                        slab.release(slot);
                        continue;
                    }
                }

                const next_rbuf = server.activeReadSlice(gpa, slot, c, b, stream_buf, &stream_owner, srv.limits);
                if (c.hasPendingWrite() and !c.write_armed) {
                    c.write_armed = true;
                    const slice = if (c.woff < c.wlen) b.wbuf[c.woff..c.wlen] else ext.slice[ext.off..];
                    _ = ring.send(tag_write | slot, c.fd, slice, 0) catch {};
                    if (c.rlen > 0 and !c.close_after and c.rlen < next_rbuf.len) {
                        _ = ring.recv(tag_read | slot, c.fd, .{ .buffer = next_rbuf[c.rlen..] }, 0) catch {};
                    }
                } else if (!c.close_after and c.rlen < next_rbuf.len) {
                    _ = ring.recv(tag_read | slot, c.fd, .{ .buffer = next_rbuf[c.rlen..] }, 0) catch {};
                } else if (!c.hasPendingWrite()) {
                    if (c.incomplete_since_ms != 0) {
                        c.incomplete_since_ms = 0;
                        incomplete_count -= 1;
                    }
                    server.cleanupConnStream(gpa, slot, c, &stream_owner);
                            server.destroyH2(gpa, &h2s[slot]);
                            phases[slot] = 0;
                    _ = posix.system.close(c.fd);
                    c.fd = -1;
                    slab.release(slot);
                }
            } else if ((cqe.user_data & tag_write) != 0) {
                if (cqe.res <= 0) {
                    if (c.incomplete_since_ms != 0) {
                        c.incomplete_since_ms = 0;
                        incomplete_count -= 1;
                    }
                    server.cleanupConnStream(gpa, slot, c, &stream_owner);
                            server.destroyH2(gpa, &h2s[slot]);
                            phases[slot] = 0;
                    _ = posix.system.close(c.fd);
                    c.fd = -1;
                    slab.release(slot);
                    continue;
                }
                const sent: usize = @intCast(cqe.res);
                if (c.woff < c.wlen) {
                    c.woff += sent;
                } else if (ext.off < ext.slice.len) {
                    ext.off += sent;
                }
                if (c.woff < c.wlen) {
                    _ = ring.send(tag_write | slot, c.fd, b.wbuf[c.woff..c.wlen], 0) catch {};
                } else if (ext.off < ext.slice.len) {
                    _ = ring.send(tag_write | slot, c.fd, ext.slice[ext.off..], 0) catch {};
                } else {
                    c.woff = 0;
                    c.wlen = 0;
                    ext.slice = "";
                    ext.off = 0;
                    c.has_ext_body = false;
                    c.write_armed = false;
                    if (c.close_after) {
                        if (c.incomplete_since_ms != 0) {
                            c.incomplete_since_ms = 0;
                            incomplete_count -= 1;
                        }
                        server.cleanupConnStream(gpa, slot, c, &stream_owner);
                            server.destroyH2(gpa, &h2s[slot]);
                            phases[slot] = 0;
                        _ = posix.system.close(c.fd);
                        c.fd = -1;
                        slab.release(slot);
                    } else if (c.incomplete_since_ms == 0 or phases[slot] == 2) {
                        const next_rbuf = server.activeReadSlice(gpa, slot, c, b, stream_buf, &stream_owner, srv.limits);
                        if (c.rlen < next_rbuf.len) {
                            _ = ring.recv(tag_read | slot, c.fd, .{ .buffer = next_rbuf[c.rlen..] }, 0) catch {};
                        }
                    }
                }
            }
        }
    }
}
