const builtin = @import("builtin");
const std = @import("std");
const posix = std.posix;

const conn_mod = @import("conn.zig");
const h2 = @import("h2.zig");
const server = @import("server.zig");
const io_poll = @import("io_poll.zig");

/// Ends connections. A recv or send still in the ring keeps the socket open even after `close`,
/// so the peer would never see the connection end. The socket is shut down instead, which makes
/// those operations complete, and the slot is held until the last of them has been read. A slot
/// that was freed earlier could be handed to a new connection while a stale completion for the
/// old one was still on its way.
const Closer = struct {
    gpa: std.mem.Allocator,
    slab: *server.ConnSlab,
    h2s: []?*h2.Conn,
    phases: []u8,
    stream_owner: *?usize,
    incomplete: *usize,

    fn close(self: Closer, slot: usize) void {
        const c = &self.slab.metas[slot];
        if (c.closing or c.fd < 0) return;
        if (c.incomplete_since_ms != 0) {
            c.incomplete_since_ms = 0;
            self.incomplete.* -= 1;
        }
        server.cleanupConnStream(self.gpa, slot, c, self.stream_owner);
        server.dropTls(slot);
        server.dropWs(slot);
        server.destroyH2(self.gpa, &self.h2s[slot]);
        self.phases[slot] = 0;
        if (c.pending == 0) {
            self.finish(slot);
            return;
        }
        c.closing = true;
        _ = posix.system.shutdown(c.fd, posix.SHUT.RDWR);
    }

    fn finish(self: Closer, slot: usize) void {
        const c = &self.slab.metas[slot];
        _ = posix.system.close(c.fd);
        c.fd = -1;
        c.closing = false;
        self.slab.release(slot);
    }
};

const Tags = struct {
    const read: u64 = 1 << 61;
    const write: u64 = 1 << 60;
};

/// Queue a recv. The slot's `pending` count rises only when the operation was queued.
fn queueRecv(ring: *std.os.linux.IoUring, c: *server.ConnMeta, slot: usize, buf: []u8) void {
    if (ring.recv(Tags.read | slot, c.fd, .{ .buffer = buf }, 0)) |_| {
        c.pending += 1;
    } else |_| {}
}

