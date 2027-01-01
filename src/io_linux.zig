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
        // Not earlier: an operation in the ring may still use these buffers.
        server.cleanupConnStream(self.gpa, slot, c, self.stream_owner);
        self.slab.exts[slot].drop();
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
        if (server.testBackend() == .io_uring) @panic("this kernel or container does not allow io_uring");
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
    if (srv.limits.tls) server.armTls(gpa, &srv.tls_identity, srv.limits);
    defer if (srv.limits.tls) server.disarmTls();

    const stream_buf = gpa.alloc(u8, server.streamCap(srv.limits)) catch return;
    defer gpa.free(stream_buf);
    var stream_owner: ?usize = null;

    const tag_accept: u64 = 1 << 62;
    const tag_read: u64 = Tags.read;
    const tag_write: u64 = Tags.write;
    const tag_inbox: u64 = 1 << 59;
    const tag_timer: u64 = 1 << 58;
    const tag_udp: u64 = 1 << 57;
    const tag_udp_timer: u64 = tag_udp | 1;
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

    // The kernel reads the timespec at submit, so it outlives the loop body.
    var udp_ts: linux.kernel_timespec = undefined;
    var udp_armed_at: i64 = 0;

    var cqes: [256]linux.io_uring_cqe = undefined;
    while (!srv.stop_flag.load(.acquire)) {
        _ = ring.submit_and_wait(1) catch continue;
        const count = ring.copy_cqes(&cqes, 0) catch continue;

        for (cqes[0..count]) |cqe| {
            if (cqe.user_data | 1 == tag_udp_timer) {
                if (cqe.user_data == tag_udp_timer) {
                    udp_armed_at = 0;
                } else {
                    if (cqe.res >= 0) udp.pump(srv);
                    if (ufd >= 0 and !srv.stop_flag.load(.acquire)) {
                        _ = ring.poll_add(tag_udp, ufd, posix.POLL.IN) catch {};
                    }
                }
                udp.runTimers();
                if (udp.waitMs()) |ms| {
                    const at = server.monotonicMs() + ms;
                    // A timer that fires early finds nothing due and is set again.
                    if (udp_armed_at == 0 or at < udp_armed_at) {
                        udp_ts = .{ .sec = @divTrunc(ms, 1000), .nsec = @mod(ms, 1000) * 1_000_000 };
                        if (ring.timeout(tag_udp_timer, &udp_ts, 0, 0)) |_| {
                            udp_armed_at = at;
                        } else |_| {}
                    }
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
                const got: usize = @intCast(cqe.res);
                const plain_at = c.rlen;
                c.rlen += got;
                const active_rbuf = server.activeReadSlice(gpa, slot, c, b, stream_buf, &stream_owner, srv.limits);
                if (!server.tlsUnwrap(slot, c, active_rbuf, plain_at, &b.wbuf)) {
                    closer.close(slot);
                    continue;
                }
                if (phases[slot] != 6) {
                    const inbound = server.classifyAndMaybeH2(
                        gpa,
                        slot,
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
                        if (c.hasPendingWrite() and !c.write_armed) {
                            _ = server.flushWrites(slot, c, &b.wbuf, ext);
                        }
                        closer.close(slot);
                        continue;
                    }
                    if (inbound == .http2) server.demoteStream(gpa, slot, c, b, active_rbuf, &stream_owner);
                    if (inbound == .http1) {
                        server.processHttp1(gpa, slot, c, b, ext, active_rbuf, body_buf, &stream_owner, srv.limits, srv.handler, use_fast, &phases[slot]);
                    }
                } else if (!server.pumpWebSocket(slot, active_rbuf, &c.rlen, &b.wbuf, &c.wlen, srv.handler)) {
                    closer.close(slot);
                    continue;
                }

                if (!server.sealOutgoing(slot, c, &b.wbuf)) {
                    closer.close(slot);
                    continue;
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
                if (c.woff < c.wlen or ext.off < ext.slice.len) {
                    const next = server.nextOutput(slot, c, &b.wbuf, ext) orelse {
                        closer.close(slot);
                        continue;
                    };
                    queueSend(&ring, c, slot, next);
                    continue;
                }
                server.outputSent(c, ext);
                c.write_armed = false;
            } else continue;

            // At most one recv and one send are in the ring, so anything beyond the send is the recv.
            const recv_queued = c.pending > @intFromBool(c.write_armed);
            const was_blocked = c.inputBlocked();

            // A send in the ring owns the output until it completes.
            if (!c.write_armed and was_blocked) {
                if (!server.flushAndResume(gpa, slot, c, b, ext, body_buf, stream_buf, &stream_owner, srv.limits, srv.handler, use_fast, &phases[slot], h2s[slot])) {
                    closer.close(slot);
                    continue;
                }
            }

            if ((cqe.user_data & tag_read) != 0 or was_blocked) {
                const was_incomplete = (c.incomplete_since_ms != 0);
                if ((phases[slot] == 2 or phases[slot] == 5 or (c.rlen > 0 and !c.inputBlocked())) and !c.close_after) {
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
            }

            if (c.hasPendingWrite()) {
                if (!c.write_armed) {
                    const next = server.nextOutput(slot, c, &b.wbuf, ext) orelse {
                        closer.close(slot);
                        continue;
                    };
                    c.write_armed = true;
                    queueSend(&ring, c, slot, next);
                }
                // Only an unfinished request is worth reading more for before the output is sent.
                if (c.rlen == 0 or c.inputBlocked()) continue;
            }
            if (c.close_after) {
                if (!c.hasPendingWrite()) closer.close(slot);
                continue;
            }
            if (recv_queued) continue;
            const next_rbuf = server.activeReadSlice(gpa, slot, c, b, stream_buf, &stream_owner, srv.limits);
            const space = server.readSpace(slot, c, next_rbuf);
            if (space > 0) {
                queueRecv(&ring, c, slot, next_rbuf[c.rlen..][0..space]);
            } else if (!c.hasPendingWrite()) {
                closer.close(slot);
            }
        }
    }
}