fn queueSend(ring: *std.os.linux.IoUring, c: *server.ConnMeta, slot: usize, bytes: []const u8) void {
    if (ring.send(Tags.write | slot, c.fd, bytes, 0)) |_| {
        c.pending += 1;
    } else |_| {}
}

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
    const h2s = gpa.alloc(?*h2.Conn, server.max_dynamic_conns) catch return;
    defer {
        for (h2s, 0..) |_, i| server.destroyH2(gpa, &h2s[i]);
        server.drainH2Spare(gpa);
        gpa.free(h2s);
    }
    @memset(h2s, null);
    if (srv.limits.tls) server.armTls(gpa, &srv.tls_identity);
    defer if (srv.limits.tls) server.disarmTls();

    const stream_cap = srv.limits.max_head_len + srv.limits.max_body_len + 64;
    const stream_buf = gpa.alloc(u8, stream_cap) catch return;
    defer gpa.free(stream_buf);
    var stream_owner: ?usize = null;

    const tag_accept: u64 = 1 << 62;
    const tag_read: u64 = Tags.read;
    const tag_write: u64 = Tags.write;
    const tag_inbox: u64 = 1 << 59;
    const tag_timer: u64 = 1 << 58;
    const tag_udp: u64 = 1 << 57;
    const tag_udp_timer: u64 = 1 << 56;
    const use_fast = (srv.handler == &conn_mod.benchmarkHandler);

    const timeout_ms: i64 = @intCast(srv.limits.idle_timeout_ms);
    const ts_kernel: linux.kernel_timespec = .{
        .sec = @divTrunc(@max(@as(i64, 1), timeout_ms), 1000),
        .nsec = @mod(@max(@as(i64, 1), timeout_ms), 1000) * 1_000_000,
    };
    var incomplete_count: usize = 0;
    var timer_armed = false;
    const closer: Closer = .{
        .gpa = gpa,
        .slab = &slab,
        .h2s = h2s,
        .phases = phases,
        .stream_owner = &stream_owner,
        .incomplete = &incomplete_count,
    };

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

    // Earliest retransmission wakeup already asked of the ring. The kernel copies the timespec on submit.
    var udp_wake_ms: i64 = std.math.maxInt(i64);
    var udp_ts: linux.kernel_timespec = undefined;

    var cqes: [256]linux.io_uring_cqe = undefined;
    while (!srv.stop_flag.load(.acquire)) {
        const udp_due = udp.timerMs();
        if (udp_due < udp_wake_ms) {
            const ms = @max(1, udp_due - server.monotonicMs());
            udp_ts = .{ .sec = @divTrunc(ms, 1000), .nsec = @mod(ms, 1000) * 1_000_000 };
            if (ring.timeout(tag_udp_timer, &udp_ts, 0, 0)) |_| {
                udp_wake_ms = udp_due;
            } else |_| {}
        }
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
            if (cqe.user_data == tag_udp_timer) {
                udp_wake_ms = std.math.maxInt(i64);
                udp.tick();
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
                            queueRecv(&ring, &slab.metas[slot], slot, slab.bufs[slot].rbuf[0..server.read_cap]);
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
                        if (c.fd >= 0 and !c.closing and c.incomplete_since_ms != 0 and (now_ms - c.incomplete_since_ms) >= timeout_ms) {
                            closer.close(slot);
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
                    _ = srv.accepted.fetchAdd(1, .monotonic);
                    server.setSockOptInt(cfd, posix.IPPROTO.TCP, posix.TCP.NODELAY, 1);
                    if (slab.acquire()) |slot| {
                        slab.metas[slot] = .{ .fd = cfd };
                        phases[slot] = 0;
                        server.destroyH2(gpa, &h2s[slot]);
                        queueRecv(&ring, &slab.metas[slot], slot, slab.bufs[slot].rbuf[0..server.read_cap]);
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
            // Each recv or send completes exactly once. A closing connection only waits for the last of them.
            if (c.pending > 0) c.pending -= 1;
            if (c.closing) {
                if (c.pending == 0) closer.finish(slot);
                continue;
            }
            const b = &slab.bufs[slot];
            const ext = &slab.exts[slot];

            if ((cqe.user_data & tag_read) != 0) {
                if (cqe.res <= 0) {
                    closer.close(slot);
                    continue;
                }
                const was_incomplete = (c.incomplete_since_ms != 0);
                const got: usize = @intCast(cqe.res);
                const plain_at = c.rlen;
                c.rlen += got;
                const active_rbuf = server.activeReadSlice(gpa, slot, c, b, stream_buf, &stream_owner, srv.limits);
                if (!server.tlsUnwrap(slot, active_rbuf, &c.rlen, plain_at, &b.wbuf, &c.wlen)) {
                    closer.close(slot);
                    continue;
                }
                if (phases[slot] != 6) {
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
                        if (c.hasPendingWrite() or c.has_ext_body) {
                            _ = server.flushWrites(c, &b.wbuf, ext);
                        }
                        closer.close(slot);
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
                        if (step.websocket) {
                            if (conn_mod.takeWebSocket()) |path| server.adoptWs(gpa, slot, path);
                            phases[slot] = 6;
                            if (c.rlen > 0 and !server.pumpWebSocket(slot, active_rbuf, &c.rlen, &b.wbuf, &c.wlen, srv.handler)) {
                                c.close_after = true;
                            }
                        }
                        if (ext_body.len > 0) {
                            ext.slice = ext_body;
                            ext.off = 0;
                            c.has_ext_body = true;
                        }
                        if (c.rlen == 0 or c.close_after) {
                            server.cleanupConnStream(gpa, slot, c, &stream_owner);
                        }
                    }
                } else if (!server.pumpWebSocket(slot, active_rbuf, &c.rlen, &b.wbuf, &c.wlen, srv.handler)) {
                    closer.close(slot);
                    continue;
                }

                if (!server.sealOutgoing(&b.wbuf, &c.wlen)) {
                    closer.close(slot);
                    continue;
                }

                if ((phases[slot] == 2 or phases[slot] == 5 or c.rlen > 0) and !c.close_after) {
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
                        closer.close(slot);
                        continue;
                    }
                }

                const next_rbuf = server.activeReadSlice(gpa, slot, c, b, stream_buf, &stream_owner, srv.limits);
                if (c.hasPendingWrite() and !c.write_armed) {
                    c.write_armed = true;
                    const slice = if (c.woff < c.wlen) b.wbuf[c.woff..c.wlen] else ext.slice[ext.off..];
                    queueSend(&ring, c, slot, slice);
                    if (c.rlen > 0 and !c.close_after and c.rlen < next_rbuf.len) {
                        queueRecv(&ring, c, slot, next_rbuf[c.rlen..]);
                    }
                } else if (!c.close_after and c.rlen < next_rbuf.len) {
                    queueRecv(&ring, c, slot, next_rbuf[c.rlen..]);
                } else if (!c.hasPendingWrite()) {
                    closer.close(slot);
                }
            } else if ((cqe.user_data & tag_write) != 0) {
                if (cqe.res <= 0) {
                    closer.close(slot);
                    continue;
                }
                const sent: usize = @intCast(cqe.res);
                if (c.woff < c.wlen) {
                    c.woff += sent;
                } else if (ext.off < ext.slice.len) {
                    ext.off += sent;
                }
                if (c.woff < c.wlen) {
                    queueSend(&ring, c, slot, b.wbuf[c.woff..c.wlen]);
                } else if (ext.off < ext.slice.len) {
                    queueSend(&ring, c, slot, ext.slice[ext.off..]);
                } else {
                    c.woff = 0;
                    c.wlen = 0;
                    ext.slice = "";
                    ext.off = 0;
                    c.has_ext_body = false;
                    c.write_armed = false;
                    if (c.close_after) {
                        closer.close(slot);
                    } else if (c.incomplete_since_ms == 0 or phases[slot] == 2 or phases[slot] == 5) {
                        const next_rbuf = server.activeReadSlice(gpa, slot, c, b, stream_buf, &stream_owner, srv.limits);
                        if (c.rlen < next_rbuf.len) {
                            queueRecv(&ring, c, slot, next_rbuf[c.rlen..]);
                        }
                    }
                }
            }
        }
    }
}
