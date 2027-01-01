const std = @import("std");
const posix = std.posix;
const conn = @import("conn.zig");
const server = @import("server.zig");
const h2 = @import("h2.zig");
const h3 = @import("h3.zig");
const h3_fixture = @import("h3_fixture.zig");
const h3_test_client = @import("h3_test_client.zig");
const hpack = @import("hpack.zig");
const qpack = @import("qpack.zig");
const quic = @import("quic.zig");
const quic_tls = @import("quic_tls.zig");
const transport = @import("transport.zig");
const tls_mod = @import("tls.zig");
const ws_mod = @import("ws.zig");
const grpc = @import("grpc.zig");

const large_static_asset = [_]u8{'A'} ** 65536;
const mid_static_asset = [_]u8{'C'} ** 20000;
const huge_static_asset = [_]u8{'B'} ** (2 * 1024 * 1024);

fn testHandler(req: *const conn.Request, resp: *conn.Response) void {
    if (std.mem.eql(u8, req.target, "/large-asset")) {
        resp.setHeader("content-type", "application/octet-stream") catch {};
        resp.body = &large_static_asset;
        return;
    }
    if (std.mem.eql(u8, req.target, "/mid-asset")) {
        resp.setHeader("content-type", "application/octet-stream") catch {};
        resp.body = &mid_static_asset;
        return;
    }
    if (std.mem.eql(u8, req.target, "/huge-asset")) {
        resp.setHeader("content-type", "application/octet-stream") catch {};
        resp.body = &huge_static_asset;
        return;
    }
    if (std.mem.eql(u8, req.target, "/plaintext")) {
        resp.setHeader("content-type", "text/plain; charset=utf-8") catch {};
        resp.body = conn.plaintext_body;
        return;
    }
    if (std.mem.eql(u8, req.target, "/document")) {
        resp.setHeader("content-type", "application/json") catch {};
        resp.body = conn.documentBody(resp.scratch[0..64]);
        return;
    }
    if (std.mem.eql(u8, req.target, "/echo")) {
        resp.setHeader("content-type", "application/octet-stream") catch {};
        resp.body = req.body;
        return;
    }
    if (std.mem.eql(u8, req.target, "/body-len")) {
        resp.setHeader("content-type", "text/plain") catch {};
        _ = resp.formatBody("len={d}", .{req.body.len});
        return;
    }
    if (std.mem.eql(u8, req.target, "/teapot")) {
        resp.status = 418;
        resp.body = "short and stout";
        return;
    }
    if (std.mem.eql(u8, req.target, "/custom-299")) {
        resp.status = 299;
        resp.body = "custom";
        return;
    }
    if (std.mem.eql(u8, req.target, "/chunked-out")) {
        resp.setHeader("content-type", "text/plain") catch {};
        resp.setDateHeader() catch {};
        resp.setChunkedChunks(&.{ "Hello", ", ", "Chunked!" }) catch {};
        return;
    }
    if (std.mem.eql(u8, req.target, "/rest-item")) {
        resp.setHeader("content-type", "text/plain") catch {};
        _ = resp.formatBody("method={s}:body={s}", .{ @tagName(req.method), req.body });
        return;
    }
    resp.status = 404;
    resp.body = "not found";
}

fn drive(
    input: []const u8,
    limits: conn.Limits,
    out_buf: []u8,
) struct { written: []const u8, keep_open: bool, remain: usize } {
    const gpa = std.testing.allocator;
    const rbuf = gpa.alloc(u8, @max(input.len + 16, limits.max_head_len + 64)) catch unreachable;
    defer gpa.free(rbuf);
    const body_buf = gpa.alloc(u8, limits.max_body_len) catch unreachable;
    defer gpa.free(body_buf);

    @memcpy(rbuf[0..input.len], input);
    var rlen: usize = input.len;
    var wlen: usize = 0;
    var sent_continue = false;
    var ext_body: []const u8 = "";

    const step = conn.processBuffer(
        rbuf,
        &rlen,
        out_buf,
        &wlen,
        body_buf,
        limits,
        testHandler,
        false,
        &sent_continue,
        &ext_body,
    );

    return .{
        .written = out_buf[0..wlen],
        .keep_open = step.keep_open,
        .remain = rlen,
    };
}

test "single and reused-connection plaintext, HEAD, and Connection: close" {
    var out: [4096]u8 = undefined;

    // Two keep-alive requests in sequence
    const two_reqs =
        "GET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "GET /document HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const res1 = drive(two_reqs, .{}, &out);
    try std.testing.expect(res1.keep_open);
    try std.testing.expectEqual(@as(usize, 0), res1.remain);
    try std.testing.expect(std.mem.find(u8, res1.written, "Hello, World!") != null);
    try std.testing.expect(std.mem.find(u8, res1.written, "{\"message\":\"Hello, World!\"}") != null);

    // HEAD omits body bytes but keeps Content-Length: 13
    const head_req = "HEAD /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const res_head = drive(head_req, .{}, &out);
    try std.testing.expect(res_head.keep_open);
    try std.testing.expect(std.mem.find(u8, res_head.written, "content-length: 13\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, res_head.written, "\r\n\r\n"));

    // Connection: close closes after answering the first request and ignores trailing bytes
    const close_req =
        "GET /plaintext HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n" ++
        "GET /document HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const res_close = drive(close_req, .{}, &out);
    try std.testing.expect(!res_close.keep_open);
    try std.testing.expectEqual(@as(usize, 0), res_close.remain);
    try std.testing.expect(std.mem.find(u8, res_close.written, "{\"message\"") == null);
}

test "malformed and smuggled requests are rejected and never parse leftover bytes" {
    var out: [4096]u8 = undefined;

    // Disagreeing Content-Length followed by a smuggled GET
    const smuggled_cl =
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\nContent-Length: 99\r\n\r\n" ++
        "GET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const r1 = drive(smuggled_cl, .{}, &out);
    try std.testing.expect(!r1.keep_open);
    try std.testing.expectEqual(@as(usize, 0), r1.remain);
    try std.testing.expect(std.mem.startsWith(u8, r1.written, "HTTP/1.1 400"));
    try std.testing.expect(std.mem.find(u8, r1.written, "Hello, World!") == null);

    // Content-Length + Transfer-Encoding together followed by smuggled GET
    const smuggled_te =
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "GET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const r2 = drive(smuggled_te, .{}, &out);
    try std.testing.expect(!r2.keep_open);
    try std.testing.expectEqual(@as(usize, 0), r2.remain);
    try std.testing.expect(std.mem.startsWith(u8, r2.written, "HTTP/1.1 400"));
    try std.testing.expect(std.mem.find(u8, r2.written, "Hello, World!") == null);

    // Invalid chunk framing followed by smuggled GET
    const bad_chunk =
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "ZZ\r\nGET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const r3 = drive(bad_chunk, .{}, &out);
    try std.testing.expect(!r3.keep_open);
    try std.testing.expectEqual(@as(usize, 0), r3.remain);
    try std.testing.expect(std.mem.startsWith(u8, r3.written, "HTTP/1.1 400"));
    try std.testing.expect(std.mem.find(u8, r3.written, "Hello, World!") == null);

    // Good request followed by bad request keeps first 200 intact and rejects second
    const good_then_bad =
        "GET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "GET /plaintext HTTP/1.1\r\nNoHostHeader: 1\r\n\r\n";
    const r4 = drive(good_then_bad, .{}, &out);
    try std.testing.expect(!r4.keep_open);
    try std.testing.expect(std.mem.find(u8, r4.written, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.find(u8, r4.written, "HTTP/1.1 400 Bad Request") != null);
}

test "exact header and body limits, Expect: 100-continue, HTTP/1.0, and 405" {
    var out: [4096]u8 = undefined;

    // Header limit boundary: 64 bytes exact passes, 65 bytes fails with 431
    const exact_req = "GET /plaintext HTTP/1.1\r\nHost: localhost\r\nX-Pad: 12345678901\r\n\r\n";
    try std.testing.expectEqual(@as(usize, 64), exact_req.len);
    const ok_64 = drive(exact_req, .{ .max_head_len = 64 }, &out);
    try std.testing.expect(ok_64.keep_open);
    try std.testing.expect(std.mem.startsWith(u8, ok_64.written, "HTTP/1.1 200 OK"));

    const over_req = "GET /plaintext HTTP/1.1\r\nHost: localhost\r\nX-Pad: 123456789012\r\n\r\n";
    try std.testing.expectEqual(@as(usize, 65), over_req.len);
    const fail_65 = drive(over_req, .{ .max_head_len = 64 }, &out);
    try std.testing.expect(!fail_65.keep_open);
    try std.testing.expect(std.mem.startsWith(u8, fail_65.written, "HTTP/1.1 431"));

    // Body limit boundary: exact 8 bytes passes, 9 bytes fails with 413
    const body_exact = "POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 8\r\n\r\nABCDEFGH";
    const ok_body = drive(body_exact, .{ .max_body_len = 8 }, &out);
    try std.testing.expect(ok_body.keep_open);
    try std.testing.expect(std.mem.endsWith(u8, ok_body.written, "ABCDEFGH"));

    const body_over = "POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 9\r\n\r\nABCDEFGHI";
    const fail_body = drive(body_over, .{ .max_body_len = 8 }, &out);
    try std.testing.expect(!fail_body.keep_open);
    try std.testing.expect(std.mem.startsWith(u8, fail_body.written, "HTTP/1.1 413"));

    // Expect: 100-continue emits 100 Continue followed by 200 OK
    const exp_req = "POST /echo HTTP/1.1\r\nHost: a\r\nExpect: 100-continue\r\nContent-Length: 5\r\n\r\nhello";
    const ok_exp = drive(exp_req, .{}, &out);
    try std.testing.expect(std.mem.startsWith(u8, ok_exp.written, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK"));
    try std.testing.expect(std.mem.endsWith(u8, ok_exp.written, "hello"));

    // HTTP/1.0 answers once and closes
    const h10_req = "GET /plaintext HTTP/1.0\r\n\r\n";
    const ok_h10 = drive(h10_req, .{}, &out);
    try std.testing.expect(!ok_h10.keep_open);
    try std.testing.expect(std.mem.startsWith(u8, ok_h10.written, "HTTP/1.1 200 OK"));

    // Method outside GET, HEAD, POST with intact framing returns 405 and leaves connection usable
    const m405_then_get =
        "PUT /item HTTP/1.1\r\nHost: a\r\n\r\n" ++
        "GET /plaintext HTTP/1.1\r\nHost: a\r\n\r\n";
    const ok_405 = drive(m405_then_get, .{}, &out);
    try std.testing.expect(ok_405.keep_open);
    try std.testing.expect(std.mem.startsWith(u8, ok_405.written, "HTTP/1.1 405 Method Not Allowed"));
    try std.testing.expect(std.mem.find(u8, ok_405.written, "Hello, World!") != null);
}

fn runTestServer(srv: *server.Server) void {
    srv.run() catch {};
}

test "incomplete request is closed after idle_timeout_ms without sending a response" {
    const port: u16 = 19190;
    var srv = server.Server.init("127.0.0.1", port, testHandler, .{
        .idle_timeout_ms = 50,
        .workers = 1,
    });
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});

    // Wait briefly for listener to bind
    var ts_wait: posix.timespec = .{ .sec = 0, .nsec = 30 * std.time.ns_per_ms };
    _ = posix.system.nanosleep(&ts_wait, null);

    const ip4 = try std.Io.net.Ip4Address.parse("127.0.0.1", port);
    const addr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = @bitCast(ip4.bytes),
    };

    const rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    try std.testing.expectEqual(posix.E.SUCCESS, posix.errno(rc));
    const fd: posix.fd_t = @intCast(rc);
    defer _ = posix.system.close(fd);

    try std.testing.expectEqual(
        posix.E.SUCCESS,
        posix.errno(posix.system.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in))),
    );

    // Send an incomplete HTTP/1.1 head (no terminating \r\n\r\n)
    const partial = "GET /plaintext HTTP/1.1\r\nHost: localhost\r\n";
    _ = posix.system.write(fd, partial.ptr, partial.len);

    // Wait past the 50ms idle timeout; server must close with 0 bytes written
    var rbuf: [128]u8 = undefined;
    const read_rc = posix.system.read(fd, &rbuf, rbuf.len);
    try std.testing.expectEqual(posix.E.SUCCESS, posix.errno(read_rc));
    try std.testing.expectEqual(@as(usize, 0), @as(usize, @intCast(read_rc)));

    srv.stop();
    th.join();
}

test "arbitrary status codes (418, 299) and Server.listen synchronous validation" {
    var out: [4096]u8 = undefined;

    const r418 = drive("GET /teapot HTTP/1.1\r\nHost: a\r\n\r\n", .{}, &out);
    try std.testing.expect(r418.keep_open);
    try std.testing.expect(std.mem.startsWith(u8, r418.written, "HTTP/1.1 418 I'm a teapot\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, r418.written, "short and stout"));

    const r299 = drive("GET /custom-299 HTTP/1.1\r\nHost: a\r\n\r\n", .{}, &out);
    try std.testing.expect(r299.keep_open);
    try std.testing.expect(std.mem.startsWith(u8, r299.written, "HTTP/1.1 299 Status\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, r299.written, "custom"));

    var bad_srv = server.Server.init("not-an-ip", 19191, testHandler, .{});
    try std.testing.expectError(error.BadAddress, bad_srv.listen());
}

test "listen refuses a limit that is not implemented before bind" {
    const cases = [_]conn.Limits{
        .{ .websocket_h2 = true },
        .{ .tls_resumption = true },
        .{ .qpack_capacity = 4096 },
    };
    for (cases) |limits| {
        var srv = server.Server.init("127.0.0.1", 0, testHandler, limits);
        try std.testing.expectError(error.Unsupported, srv.listen());
        try std.testing.expect(srv.bound_lfd < 0);
    }
}

test "live-socket large POST body (>16 KiB read_cap up to 1 MiB) streams into worker stream_buf" {
    const port: u16 = 19192;
    var srv = server.Server.init("127.0.0.1", port, testHandler, .{
        .workers = 1,
    });
    try srv.listen();
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }

    const ip4 = try std.Io.net.Ip4Address.parse("127.0.0.1", port);
    const addr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = @bitCast(ip4.bytes),
    };

    const rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    try std.testing.expectEqual(posix.E.SUCCESS, posix.errno(rc));
    const fd: posix.fd_t = @intCast(rc);
    defer _ = posix.system.close(fd);

    try std.testing.expectEqual(
        posix.E.SUCCESS,
        posix.errno(posix.system.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in))),
    );

    const head = "POST /body-len HTTP/1.1\r\nHost: localhost\r\nContent-Length: 100000\r\n\r\n";
    _ = posix.system.write(fd, head.ptr, head.len);

    const gpa = std.testing.allocator;
    const payload = try gpa.alloc(u8, 100_000);
    defer gpa.free(payload);
    @memset(payload, 'Z');

    var woff: usize = 0;
    while (woff < payload.len) {
        const wrc = posix.system.write(fd, payload[woff..].ptr, payload.len - woff);
        try std.testing.expectEqual(posix.E.SUCCESS, posix.errno(wrc));
        woff += @intCast(wrc);
    }

    var rbuf: [256]u8 = undefined;
    const rrc = posix.system.read(fd, &rbuf, rbuf.len);
    try std.testing.expectEqual(posix.E.SUCCESS, posix.errno(rrc));
    const got = rbuf[0..@intCast(rrc)];
    try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, got, "len=100000"));
}

test "vectored writev streams 64 KiB response body (>16 KiB write_cap) zero-copy" {
    const port: u16 = 19193;
    var srv = server.Server.init("127.0.0.1", port, testHandler, .{
        .workers = 1,
    });
    try srv.listen();
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }

    const ip4 = try std.Io.net.Ip4Address.parse("127.0.0.1", port);
    const addr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = @bitCast(ip4.bytes),
    };

    const rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    try std.testing.expectEqual(posix.E.SUCCESS, posix.errno(rc));
    const fd: posix.fd_t = @intCast(rc);
    defer _ = posix.system.close(fd);

    try std.testing.expectEqual(
        posix.E.SUCCESS,
        posix.errno(posix.system.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in))),
    );

    const req = "GET /large-asset HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
    _ = posix.system.write(fd, req.ptr, req.len);

    const gpa = std.testing.allocator;
    const recv_buf = try gpa.alloc(u8, 70_000);
    defer gpa.free(recv_buf);

    var total: usize = 0;
    while (total < recv_buf.len) {
        const rrc = posix.system.read(fd, recv_buf[total..].ptr, recv_buf.len - total);
        try std.testing.expectEqual(posix.E.SUCCESS, posix.errno(rrc));
        const n: usize = @intCast(rrc);
        if (n == 0) break;
        total += n;
    }

    const full = recv_buf[0..total];
    try std.testing.expect(std.mem.startsWith(u8, full, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.find(u8, full, "content-length: 65536\r\n") != null);
    const hdr_end = std.mem.find(u8, full, "\r\n\r\n").? + 4;
    try std.testing.expectEqual(@as(usize, 65536), full.len - hdr_end);
}

test "a slow reader still receives a body larger than the write buffer" {
    var srv = server.Server.init("127.0.0.1", 0, testHandler, .{
        .workers = 1,
    });
    try srv.listen();
    const port = std.mem.bigToNative(u16, srv.bound_addr.port);
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }

    const ip4 = try std.Io.net.Ip4Address.parse("127.0.0.1", port);
    const addr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = @bitCast(ip4.bytes),
    };

    const rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    try std.testing.expectEqual(posix.E.SUCCESS, posix.errno(rc));
    const fd: posix.fd_t = @intCast(rc);
    defer _ = posix.system.close(fd);

    const timeout = posix.timeval{ .sec = 3, .usec = 0 };
    try std.testing.expectEqual(
        posix.E.SUCCESS,
        posix.errno(posix.system.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&timeout), @sizeOf(posix.timeval))),
    );
    const small: u32 = 2048;
    _ = posix.system.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVBUF, std.mem.asBytes(&small), @sizeOf(u32));

    try std.testing.expectEqual(
        posix.E.SUCCESS,
        posix.errno(posix.system.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in))),
    );

    const req = "GET /huge-asset HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
    _ = posix.system.write(fd, req.ptr, req.len);

    const gpa = std.testing.allocator;
    const recv_buf = try gpa.alloc(u8, huge_static_asset.len + 4096);
    defer gpa.free(recv_buf);

    var total: usize = 0;
    while (total < recv_buf.len) {
        const rrc = posix.system.read(fd, recv_buf[total..].ptr, @min(@as(usize, 4096), recv_buf.len - total));
        const err = posix.errno(rrc);
        if (err == .AGAIN or err == .TIMEDOUT) break;
        try std.testing.expectEqual(posix.E.SUCCESS, err);
        const n: usize = @intCast(rrc);
        if (n == 0) break;
        total += n;
        const pause = posix.timespec{ .sec = 0, .nsec = 2_000_000 };
        _ = posix.system.nanosleep(&pause, null);
    }

    const full = recv_buf[0..total];
    try std.testing.expect(std.mem.startsWith(u8, full, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.find(u8, full, "content-length: 2097152\r\n") != null);
    const hdr_end = std.mem.find(u8, full, "\r\n\r\n").? + 4;
    try std.testing.expectEqual(huge_static_asset.len, full.len - hdr_end);
}

test "extended HTTP methods (PUT/DELETE/OPTIONS/PATCH), IMF-fixdate Date header, and chunked response encoding" {
    var out: [4096]u8 = undefined;
    const ext_limits: conn.Limits = .{ .allow_extended_methods = true };

    const put_req = "PUT /rest-item HTTP/1.1\r\nHost: a\r\nContent-Length: 7\r\n\r\nupdated";
    const r_put = drive(put_req, ext_limits, &out);
    try std.testing.expect(r_put.keep_open);
    try std.testing.expect(std.mem.endsWith(u8, r_put.written, "method=PUT:body=updated"));

    const del_req = "DELETE /rest-item HTTP/1.1\r\nHost: a\r\n\r\n";
    const r_del = drive(del_req, ext_limits, &out);
    try std.testing.expect(r_del.keep_open);
    try std.testing.expect(std.mem.endsWith(u8, r_del.written, "method=DELETE:body="));

    const patch_req = "PATCH /rest-item HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\ndelta";
    const r_patch = drive(patch_req, ext_limits, &out);
    try std.testing.expect(r_patch.keep_open);
    try std.testing.expect(std.mem.endsWith(u8, r_patch.written, "method=PATCH:body=delta"));

    const opt_req = "OPTIONS /rest-item HTTP/1.1\r\nHost: a\r\n\r\n";
    const r_opt = drive(opt_req, ext_limits, &out);
    try std.testing.expect(r_opt.keep_open);
    try std.testing.expect(std.mem.endsWith(u8, r_opt.written, "method=OPTIONS:body="));

    // Verify IMF-fixdate epoch formatting (RFC 9110 §5.6.7 example: Sun, 06 Nov 1994 08:49:37 GMT = 784111777)
    var date_buf: [29]u8 = undefined;
    const formatted = @import("response.zig").formatImfFixdate(784111777, &date_buf);
    try std.testing.expectEqualStrings("Sun, 06 Nov 1994 08:49:37 GMT", formatted);

    // Verify chunked response encoding + cached Date header
    const chunk_req = "GET /chunked-out HTTP/1.1\r\nHost: a\r\n\r\n";
    const r_chunk = drive(chunk_req, .{}, &out);
    try std.testing.expect(r_chunk.keep_open);
    try std.testing.expect(std.mem.find(u8, r_chunk.written, "transfer-encoding: chunked\r\n") != null);
    try std.testing.expect(std.mem.find(u8, r_chunk.written, "content-length:") == null);
    try std.testing.expect(std.mem.find(u8, r_chunk.written, "date: ") != null);
    try std.testing.expect(std.mem.endsWith(u8, r_chunk.written, "\r\n\r\n5\r\nHello\r\n2\r\n, \r\n8\r\nChunked!\r\n0\r\n\r\n"));
}

test "HTTP/2 connection preface is rejected without a response" {
    var out: [4096]u8 = undefined;

    const h2_res = drive(transport.h2_connection_preface, .{}, &out);
    try std.testing.expect(!h2_res.keep_open);
    try std.testing.expectEqual(@as(usize, 0), h2_res.written.len);

    // The first Host is used. Whitespace in Host is rejected.
    const two_hosts = "GET /plaintext HTTP/1.1\r\nHost: first.example\r\nHost: second.example\r\n\r\n";
    const r_two_hosts = drive(two_hosts, .{}, &out);
    try std.testing.expect(r_two_hosts.keep_open);
    try std.testing.expect(std.mem.startsWith(u8, r_two_hosts.written, "HTTP/1.1 200 OK"));

    const space_host = "GET /plaintext HTTP/1.1\r\nHost: bad host\r\n\r\n";
    const r_space = drive(space_host, .{}, &out);
    try std.testing.expect(!r_space.keep_open);
    try std.testing.expect(std.mem.startsWith(u8, r_space.written, "HTTP/1.1 400 Bad Request"));

    // Multi-token Connection header containing close
    const multi_conn = "GET /plaintext HTTP/1.1\r\nHost: a\r\nConnection: keep-alive, close\r\n\r\n";
    const r_multi = drive(multi_conn, .{}, &out);
    try std.testing.expect(!r_multi.keep_open);
    try std.testing.expect(std.mem.startsWith(u8, r_multi.written, "HTTP/1.1 200 OK"));

    // Unsupported method with broken framing (disagreeing Content-Length) must close and never parse leftover
    const bad_method_framing =
        "DELETE /item HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\nContent-Length: 8\r\n\r\n" ++
        "GET /plaintext HTTP/1.1\r\nHost: a\r\n\r\n";
    const r_bad_mf = drive(bad_method_framing, .{}, &out);
    try std.testing.expect(!r_bad_mf.keep_open);
    try std.testing.expectEqual(@as(usize, 0), r_bad_mf.remain);
    try std.testing.expect(std.mem.startsWith(u8, r_bad_mf.written, "HTTP/1.1 400 Bad Request"));
    try std.testing.expect(std.mem.find(u8, r_bad_mf.written, "Hello, World!") == null);

    // Three well-formed pipelined requests with distinct targets answered in order
    const three_pipe =
        "GET /plaintext HTTP/1.1\r\nHost: a\r\n\r\n" ++
        "GET /document HTTP/1.1\r\nHost: a\r\n\r\n" ++
        "POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\n\r\nping";
    const r_three = drive(three_pipe, .{}, &out);
    try std.testing.expect(r_three.keep_open);
    try std.testing.expectEqual(@as(usize, 0), r_three.remain);
    const idx1 = std.mem.find(u8, r_three.written, "Hello, World!").?;
    const idx2 = std.mem.find(u8, r_three.written, "{\"message\":\"Hello, World!\"}").?;
    const idx3 = std.mem.find(u8, r_three.written, "ping").?;
    try std.testing.expect(idx1 < idx2 and idx2 < idx3);
}

const h2_end_stream: u8 = 0x1;
const h2_end_headers: u8 = 0x4;

fn h2Get(buf: []u8, method: []const u8, path: []const u8, authority: []const u8, extra_block: []const u8, stream_id: u31, end_stream: bool) usize {
    var pos: usize = 0;
    @memcpy(buf[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(buf, &pos, .settings, 0, 0, &.{});
    var block: [256]u8 = undefined;
    const bn = h2.encodeRequest(&block, method, path, authority, extra_block);
    const flags: u8 = h2_end_headers | if (end_stream) h2_end_stream else 0;
    h2.appendFrame(buf, &pos, .headers, flags, stream_id, block[0..bn]);
    return pos;
}

/// Change the `:scheme` of a request built by `h2Get` to `https`.
fn h2UseHttps(built: []u8) void {
    const at = std.mem.find(u8, built, &.{ 0x82, 0x86 }).?;
    built[at + 1] = 0x87;
}

fn h2Serve(input: []const u8, limits: conn.Limits, handler: conn.Handler, out: []u8) !h2.ServeResult {
    const gpa = std.testing.allocator;
    const body = try gpa.alloc(u8, @max(limits.requestBodyCap(), 64));
    defer gpa.free(body);
    return h2.serveBuffer(gpa, input, limits, handler, out, body);
}

fn h2Observe(req: *const conn.Request, resp: *conn.Response) void {
    resp.setHeader("content-type", "text/plain") catch {};
    resp.setHeader("connection", "close") catch {};
    resp.setHeader("transfer-encoding", "chunked") catch {};
    _ = resp.formatBody("{s} {s} host={s} ver={s}", .{
        @tagName(req.method),
        req.target,
        req.header("host") orelse "-",
        @tagName(req.version),
    });
}

test "HTTP/2 one retrieval, header mapping, stripped hop headers, second stream" {
    var built: [512]u8 = undefined;
    const n1 = h2Get(&built, "GET", "/plaintext", "ex.ample", &.{}, 1, true);
    var out: [4096]u8 = undefined;
    const one = try h2Serve(built[0..n1], .{}, h2Observe, &out);
    try std.testing.expect(one.keep_open);
    try std.testing.expectEqual(@as(usize, 1), one.handler_calls);
    try std.testing.expect(std.mem.find(u8, one.written, "GET /plaintext host=ex.ample ver=http_2") != null);
    try std.testing.expect(std.mem.find(u8, one.written, "connection") == null);
    try std.testing.expect(std.mem.find(u8, one.written, "transfer-encoding") == null);

    var block: [128]u8 = undefined;
    const b1 = h2.encodeRequest(block[0..64], "GET", "/one", "a", &.{});
    const b2 = h2.encodeRequest(block[64..], "GET", "/two", "a", &.{});
    var req: [512]u8 = undefined;
    var pos: usize = 0;
    @memcpy(req[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(&req, &pos, .settings, 0, 0, &.{});
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 1, block[0..b1]);
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 3, block[64..][0..b2]);
    const two = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(usize, 2), two.handler_calls);
    const first = std.mem.find(u8, two.written, "GET /one").?;
    const second = std.mem.find(u8, two.written, "GET /two").?;
    try std.testing.expect(first < second);
}

test "HTTP/2 illegal framing does not call the handler" {
    var out: [4096]u8 = undefined;
    var req: [512]u8 = undefined;

    var pos: usize = 0;
    @memcpy(req[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(&req, &pos, .data, 0, 0, "x");
    const data0 = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expect(!data0.keep_open);
    try std.testing.expectEqual(@as(usize, 0), data0.handler_calls);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.protocol), data0.goaway_code.?);

    pos = 0;
    @memcpy(req[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(&req, &pos, .settings, 0, 0, &.{});
    var block: [64]u8 = undefined;
    const bn = h2.encodeRequest(&block, "GET", "/plaintext", "a", &.{});
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 2, block[0..bn]);
    const even = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(usize, 0), even.handler_calls);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.protocol), even.goaway_code.?);

    var big_hdr: [9]u8 = undefined;
    const big = transport.FrameHeader{ .length = 16385, .frame_type = .settings, .flags = 0, .stream_id = 0 };
    big.encode(&big_hdr);
    var big_req: [64]u8 = undefined;
    @memcpy(big_req[0..h2.preface.len], h2.preface);
    @memcpy(big_req[h2.preface.len..][0..9], &big_hdr);
    const oversized = try h2Serve(big_req[0 .. h2.preface.len + 9], .{}, h2Observe, &out);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.frame_size), oversized.goaway_code.?);

    pos = h2Get(&req, "GET", "/plaintext", "a", &.{}, 1, true);
    h2.appendFrame(&req, &pos, .ping, 0, 0, "01234567");
    const ping = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expect(ping.keep_open);
    try std.testing.expect(std.mem.find(u8, ping.written, "01234567") != null);

    pos = 0;
    @memcpy(req[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(&req, &pos, .settings, 0, 0, &.{});
    h2.appendFrame(&req, &pos, .push_promise, 0, 1, &.{ 0, 0, 0, 0 });
    const push = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(usize, 0), push.handler_calls);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.protocol), push.goaway_code.?);
}

test "HTTP/2 multiplex, reset, body, HEAD, and limits" {
    var out: [8192]u8 = undefined;
    var batch: [1024]u8 = undefined;
    var pos: usize = 0;
    @memcpy(batch[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(&batch, &pos, .settings, 0, 0, &.{});
    var blocks: [3][64]u8 = undefined;
    const paths = [_][]const u8{ "/one", "/two", "/three" };
    const ids = [_]u31{ 1, 3, 5 };
    for (paths, ids, 0..) |path, id, i| {
        const bn = h2.encodeRequest(&blocks[i], "GET", path, "a", &.{});
        h2.appendFrame(&batch, &pos, .headers, h2_end_headers | h2_end_stream, id, blocks[i][0..bn]);
    }
    const batch_len = pos;
    var round: usize = 0;
    while (round < 100) : (round += 1) {
        const got = try h2Serve(batch[0..batch_len], .{}, h2Observe, &out);
        try std.testing.expectEqual(@as(usize, 3), got.handler_calls);
        const a = std.mem.find(u8, got.written, "/one").?;
        const b = std.mem.find(u8, got.written, "/two").?;
        const c = std.mem.find(u8, got.written, "/three").?;
        try std.testing.expect(a < b and b < c);
    }

    var req: [768]u8 = undefined;
    pos = 0;
    @memcpy(req[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(&req, &pos, .settings, 0, 0, &.{});
    var block: [128]u8 = undefined;
    const open_n = h2.encodeRequest(&block, "GET", "/one", "a", &.{});
    h2.appendFrame(&req, &pos, .headers, h2_end_headers, 1, block[0..open_n]);
    var rst: [4]u8 = .{ 0, 0, 0, 0x8 };
    h2.appendFrame(&req, &pos, .rst_stream, 0, 1, &rst);
    const ok_n = h2.encodeRequest(&block, "GET", "/two", "a", &.{});
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 3, block[0..ok_n]);
    const cancelled = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(usize, 1), cancelled.handler_calls);
    try std.testing.expect(std.mem.find(u8, cancelled.written, "/one") == null);
    try std.testing.expect(std.mem.find(u8, cancelled.written, "/two") != null);

    const limited = try h2Serve(batch[0..batch_len], .{ .max_concurrent_streams = 1 }, h2Observe, &out);
    try std.testing.expect(limited.handler_calls >= 1);
    try std.testing.expect(limited.handler_calls < 3);

    var post: [256]u8 = undefined;
    pos = 0;
    @memcpy(post[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(&post, &pos, .settings, 0, 0, &.{});
    const cl = [_]u8{ 0x0f, 0x0d, 0x01, '4' }; // content-length: 4, name index 28
    const pn = h2.encodeRequest(&block, "POST", "/echo", "a", &cl);
    h2.appendFrame(&post, &pos, .headers, h2_end_headers, 1, block[0..pn]);
    h2.appendFrame(&post, &pos, .data, h2_end_stream, 1, "ping");
    const echoed = try h2Serve(post[0..pos], .{}, testHandler, &out);
    try std.testing.expectEqual(@as(usize, 1), echoed.handler_calls);
    try std.testing.expect(std.mem.find(u8, echoed.written, "ping") != null);

    h2.appendFrame(&post, &pos, .headers, h2_end_headers, 3, block[0..pn]);
    h2.appendFrame(&post, &pos, .data, h2_end_stream, 3, "ping!");
    // The buffer above was already served. Build a fresh mismatch request.
    var bad: [256]u8 = undefined;
    var bp: usize = 0;
    @memcpy(bad[0..h2.preface.len], h2.preface);
    bp = h2.preface.len;
    h2.appendFrame(&bad, &bp, .settings, 0, 0, &.{});
    h2.appendFrame(&bad, &bp, .headers, h2_end_headers, 1, block[0..pn]);
    h2.appendFrame(&bad, &bp, .data, h2_end_stream, 1, "ping!");
    const mismatch = try h2Serve(bad[0..bp], .{}, testHandler, &out);
    try std.testing.expectEqual(@as(usize, 0), mismatch.handler_calls);

    var head_req: [256]u8 = undefined;
    const hn = h2Get(&head_req, "HEAD", "/plaintext", "a", &.{}, 1, true);
    const head = try h2Serve(head_req[0..hn], .{}, testHandler, &out);
    try std.testing.expectEqual(@as(usize, 1), head.handler_calls);
    try std.testing.expect(std.mem.find(u8, head.written, "Hello, World!") == null);

    var over: [256]u8 = undefined;
    var op: usize = 0;
    @memcpy(over[0..h2.preface.len], h2.preface);
    op = h2.preface.len;
    h2.appendFrame(&over, &op, .settings, 0, 0, &.{});
    const cl1 = [_]u8{ 0x0f, 0x0d, 0x01, '1' };
    const on = h2.encodeRequest(&block, "POST", "/echo", "a", &cl1);
    h2.appendFrame(&over, &op, .headers, h2_end_headers, 1, block[0..on]);
    h2.appendFrame(&over, &op, .data, h2_end_stream, 1, "ab");
    const too_big = try h2Serve(over[0..op], .{ .max_body_len = 1 }, testHandler, &out);
    try std.testing.expectEqual(@as(usize, 0), too_big.handler_calls);

    var exact: [256]u8 = undefined;
    var ep: usize = 0;
    @memcpy(exact[0..h2.preface.len], h2.preface);
    ep = h2.preface.len;
    h2.appendFrame(&exact, &ep, .settings, 0, 0, &.{});
    h2.appendFrame(&exact, &ep, .headers, h2_end_headers, 1, block[0..on]);
    h2.appendFrame(&exact, &ep, .data, h2_end_stream, 1, "a");
    const exact_body = try h2Serve(exact[0..ep], .{ .max_body_len = 1 }, testHandler, &out);
    try std.testing.expectEqual(@as(usize, 1), exact_body.handler_calls);
    try std.testing.expect(std.mem.find(u8, exact_body.written, "a") != null);
}

test "HTTP/2 measurement report is not a speed claim" {
    var dst: [512]u8 = undefined;
    const rows = [_]h2.H2Row{
        .{ .workload = "h2-plaintext-keepalive", .rps = 10, .p50_ms = 1.5, .p99_ms = 4.25 },
        .{ .workload = "h2-plaintext-multiplex", .rps = 20, .p50_ms = 2, .p99_ms = 8 },
    };
    const text = h2.formatH2Measurement(&dst, "test-cpu", "zig build rank -- --protocol h2", &rows);
    try std.testing.expect(std.mem.find(u8, text, "h2-plaintext-keepalive") != null);
    try std.testing.expect(std.mem.find(u8, text, "h2-plaintext-multiplex") != null);
    try std.testing.expect(std.mem.find(u8, text, "rps:") != null);
    try std.testing.expect(std.mem.find(u8, text, "p50_ms:") != null);
    try std.testing.expect(std.mem.find(u8, text, "p99_ms:") != null);
    try std.testing.expect(std.mem.find(u8, text, "test-cpu") != null);
    try std.testing.expect(std.mem.find(u8, text, "zig build rank -- --protocol h2") != null);
    try std.testing.expect(std.mem.find(u8, text, "fastest") == null);
    try std.testing.expect(std.mem.find(u8, text, "lead") == null);
    try std.testing.expectEqual(h2.FirstBytes.http1, h2.classifyFirstBytes("GET / HTTP/1.1\r\n"));
    try std.testing.expectEqual(h2.FirstBytes.need_more, h2.classifyFirstBytes("PRI * "));
    try std.testing.expectEqual(h2.FirstBytes.refuse, h2.classifyFirstBytes("PRI * X"));
    try std.testing.expectEqual(h2.FirstBytes.http2, h2.classifyFirstBytes(h2.preface));
    try std.testing.expectEqual(h2.FirstBytes.refuse, h2.classifyFirstBytes(&.{ 0x16, 0x03, 0x03 }));
}

test "HTTP/3 measurement report is not a speed claim" {
    var dst: [512]u8 = undefined;
    const rows = [_]h3.H3Row{
        .{ .workload = "h3-plaintext-keepalive", .rps = 10, .p50_ms = 1.5, .p99_ms = 4.25 },
        .{ .workload = "h3-plaintext-multiplex", .rps = 20, .p50_ms = 2, .p99_ms = 8 },
    };
    const text = h3.formatH3Measurement(&dst, "test-cpu", "zig build rank -- --protocol h3", &rows);
    try std.testing.expect(std.mem.find(u8, text, "h3-plaintext-keepalive") != null);
    try std.testing.expect(std.mem.find(u8, text, "h3-plaintext-multiplex") != null);
    try std.testing.expect(std.mem.find(u8, text, "rps:") != null);
    try std.testing.expect(std.mem.find(u8, text, "p50_ms:") != null);
    try std.testing.expect(std.mem.find(u8, text, "p99_ms:") != null);
    try std.testing.expect(std.mem.find(u8, text, "machine:") != null);
    try std.testing.expect(std.mem.find(u8, text, "test-cpu") != null);
    try std.testing.expect(std.mem.find(u8, text, "zig build rank -- --protocol h3") != null);
    try std.testing.expect(std.mem.find(u8, text, "fastest") == null);
    try std.testing.expect(std.mem.find(u8, text, "lead") == null);
}

fn h2RstOn(written: []const u8, id: u31) ?u32 {
    var i: usize = 0;
    while (h2.nextFrame(written, &i)) |fr| {
        if (fr.kind == .rst_stream and fr.stream_id == id and fr.payload.len == 4) {
            return std.mem.readInt(u32, fr.payload[0..4], .big);
        }
    }
    return null;
}

fn h2CountFrames(written: []const u8, kind: transport.FrameType, id: ?u31) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (h2.nextFrame(written, &i)) |fr| {
        if (fr.kind == kind and (id == null or fr.stream_id == id)) n += 1;
    }
    return n;
}

fn h2Preface(buf: []u8) usize {
    @memcpy(buf[0..h2.preface.len], h2.preface);
    var pos: usize = h2.preface.len;
    h2.appendFrame(buf, &pos, .settings, 0, 0, &.{});
    return pos;
}

fn h2CloseHandler(_: *const conn.Request, resp: *conn.Response) void {
    resp.body = "bye";
    resp.close = true;
}

fn h2TooMany(_: *const conn.Request, resp: *conn.Response) void {
    var i: usize = 0;
    while (i < 33) : (i += 1) resp.setHeader("x", "y") catch {};
}

fn h2TrailerWatch(req: *const conn.Request, resp: *conn.Response) void {
    resp.body = if (req.header("x-trailer") != null) "saw-trailer" else req.body;
}

fn h2ExpectWatch(req: *const conn.Request, resp: *conn.Response) void {
    resp.body = if (req.header("expect") != null) "saw-expect" else "no-expect";
}

test "HTTP/2 framing contract: errors, headers, flow control, and responses" {
    var out: [8192]u8 = undefined;
    var req: [1024]u8 = undefined;
    var block: [256]u8 = undefined;

    var pos = h2Preface(&req);
    var ack_payload = [_]u8{0} ** 6;
    h2.appendFrame(&req, &pos, .settings, 0x1, 0, &ack_payload);
    const ack = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.frame_size), ack.goaway_code.?);

    pos = h2Preface(&req);
    h2.appendFrame(&req, &pos, .ping, 0, 0, "abc");
    const ping = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.frame_size), ping.goaway_code.?);

    pos = h2Preface(&req);
    h2.appendFrame(&req, &pos, .window_update, 0, 0, &.{ 0, 0 });
    const win_len = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.frame_size), win_len.goaway_code.?);

    pos = h2Preface(&req);
    h2.appendFrame(&req, &pos, .data, 0x8, 0, &.{ 5, 0, 0 });
    const padded = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.protocol), padded.goaway_code.?);
    try std.testing.expectEqual(@as(usize, 0), padded.handler_calls);

    pos = h2Preface(&req);
    const pri = [_]u8{ 0, 0, 0, 0, 0 };
    h2.appendFrame(&req, &pos, .priority, 0, 1, &pri);
    const bn = h2.encodeRequest(&block, "GET", "/plaintext", "a", &.{});
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 1, block[0..bn]);
    h2.appendFrame(&req, &pos, @enumFromInt(0x20), 0, 0, "Z");
    const ignored = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(usize, 1), ignored.handler_calls);
    try std.testing.expect(ignored.keep_open);

    pos = h2Preface(&req);
    h2.appendFrame(&req, &pos, .headers, 0, 1, block[0..bn]);
    h2.appendFrame(&req, &pos, .ping, 0, 0, "01234567");
    const cont = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.protocol), cont.goaway_code.?);
    try std.testing.expectEqual(@as(usize, 0), cont.handler_calls);

    pos = h2Preface(&req);
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 3, block[0..bn]);
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 1, block[0..bn]);
    const decreasing = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.protocol), decreasing.goaway_code.?);

    var bad_idx = [_]u8{0x80};
    pos = h2Preface(&req);
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 1, &bad_idx);
    const compressed = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.compression), compressed.goaway_code.?);
    try std.testing.expectEqual(@as(usize, 0), compressed.handler_calls);
    const other = try h2Serve(req[0..h2Get(&req, "GET", "/plaintext", "a", &.{}, 1, true)], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(usize, 1), other.handler_calls);

    var bare: [32]u8 = undefined;
    var bn2: usize = 0;
    bn2 += hpack.writeIndexed(bare[bn2..], 2);
    bn2 += hpack.writeIndexed(bare[bn2..], 6);
    pos = h2Preface(&req);
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 1, bare[0..bn2]);
    const no_path = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(usize, 0), no_path.handler_calls);
    try std.testing.expectEqual(@as(u32, 0x1), h2RstOn(no_path.written, 1).?);
    try std.testing.expect(no_path.keep_open);

    bn2 = 0;
    bn2 += hpack.writeIndexed(bare[bn2..], 2);
    bn2 += hpack.writeLiteral(bare[bn2..], 6, "", "https");
    bn2 += hpack.writeLiteral(bare[bn2..], 4, "", "/plaintext");
    pos = h2Preface(&req);
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 1, bare[0..bn2]);
    const https = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(u32, 0x1), h2RstOn(https.written, 1).?);

    var proto_block: [64]u8 = undefined;
    var pn: usize = 0;
    pn += hpack.writeIndexed(proto_block[pn..], 2);
    pn += hpack.writeIndexed(proto_block[pn..], 6);
    pn += hpack.writeLiteral(proto_block[pn..], 4, "", "/plaintext");
    pn += hpack.writeLiteral(proto_block[pn..], null, ":protocol", "websocket");
    pos = h2Preface(&req);
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 1, proto_block[0..pn]);
    const with_proto = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(u32, 0x1), h2RstOn(with_proto.written, 1).?);

    pn = 0;
    pn += hpack.writeIndexed(proto_block[pn..], 2);
    pn += hpack.writeIndexed(proto_block[pn..], 6);
    pn += hpack.writeLiteral(proto_block[pn..], 4, "", "/plaintext");
    pn += hpack.writeLiteral(proto_block[pn..], null, "Host", "a");
    pos = h2Preface(&req);
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 1, proto_block[0..pn]);
    const upper = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(u32, 0x1), h2RstOn(upper.written, 1).?);

    const conn_hdr = h2Get(&req, "GET", "/plaintext", "a", hpackLiteral("connection", "close"), 1, true);
    const hop = try h2Serve(req[0..conn_hdr], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(usize, 0), hop.handler_calls);
    try std.testing.expectEqual(@as(u32, 0x1), h2RstOn(hop.written, 1).?);

    const te_ok_n = h2Get(&req, "GET", "/plaintext", "a", hpackLiteral("te", "trailers"), 1, true);
    const te_ok = try h2Serve(req[0..te_ok_n], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(usize, 1), te_ok.handler_calls);

    const te_bad_n = h2Get(&req, "GET", "/plaintext", "a", hpackLiteral("te", "gzip"), 1, true);
    const te_bad = try h2Serve(req[0..te_bad_n], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(u32, 0x1), h2RstOn(te_bad.written, 1).?);

    try h2HeaderLimit(&out, 8153, true);
    try h2HeaderLimit(&out, 8154, false);

    pos = h2Preface(&req);
    var zero = [_]u8{ 0, 0, 0, 0 };
    const open_n = h2.encodeRequest(&block, "GET", "/one", "a", &.{});
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 1, block[0..open_n]);
    h2.appendFrame(&req, &pos, .window_update, 0, 1, &zero);
    const two_n = h2.encodeRequest(&block, "GET", "/two", "a", &.{});
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 3, block[0..two_n]);
    const zero_stream = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expect(zero_stream.keep_open);
    try std.testing.expectEqual(@as(u32, 0x1), h2RstOn(zero_stream.written, 1).?);
    try std.testing.expect(std.mem.find(u8, zero_stream.written, "/two") != null);
    try std.testing.expectEqual(@as(usize, 1), zero_stream.handler_calls);

    pos = h2Preface(&req);
    h2.appendFrame(&req, &pos, .window_update, 0, 0, &zero);
    const zero_conn = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.protocol), zero_conn.goaway_code.?);

    var overflow_inc = [_]u8{ 0x7f, 0xff, 0xff, 0xff };
    pos = h2Preface(&req);
    h2.appendFrame(&req, &pos, .window_update, 0, 0, &overflow_inc);
    const overflow = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.flow_control), overflow.goaway_code.?);

    try h2FlowPastWindow(&out);

    var go = [_]u8{ 0, 0, 0, 1, 0, 0, 0, 0 };
    var one_block: [64]u8 = undefined;
    var two_block: [64]u8 = undefined;
    const one_bn = h2.encodeRequest(&one_block, "GET", "/one", "a", &.{});
    const two_bn = h2.encodeRequest(&two_block, "GET", "/two", "a", &.{});
    pos = h2Preface(&req);
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 1, one_block[0..one_bn]);
    h2.appendFrame(&req, &pos, .goaway, 0, 0, &go);
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 3, two_block[0..two_bn]);
    const gone = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(usize, 1), gone.handler_calls);
    try std.testing.expect(std.mem.find(u8, gone.written, "/one") != null);
    try std.testing.expect(std.mem.find(u8, gone.written, "/two") == null);
    try std.testing.expectEqual(@as(u32, 0x7), h2RstOn(gone.written, 3).?);

    pos = 0;
    @memcpy(req[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 1, block[0..open_n]);
    const not_settings = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.protocol), not_settings.goaway_code.?);

    var small_frame = [_]u8{ 0, 0x5, 0, 0, 0x3f, 0xff };
    pos = 0;
    @memcpy(req[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(&req, &pos, .settings, 0, 0, &small_frame);
    const small = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.protocol), small.goaway_code.?);

    const nope = h2Get(&req, "NOPE", "/plaintext", "a", &.{}, 1, true);
    var both: [512]u8 = undefined;
    @memcpy(both[0..nope], req[0..nope]);
    var extra: usize = nope;
    const again = h2.encodeRequest(&block, "GET", "/two", "a", &.{});
    h2.appendFrame(&both, &extra, .headers, h2_end_headers | h2_end_stream, 3, block[0..again]);
    const method = try h2Serve(both[0..extra], .{}, h2Observe, &out);
    try std.testing.expect(method.keep_open);
    try std.testing.expectEqual(@as(usize, 1), method.handler_calls);
    try std.testing.expect(std.mem.find(u8, method.written, "405") != null);
    try std.testing.expect(std.mem.find(u8, method.written, "/two") != null);

    const put_n = h2Get(&req, "PUT", "/rest-item", "a", &.{}, 1, true);
    const put_off = try h2Serve(req[0..put_n], .{}, testHandler, &out);
    try std.testing.expectEqual(@as(usize, 0), put_off.handler_calls);
    const put_on = try h2Serve(req[0..put_n], .{ .allow_extended_methods = true }, testHandler, &out);
    try std.testing.expectEqual(@as(usize, 1), put_on.handler_calls);
    try std.testing.expect(std.mem.find(u8, put_on.written, "method=PUT") != null);

    const close_n = h2Get(&req, "GET", "/close", "a", &.{}, 1, true);
    const closed = try h2Serve(req[0..close_n], .{}, h2CloseHandler, &out);
    try std.testing.expect(!closed.keep_open);
    try std.testing.expectEqual(@as(u32, 0), closed.goaway_code.?);
    try std.testing.expect(std.mem.find(u8, closed.written, "bye") != null);

    const chunk_n = h2Get(&req, "GET", "/chunked-out", "a", &.{}, 1, true);
    const chunked = try h2Serve(req[0..chunk_n], .{}, testHandler, &out);
    try std.testing.expect(std.mem.find(u8, chunked.written, "Hello, Chunked!") != null);
    try std.testing.expect(std.mem.find(u8, chunked.written, "transfer-encoding") == null);

    const many_n = h2Get(&req, "GET", "/plaintext", "a", &.{}, 1, true);
    const many = try h2Serve(req[0..many_n], .{}, h2TooMany, &out);
    try std.testing.expect(!many.keep_open);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.internal), many.goaway_code.?);

    var expect_bytes: [32]u8 = undefined;
    const en = hpack.writeLiteral(&expect_bytes, null, "expect", "100-continue");
    const exp_n = h2Get(&req, "GET", "/plaintext", "a", expect_bytes[0..en], 1, true);
    const expected = try h2Serve(req[0..exp_n], .{}, h2ExpectWatch, &out);
    try std.testing.expectEqual(@as(usize, 1), expected.handler_calls);
    try std.testing.expect(std.mem.find(u8, expected.written, "saw-expect") != null);
    try std.testing.expectEqual(@as(usize, 1), h2CountFrames(expected.written, .headers, 1));

    var post: [512]u8 = undefined;
    var pp: usize = 0;
    @memcpy(post[0..h2.preface.len], h2.preface);
    pp = h2.preface.len;
    h2.appendFrame(&post, &pp, .settings, 0, 0, &.{});
    const cl = [_]u8{ 0x0f, 0x0d, 0x01, '4' };
    const post_n = h2.encodeRequest(&block, "POST", "/echo", "a", &cl);
    h2.appendFrame(&post, &pp, .headers, h2_end_headers, 1, block[0..post_n]);
    h2.appendFrame(&post, &pp, .data, 0, 1, "ping");
    var trailer: [32]u8 = undefined;
    const tn = hpack.writeLiteral(&trailer, null, "x-trailer", "z");
    h2.appendFrame(&post, &pp, .headers, h2_end_headers | h2_end_stream, 1, trailer[0..tn]);
    const trailed = try h2Serve(post[0..pp], .{}, h2TrailerWatch, &out);
    try std.testing.expectEqual(@as(usize, 1), trailed.handler_calls);
    try std.testing.expect(std.mem.find(u8, trailed.written, "ping") != null);
    try std.testing.expect(std.mem.find(u8, trailed.written, "saw-trailer") == null);

    pos = h2Preface(&req);
    h2.appendFrame(&req, &pos, .headers, h2_end_headers, 1, one_block[0..one_bn]);
    h2.appendFrame(&req, &pos, .headers, h2_end_headers, 3, two_block[0..two_bn]);
    const windows = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(usize, 1), h2CountFrames(windows.written, .window_update, 1));
    try std.testing.expectEqual(@as(usize, 0), h2CountFrames(windows.written, .window_update, 3));
}

fn hpackLiteral(name: []const u8, value: []const u8) []const u8 {
    // The callers pass this straight into encodeRequest, which copies it.
    // A function-local buffer would dangle, so the few hop-by-hop cases below
    // are built at the call through a global slot written immediately before use.
    hpack_slot_len = hpack.writeLiteral(&hpack_slot, null, name, value);
    return hpack_slot[0..hpack_slot_len];
}

var hpack_slot: [64]u8 = undefined;
var hpack_slot_len: usize = 0;

fn h2HeaderLimit(out: []u8, value_len: usize, accept: bool) !void {
    const gpa = std.testing.allocator;
    const value = try gpa.alloc(u8, value_len);
    defer gpa.free(value);
    @memset(value, 'v');
    const block = try gpa.alloc(u8, value_len + 64);
    defer gpa.free(block);
    var bn: usize = 0;
    bn += hpack.writeIndexed(block[bn..], 2);
    bn += hpack.writeIndexed(block[bn..], 6);
    bn += hpack.writeLiteral(block[bn..], 4, "", "/");
    bn += hpack.writeLiteral(block[bn..], 1, "", "a");
    bn += hpack.writeLiteral(block[bn..], null, "n", value);
    const req = try gpa.alloc(u8, h2.preface.len + 32 + bn);
    defer gpa.free(req);
    var pos: usize = 0;
    @memcpy(req[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(req, &pos, .settings, 0, 0, &.{});
    h2.appendFrame(req, &pos, .headers, h2_end_headers | h2_end_stream, 1, block[0..bn]);
    const got = try h2Serve(req[0..pos], .{}, testHandler, out);
    if (accept) {
        try std.testing.expectEqual(@as(usize, 1), got.handler_calls);
        try std.testing.expect(got.keep_open);
    } else {
        try std.testing.expectEqual(@as(usize, 0), got.handler_calls);
        try std.testing.expectEqual(@as(u32, 0x1), h2RstOn(got.written, 1).?);
    }
}

fn h2FlowPastWindow(out: []u8) !void {
    const gpa = std.testing.allocator;
    const payload = try gpa.alloc(u8, 16384);
    defer gpa.free(payload);
    @memset(payload, 'B');
    const req = try gpa.alloc(u8, 128 + 4 * (9 + payload.len));
    defer gpa.free(req);
    var pos: usize = 0;
    @memcpy(req[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(req, &pos, .settings, 0, 0, &.{});
    var block: [64]u8 = undefined;
    const bn = h2.encodeRequest(&block, "POST", "/echo", "a", &.{});
    h2.appendFrame(req, &pos, .headers, h2_end_headers, 1, block[0..bn]);
    var frame_i: usize = 0;
    while (frame_i < 4) : (frame_i += 1) {
        h2.appendFrame(req, &pos, .data, if (frame_i == 3) h2_end_stream else 0, 1, payload);
    }
    const got = try h2Serve(req[0..pos], .{ .max_body_len = 65535 }, testHandler, out);
    try std.testing.expectEqual(@as(usize, 0), got.handler_calls);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.flow_control), got.goaway_code.?);
}

fn tcpConnect(port: u16) !posix.fd_t {
    const ip4 = try std.Io.net.Ip4Address.parse("127.0.0.1", port);
    const addr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = @bitCast(ip4.bytes),
    };
    const rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    if (posix.errno(rc) != .SUCCESS) return error.Socket;
    const fd: posix.fd_t = @intCast(rc);
    errdefer _ = posix.system.close(fd);
    if (posix.errno(posix.system.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in))) != .SUCCESS) return error.Connect;
    return fd;
}

fn writeAllFd(fd: posix.fd_t, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const wrc = posix.system.write(fd, bytes[off..].ptr, bytes.len - off);
        switch (posix.errno(wrc)) {
            .SUCCESS => off += @intCast(wrc),
            .INTR => continue,
            else => return error.Write,
        }
    }
}

fn readFor(fd: posix.fd_t, buf: []u8, needle: []const u8) !usize {
    var got: usize = 0;
    while (got < buf.len) {
        var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        const ready = posix.poll(&pfd, 1000) catch return error.Poll;
        if (ready == 0) return error.Timeout;
        const rrc = posix.system.read(fd, buf[got..].ptr, buf.len - got);
        switch (posix.errno(rrc)) {
            .SUCCESS => {
                const n: usize = @intCast(rrc);
                if (n == 0) return got;
                got += n;
                if (needle.len > 0 and std.mem.find(u8, buf[0..got], needle) != null) return got;
            },
            .INTR => continue,
            else => return error.Read,
        }
    }
    return got;
}

test "HTTP/2 listener: prior knowledge, split preface, HTTP/1.1, TLS, and idle" {
    const port: u16 = 19194;
    var srv = server.Server.init("127.0.0.1", port, testHandler, .{
        .idle_timeout_ms = 200,
        .workers = 1,
    });
    try srv.listen();
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }

    {
        const fd = try tcpConnect(port);
        defer _ = posix.system.close(fd);
        const req = "GET /plaintext HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
        try writeAllFd(fd, req);
        var buf: [1024]u8 = undefined;
        const n = try readFor(fd, &buf, "Hello, World!");
        try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.1 200"));
        try std.testing.expect(std.mem.find(u8, buf[0..n], "Hello, World!") != null);
    }

    var h2req: [256]u8 = undefined;
    const h2n = h2Get(&h2req, "GET", "/plaintext", "localhost", &.{}, 1, true);
    {
        const fd = try tcpConnect(port);
        defer _ = posix.system.close(fd);
        try writeAllFd(fd, h2req[0..h2n]);
        var buf: [2048]u8 = undefined;
        const n = try readFor(fd, &buf, "Hello, World!");
        try std.testing.expect(std.mem.find(u8, buf[0..n], "Hello, World!") != null);
        try std.testing.expect(std.mem.find(u8, buf[0..n], "HTTP/1.1") == null);
    }

    {
        const fd = try tcpConnect(port);
        defer _ = posix.system.close(fd);
        try writeAllFd(fd, h2req[0..10]);
        var pause: posix.timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
        _ = posix.system.nanosleep(&pause, null);
        try writeAllFd(fd, h2req[10..h2n]);
        var buf: [2048]u8 = undefined;
        const n = try readFor(fd, &buf, "Hello, World!");
        try std.testing.expect(std.mem.find(u8, buf[0..n], "Hello, World!") != null);
    }

    {
        const fd = try tcpConnect(port);
        defer _ = posix.system.close(fd);
        const hello = [_]u8{ 0x16, 0x03, 0x01, 0x00, 0x05, 0x01, 0x00, 0x00, 0x01, 0x00 };
        try writeAllFd(fd, &hello);
        var buf: [64]u8 = undefined;
        const n = try readFor(fd, &buf, "");
        try std.testing.expectEqual(@as(usize, 0), n);
    }

    {
        const fd = try tcpConnect(port);
        defer _ = posix.system.close(fd);
        try writeAllFd(fd, "PRI * X");
        var buf: [64]u8 = undefined;
        const n = try readFor(fd, &buf, "");
        try std.testing.expectEqual(@as(usize, 0), n);
    }

    {
        const fd = try tcpConnect(port);
        defer _ = posix.system.close(fd);
        try writeAllFd(fd, "PRI * ");
        var buf: [64]u8 = undefined;
        const n = try readFor(fd, &buf, "");
        try std.testing.expectEqual(@as(usize, 0), n);
    }
}

test "HTTP/2 listener: several workers and a second stream on the same connection" {
    const port: u16 = 19195;
    const cores = std.Thread.getCpuCount() catch 2;
    var srv = server.Server.init("127.0.0.1", port, testHandler, .{
        .workers = cores,
        .idle_timeout_ms = 2000,
    });
    try srv.listen();
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }

    const fd = try tcpConnect(port);
    defer _ = posix.system.close(fd);
    var open_buf: [80]u8 = undefined;
    var op: usize = 0;
    @memcpy(open_buf[0..h2.preface.len], h2.preface);
    op = h2.preface.len;
    h2.appendFrame(&open_buf, &op, .settings, 0, 0, &.{});
    var grant = [_]u8{ 0x00, 0x10, 0x00, 0x00 };
    h2.appendFrame(&open_buf, &op, .window_update, 0, 0, &grant);
    try writeAllFd(fd, open_buf[0..op]);

    var block: [64]u8 = undefined;
    const bn = h2.encodeRequest(&block, "GET", "/plaintext", "127.0.0.1", &.{});
    var batch: [128]u8 = undefined;
    var pos: usize = 0;
    h2.appendFrame(&batch, &pos, .headers, h2_end_headers | h2_end_stream, 1, block[0..bn]);
    try writeAllFd(fd, batch[0..pos]);
    var buf: [2048]u8 = undefined;
    const n = try readFor(fd, &buf, "Hello, World!");
    try std.testing.expect(std.mem.find(u8, buf[0..n], "Hello, World!") != null);

    pos = 0;
    h2.appendFrame(&batch, &pos, .headers, h2_end_headers | h2_end_stream, 3, block[0..bn]);
    try writeAllFd(fd, batch[0..pos]);
    var buf2: [2048]u8 = undefined;
    const n2 = try readFor(fd, &buf2, "Hello, World!");
    try std.testing.expect(std.mem.find(u8, buf2[0..n2], "Hello, World!") != null);
}

test "HTTP/2 listener sends a response body larger than the 8 KiB write buffer" {
    var srv = server.Server.init("127.0.0.1", 0, testHandler, .{
        .workers = 1,
    });
    try srv.listen();
    const port = std.mem.bigToNative(u16, srv.bound_addr.port);
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }

    const fd = try tcpConnect(port);
    defer _ = posix.system.close(fd);
    const timeout = posix.timeval{ .sec = 2, .usec = 0 };
    try std.testing.expectEqual(
        posix.E.SUCCESS,
        posix.errno(posix.system.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&timeout), @sizeOf(posix.timeval))),
    );

    var first: [256]u8 = undefined;
    const nfirst = h2Get(&first, "GET", "/plaintext", "127.0.0.1", &.{}, 1, true);
    try writeAllFd(fd, first[0..nfirst]);
    var hello: [2048]u8 = undefined;
    _ = try readFor(fd, &hello, "Hello, World!");

    var req: [128]u8 = undefined;
    var pos: usize = 0;
    var block: [64]u8 = undefined;
    const bn = h2.encodeRequest(&block, "GET", "/mid-asset", "127.0.0.1", &.{});
    h2.appendFrame(&req, &pos, .headers, h2_end_headers | h2_end_stream, 3, block[0..bn]);
    try writeAllFd(fd, req[0..pos]);

    var buf: [24000]u8 = undefined;
    var total: usize = 0;
    var seen: usize = 0;
    while (total < buf.len) {
        const rrc = posix.system.read(fd, buf[total..].ptr, buf.len - total);
        const err = posix.errno(rrc);
        if (err == .AGAIN or err == .TIMEDOUT) break;
        try std.testing.expectEqual(posix.E.SUCCESS, err);
        const n: usize = @intCast(rrc);
        if (n == 0) break;
        total += n;
        seen = 0;
        for (buf[0..total]) |b| {
            if (b == 'C') seen += 1;
        }
        if (seen >= mid_static_asset.len) break;
    }
    try std.testing.expectEqual(mid_static_asset.len, seen);
}

threadlocal var h3_seen: [96]u8 = undefined;
threadlocal var h3_seen_len: usize = 0;

fn h3Capture(req: *const conn.Request, resp: *conn.Response) void {
    const host = req.header("host") orelse "";
    if (req.header(":method") != null or req.header(":path") != null or req.header(":scheme") != null or req.header(":authority") != null) {
        h3_seen_len = 0;
        resp.body = "";
        return;
    }
    const line = std.fmt.bufPrint(&h3_seen, "{s} {s} {s} {s}", .{
        @tagName(req.method),
        req.target,
        host,
        @tagName(req.version),
    }) catch unreachable;
    h3_seen_len = line.len;
    resp.body = conn.plaintext_body;
}

test "HTTP/3 one retrieval and HTTP/1.1 still answers while UDP stays unbound" {
    var body: [64]u8 = undefined;
    const got = try h3_test_client.get(h3Capture, "/plaintext", "localhost", &body);
    try std.testing.expectEqual(@as(u16, 200), got.status);
    try std.testing.expectEqualStrings(conn.plaintext_body, got.body);
    try std.testing.expectEqualStrings("GET /plaintext localhost http_3", h3_seen[0..h3_seen_len]);

    var out: [512]u8 = undefined;
    const buffered = drive("GET /plaintext HTTP/1.1\r\nHost: a\r\n\r\n", .{ .http3 = false }, &out);
    try std.testing.expect(std.mem.startsWith(u8, buffered.written, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, buffered.written, conn.plaintext_body));

    const port: u16 = 19196;
    var srv = server.Server.init("127.0.0.1", port, testHandler, .{ .workers = 1, .http3 = false });
    try srv.listen();
    try std.testing.expect(srv.udp_fd < 0);
    try std.testing.expect(srv.bound_lfd >= 0);
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }
    const fd = try tcpConnect(port);
    defer _ = posix.system.close(fd);
    try writeAllFd(fd, "GET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n");
    var buf: [512]u8 = undefined;
    const n = try readFor(fd, &buf, conn.plaintext_body);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, buf[0..n], conn.plaintext_body));
}

const mismatch_p256_key =
    \\-----BEGIN PRIVATE KEY-----
    \\MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgZ7OLWCPQHmj/5PrC
    \\/X+JpCBnXwKMPh2B6A+BpzpdHDGhRANCAARVo4EpE7FcZR1WZ5Pd8i+95HubAZI8
    \\bGSysWQOHtw3qdR0IlPBjfDuUYzhAHqrYzXd1v+/zSeKa8xsePOVl613
    \\-----END PRIVATE KEY-----
;
const p384_key =
    \\-----BEGIN PRIVATE KEY-----
    \\MIG2AgEAMBAGByqGSM49AgEGBSuBBAAiBIGeMIGbAgEBBDBgKi0uQc/6FodOHu6G
    \\xcPOmh8duu5f5mEtx78AGPhZfKPRXD17Zq75Cx5LOLUpMz+hZANiAAR0FMnmrBRu
    \\1kTV/MOn4jufM7j7SN3GiRMfPdJFQs6Wa4JO6LxiqiNTWiD1Pop58rynHaEBYbkz
    \\I4mJ2g+8k8Uasu6SMcQG8Uib3aLlmSd/cg6vRrGuvlRbEOkccPp9z0Y=
    \\-----END PRIVATE KEY-----
;

test "HTTP/3 listen rejects a bad certificate before bind" {
    const fixture = @import("h3_fixture.zig");
    const cases = [_]conn.Limits{
        .{ .http3 = true },
        .{ .http3 = true, .http3_cert_pem = fixture.cert_pem, .http3_key_pem = "not-a-key" },
        .{ .http3 = true, .http3_cert_pem = "not-a-cert", .http3_key_pem = fixture.key_pem },
        .{ .http3 = true, .http3_cert_pem = fixture.cert_pem, .http3_key_pem = mismatch_p256_key },
        .{ .http3 = true, .http3_cert_pem = fixture.cert_pem, .http3_key_pem = p384_key },
    };
    for (cases) |limits| {
        var srv = server.Server.init("127.0.0.1", 0, testHandler, limits);
        try std.testing.expectError(error.Crypto, srv.listen());
        try std.testing.expect(srv.bound_lfd < 0);
        try std.testing.expect(srv.udp_fd < 0);
        try std.testing.expectEqual(@as(u16, 0), srv.http3_identity.cert_len);
    }

    var off = server.Server.init("127.0.0.1", 0, testHandler, .{ .http3 = false, .http3_cert_pem = "not-a-key" });
    try off.listen();
    defer if (off.bound_lfd >= 0) {
        _ = posix.system.close(off.bound_lfd);
    };
    try std.testing.expect(off.bound_lfd >= 0);
    try std.testing.expectEqual(@as(u16, 0), off.http3_identity.cert_len);

    var on = server.Server.init("127.0.0.1", 0, testHandler, .{
        .http3 = true,
        .http3_cert_pem = fixture.cert_pem,
        .http3_key_pem = fixture.key_pem,
    });
    try on.listen();
    defer {
        if (on.bound_lfd >= 0) _ = posix.system.close(on.bound_lfd);
        if (on.udp_fd >= 0) _ = posix.system.close(on.udp_fd);
    }
    try std.testing.expect(on.bound_lfd >= 0);
    try std.testing.expect(on.udp_fd >= 0);
    try std.testing.expect(on.http3_identity.cert_len > 64);
    try std.testing.expectEqual(@as(u8, 0x04), on.http3_identity.public_sec1[0]);
    try std.testing.expect(std.mem.bigToNative(u16, on.bound_addr.port) != 0);
    var udp_addr: posix.sockaddr.in = undefined;
    var udp_len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
    try std.testing.expect(posix.errno(posix.system.getsockname(on.udp_fd, @ptrCast(&udp_addr), &udp_len)) == .SUCCESS);
    try std.testing.expectEqual(on.bound_addr.port, udp_addr.port);
}

test "HTTP/3 UDP retrieval and TCP on the same port stays HTTP/1.1" {
    const fixture = @import("h3_fixture.zig");
    var srv = server.Server.init("127.0.0.1", 0, h3Capture, .{
        .workers = 1,
        .http3 = true,
        .http3_cert_pem = fixture.cert_pem,
        .http3_key_pem = fixture.key_pem,
    });
    try srv.listen();
    try std.testing.expect(srv.udp_fd >= 0);
    const port = std.mem.bigToNative(u16, srv.bound_addr.port);
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }

    var body: [64]u8 = undefined;
    const got = try h3_test_client.fetch(port, "/plaintext", "localhost", &body);
    try std.testing.expectEqual(@as(u16, 200), got.status);
    try std.testing.expectEqualStrings(conn.plaintext_body, got.body);

    const fd = try tcpConnect(port);
    defer _ = posix.system.close(fd);
    try writeAllFd(fd, "GET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n");
    var buf: [512]u8 = undefined;
    const n = try readFor(fd, &buf, conn.plaintext_body);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, buf[0..n], conn.plaintext_body));
}

/// 5 MiB with no short period, so a chunk at the wrong offset shows.
var h3_large: [5 * 1024 * 1024]u8 = undefined;

fn h3Large(req: *const conn.Request, resp: *conn.Response) void {
    resp.body = if (std.mem.eql(u8, req.target, "/large")) &h3_large else conn.plaintext_body;
}

test "HTTP/3 body larger than the peer's credit arrives whole with 1% loss" {
    for (&h3_large, 0..) |*b, i| b.* = @truncate((i *% 2654435761) >> 11);
    var srv = server.Server.init("127.0.0.1", 0, h3Large, .{
        .workers = 1,
        .http3 = true,
        .http3_cert_pem = h3_fixture.cert_pem,
        .http3_key_pem = h3_fixture.key_pem,
    });
    try srv.listen();
    const port = std.mem.bigToNative(u16, srv.bound_addr.port);
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }
    const body = try std.testing.allocator.alloc(u8, h3_large.len);
    defer std.testing.allocator.free(body);

    // The client refuses a byte past either limit, so each case shows that limit held.
    const small = 16 * 1024;
    const wide = 8 * 1024 * 1024;
    const cases = [_]h3_test_client.Net{
        .{ .max_data = wide, .max_stream = small },
        .{ .max_data = small, .max_stream = wide },
        .{ .max_data = small, .max_stream = small, .lose_one_in = 100 },
        .{ .max_data = wide, .max_stream = wide, .lose_one_in = 100 },
    };
    for (cases) |case| {
        var net = case;
        @memset(body, 0);
        const got = try h3_test_client.fetchOver(port, "/large", body, &net);
        try std.testing.expectEqual(@as(u16, 200), got.status);
        try std.testing.expect(std.mem.eql(u8, &h3_large, got.body));
        if (case.lose_one_in != 0) try std.testing.expect(net.lost >= 40);
    }

    // Nothing follows the lost packet, so only the server's timer can bring it back.
    var net: h3_test_client.Net = .{ .lose_fin = true };
    const got = try h3_test_client.fetchOver(port, "/small", body, &net);
    try std.testing.expectEqualStrings(conn.plaintext_body, got.body);
    try std.testing.expectEqual(@as(usize, 1), net.lost);
}

fn moqEcho(_: *quic.QuicConn, payload: []const u8, out: []u8) usize {
    const Box = struct {
        var bytes: [32]u8 = undefined;
        var len: usize = 0;
        fn see(_: *anyopaque, slice: quic.StreamSlice) void {
            const n = @min(slice.data.len, bytes.len);
            @memcpy(bytes[0..n], slice.data);
            len = n;
        }
    };
    Box.len = 0;
    quic.readStreams(payload, undefined, Box.see);
    if (Box.len == 0) return 0;
    return quic.writeStream(out, 3, 0, Box.bytes[0..Box.len], false) catch 0;
}

test "moqt-23 reaches quic_app and h3 on the same socket still answers HTTP/3" {
    var srv = server.Server.init("127.0.0.1", 0, h3Capture, .{
        .workers = 1,
        .http3 = true,
        .http3_cert_pem = h3_fixture.cert_pem,
        .http3_key_pem = h3_fixture.key_pem,
    });
    srv.quic_alpn = &.{"moqt-23"};
    srv.quic_app = moqEcho;
    try srv.listen();
    const port = std.mem.bigToNative(u16, srv.bound_addr.port);
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }

    var req: [32]u8 = undefined;
    const req_n = try quic.writeStream(&req, 2, 0, "ping", false);
    var reply: [128]u8 = undefined;
    const payload = try h3_test_client.fetchFrames(port, "moqt-23", req[0..req_n], &reply);
    const Box = struct {
        var text: []const u8 = "";
        fn see(_: *anyopaque, slice: quic.StreamSlice) void {
            text = slice.data;
        }
    };
    quic.readStreams(payload, undefined, Box.see);
    try std.testing.expectEqualStrings("ping", Box.text);

    var body: [64]u8 = undefined;
    const http = try h3_test_client.fetch(port, "/plaintext", "localhost", &body);
    try std.testing.expectEqual(@as(u16, 200), http.status);
    try std.testing.expectEqualStrings(conn.plaintext_body, http.body);
}

test "HTTP/3 enabled leaves cleartext HTTP/2 and HTTP/1.1 on TCP" {
    var srv = server.Server.init("127.0.0.1", 0, testHandler, .{
        .workers = 1,
        .http3 = true,
        .http3_cert_pem = h3_fixture.cert_pem,
        .http3_key_pem = h3_fixture.key_pem,
    });
    try srv.listen();
    const port = std.mem.bigToNative(u16, srv.bound_addr.port);
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }

    const h2fd = try tcpConnect(port);
    defer _ = posix.system.close(h2fd);
    var open_buf: [80]u8 = undefined;
    var op: usize = 0;
    @memcpy(open_buf[0..h2.preface.len], h2.preface);
    op = h2.preface.len;
    h2.appendFrame(&open_buf, &op, .settings, 0, 0, &.{});
    var grant = [_]u8{ 0x00, 0x10, 0x00, 0x00 };
    h2.appendFrame(&open_buf, &op, .window_update, 0, 0, &grant);
    try writeAllFd(h2fd, open_buf[0..op]);
    var block: [64]u8 = undefined;
    const bn = h2.encodeRequest(&block, "GET", "/plaintext", "127.0.0.1", &.{});
    var batch: [128]u8 = undefined;
    var pos: usize = 0;
    h2.appendFrame(&batch, &pos, .headers, h2_end_headers | h2_end_stream, 1, block[0..bn]);
    try writeAllFd(h2fd, batch[0..pos]);
    var h2buf: [2048]u8 = undefined;
    const hn = try readFor(h2fd, &h2buf, "Hello, World!");
    try std.testing.expect(std.mem.find(u8, h2buf[0..hn], "Hello, World!") != null);

    const fd = try tcpConnect(port);
    defer _ = posix.system.close(fd);
    try writeAllFd(fd, "GET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n");
    var buf: [512]u8 = undefined;
    const n = try readFor(fd, &buf, conn.plaintext_body);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, buf[0..n], conn.plaintext_body));
}

fn foreignLong(dst: []u8, version: u32, dcid: []const u8, scid: []const u8) usize {
    dst[0] = 0xc0;
    std.mem.writeInt(u32, dst[1..5], version, .big);
    dst[5] = @intCast(dcid.len);
    @memcpy(dst[6..][0..dcid.len], dcid);
    var p: usize = 6 + dcid.len;
    dst[p] = @intCast(scid.len);
    p += 1;
    @memcpy(dst[p..][0..scid.len], scid);
    p += scid.len;
    dst[p] = 0;
    p += 1;
    dst[p] = 0;
    p += 1;
    return p;
}

fn bootQuic(id: *const quic_tls.Identity, local: [8]u8) !*quic.QuicConn {
    const c = try quic.create(std.testing.allocator);
    errdefer quic.destroy(std.testing.allocator, c);
    try quic.startServer(c, id, local, [_]u8{0x22} ** 32, [_]u8{0x31} ** 32);
    return c;
}

fn sealClientInitial(client: *quic_tls.Handshake, original: *const [8]u8, client_cid: *const [8]u8, packet: []u8) !usize {
    var frame: [1400]u8 = undefined;
    const flen = try quic.writeCrypto(&frame, client.initial_send[0..client.initial_send_len]);
    const keys = quic_tls.initialLevel(original);
    return quic.writeLongPacket(packet, .initial, original, client_cid, frame[0..flen], keys.client, 0, 1200);
}

fn takeServerFlight(client: *quic_tls.Handshake, original: [8]u8, reply: []const u8) !void {
    var off: usize = 0;
    var plain: [2048]u8 = undefined;
    var crypto_buf: [2048]u8 = undefined;
    while (off < reply.len) {
        const hdr = try quic.peekLong(reply[off..]);
        const end = off + hdr.pn_offset + @as(usize, @intCast(hdr.length));
        var copy: [2048]u8 = undefined;
        const plen = end - off;
        @memcpy(copy[0..plen], reply[off..end]);
        if (hdr.scid.len == 8) client.peer_cid = hdr.scid[0..8].*;
        if (hdr.kind == .initial) {
            const keys = quic_tls.initialLevel(&original);
            const opened = try quic.openLongPayload(copy[0..plen], keys.server, &plain);
            const n = try quic.readCrypto(plain[0..opened.payload_len], &crypto_buf);
            try client.acceptInitial(crypto_buf[0..n]);
        } else if (hdr.kind == .handshake) {
            const keys = quic_tls.quicKeys(client.server_hs_secret, client.suite);
            const opened = try quic.openLongPayload(copy[0..plen], keys, &plain);
            const n = try quic.readCrypto(plain[0..opened.payload_len], &crypto_buf);
            try client.acceptHandshake(crypto_buf[0..n]);
        }
        off = end;
    }
}

fn expectQuicClose(packet: []const u8, original: [8]u8, client: *const quic_tls.Handshake) !void {
    var copy: [2048]u8 = undefined;
    try std.testing.expect(packet.len <= copy.len);
    @memcpy(copy[0..packet.len], packet);
    var plain: [256]u8 = undefined;
    const opened = if ((packet[0] & 0x80) == 0) blk: {
        const keys = quic_tls.quicKeys(client.server_app_secret, client.suite);
        break :blk try quic.openShortPayload(copy[0..packet.len], 8, keys, &plain);
    } else blk: {
        const hdr = try quic.peekLong(packet);
        const keys = if (hdr.kind == .handshake)
            quic_tls.quicKeys(client.server_hs_secret, client.suite)
        else
            quic_tls.initialLevel(&original).server;
        break :blk try quic.openLongPayload(copy[0..packet.len], keys, &plain);
    };
    try std.testing.expect(opened.payload_len > 0);
    try std.testing.expect(plain[0] == 0x1c or plain[0] == 0x1d);
}

fn qStream(dst: []u8, id: u64, data: []const u8, fin: bool) !usize {
    dst[0] = 0x0e | @as(u8, @intFromBool(fin));
    var n: usize = 1;
    n += try quic.writeVarint(dst[n..], id);
    n += try quic.writeVarint(dst[n..], 0);
    n += try quic.writeVarint(dst[n..], data.len);
    @memcpy(dst[n..][0..data.len], data);
    return n + data.len;
}

fn h3Frame(dst: []u8, ty: u64, data: []const u8) !usize {
    var n: usize = try quic.writeVarint(dst, ty);
    n += try quic.writeVarint(dst[n..], data.len);
    @memcpy(dst[n..][0..data.len], data);
    return n + data.len;
}

fn h3Request(dst: []u8, fields: []const qpack.Header, body: []const u8) !usize {
    var section: [1024]u8 = undefined;
    const slen = try qpack.encodeSection(fields, &section);
    var framed: [1200]u8 = undefined;
    var flen = try h3Frame(&framed, 0x01, section[0..slen]);
    if (body.len != 0) flen += try h3Frame(framed[flen..], 0x00, body);
    var n = try qStream(dst, 2, &[_]u8{ 0x00, 0x04, 0x00 }, false);
    n += try qStream(dst[n..], 6, &[_]u8{0x02}, false);
    n += try qStream(dst[n..], 10, &[_]u8{0x03}, false);
    n += try qStream(dst[n..], 0, framed[0..flen], true);
    return n;
}

fn h3RawHeaders(dst: []u8, block: []const u8) !usize {
    var framed: [64]u8 = undefined;
    const flen = try h3Frame(&framed, 0x01, block);
    var n = try qStream(dst, 2, &[_]u8{ 0x00, 0x04, 0x00 }, false);
    n += try qStream(dst[n..], 6, &[_]u8{0x02}, false);
    n += try qStream(dst[n..], 10, &[_]u8{0x03}, false);
    n += try qStream(dst[n..], 0, framed[0..flen], true);
    return n;
}

fn isStreamReset(payload: []const u8) bool {
    return payload.len > 0 and (payload[0] == 0x04 or payload[0] == 0x05);
}

fn isConnClose(payload: []const u8) bool {
    return payload.len > 0 and (payload[0] == 0x1c or payload[0] == 0x1d);
}

fn udpClient() !posix.fd_t {
    const rc = posix.system.socket(posix.AF.INET, posix.SOCK.DGRAM, 0);
    if (posix.errno(rc) != .SUCCESS) return error.Socket;
    const fd: posix.fd_t = @intCast(rc);
    _ = posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
    const fl = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
    if (posix.errno(fl) != .SUCCESS) {
        _ = posix.system.close(fd);
        return error.Socket;
    }
    const nonblock_bit: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");
    const set = posix.system.fcntl(fd, posix.F.SETFL, @as(usize, @intCast(fl)) | nonblock_bit);
    if (posix.errno(set) != .SUCCESS) {
        _ = posix.system.close(fd);
        return error.Socket;
    }
    return fd;
}

fn udpOnce(port: u16, pkt: []const u8, out: []u8, wait_ms: i32, tries: usize) !?[]u8 {
    const fd = try udpClient();
    defer _ = posix.system.close(fd);
    const ip4 = std.Io.net.Ip4Address.parse("127.0.0.1", port) catch return error.Socket;
    const addr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = @bitCast(ip4.bytes),
    };
    var i: usize = 0;
    while (i < tries) : (i += 1) {
        const sent = posix.system.sendto(fd, pkt.ptr, pkt.len, 0, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
        if (posix.errno(sent) != .SUCCESS) return error.Socket;
        var pfd = [1]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        const ready = posix.poll(&pfd, wait_ms) catch return error.Socket;
        if (ready == 0) continue;
        var src: posix.sockaddr.in = undefined;
        var slen: posix.socklen_t = @sizeOf(posix.sockaddr.in);
        const got = posix.system.recvfrom(fd, out.ptr, out.len, 0, @ptrCast(&src), &slen);
        if (posix.errno(got) != .SUCCESS) return error.Socket;
        const n: usize = @intCast(got);
        if (n == 0) continue;
        return out[0..n];
    }
    return null;
}

const h3_pseudo = [_]qpack.Header{
    .{ .name = ":method", .value = "GET" },
    .{ .name = ":scheme", .value = "https" },
    .{ .name = ":path", .value = "/plaintext" },
    .{ .name = ":authority", .value = "localhost" },
};

fn fieldBytes(fields: []const qpack.Header) usize {
    var n: usize = 0;
    for (fields) |f| n += f.name.len + f.value.len;
    return n;
}

test "HTTP/3 version negotiation stays inside the send budget" {
    const id = try quic_tls.loadIdentity(h3_fixture.cert_pem, h3_fixture.key_pem);
    const local = [_]u8{ 9, 9, 9, 9, 9, 9, 9, 9 };
    const slot = try bootQuic(&id, local);
    defer quic.destroy(std.testing.allocator, slot);
    const dcid = [_]u8{0x11} ** 8;
    const scid = [_]u8{0x22} ** 8;
    var dgram: [64]u8 = undefined;
    const dn = foreignLong(&dgram, 0x1a2a3a4a, &dcid, &scid);
    var out: [128]u8 = undefined;
    const reply = try quic.recvDatagram(slot, .{ .addr = 1, .port = 2 }, dgram[0..dn], &out);
    try std.testing.expect(reply > 0);
    try std.testing.expect(reply <= 3 * dn);
    const hdr = try quic.peekLong(out[0..reply]);
    try std.testing.expectEqual(quic.Header.Kind.version_negotiation, hdr.kind);
    try std.testing.expectEqualSlices(u8, &scid, hdr.dcid);
    try std.testing.expectEqualSlices(u8, &dcid, hdr.scid);
    try std.testing.expectEqual(quic.version_1, std.mem.readInt(u32, out[hdr.pn_offset..][0..4], .big));
    try std.testing.expect(!slot.handshake_done);

    const spent = try bootQuic(&id, local);
    defer quic.destroy(std.testing.allocator, spent);
    spent.amp_sent = 1_000_000;
    const quiet = try quic.recvDatagram(spent, .{ .addr = 1, .port = 2 }, dgram[0..dn], &out);
    try std.testing.expectEqual(@as(usize, 0), quiet);
    try std.testing.expectEqual(@as(u64, 1_000_000), spent.amp_sent);
}

test "HTTP/3 drops an unknown connection id and still answers a retrieval" {
    var srv = server.Server.init("127.0.0.1", 0, testHandler, .{
        .workers = 1,
        .http3 = true,
        .http3_cert_pem = h3_fixture.cert_pem,
        .http3_key_pem = h3_fixture.key_pem,
    });
    try srv.listen();
    const port = std.mem.bigToNative(u16, srv.bound_addr.port);
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }

    var body: [64]u8 = undefined;
    const first = try h3_test_client.fetch(port, "/plaintext", "localhost", &body);
    try std.testing.expectEqual(@as(u16, 200), first.status);

    var unknown = [_]u8{0x40} ++ [_]u8{0xab} ** 8 ++ [_]u8{ 0, 1, 2, 3 };
    var got: [256]u8 = undefined;
    const reply = try udpOnce(port, &unknown, &got, 40, 1);
    try std.testing.expect(reply == null);

    var foreign: [64]u8 = undefined;
    const fn_len = foreignLong(&foreign, 0x1a2a3a4a, &[_]u8{0x31} ** 8, &[_]u8{0x32} ** 8);
    const vn = (try udpOnce(port, foreign[0..fn_len], &got, 50, 8)) orelse return error.Timeout;
    const hdr = try quic.peekLong(vn);
    try std.testing.expectEqual(quic.Header.Kind.version_negotiation, hdr.kind);
    try std.testing.expectEqual(quic.version_1, std.mem.readInt(u32, vn[hdr.pn_offset..][0..4], .big));

    const second = try h3_test_client.fetch(port, "/plaintext", "localhost", &body);
    try std.testing.expectEqual(@as(u16, 200), second.status);
    try std.testing.expectEqualStrings(conn.plaintext_body, second.body);
}

test "HTTP/3 reuses one connection for one stream and eight" {
    var srv = server.Server.init("127.0.0.1", 0, conn.benchmarkHandler, .{
        .workers = 1,
        .http3 = true,
        .http3_cert_pem = h3_fixture.cert_pem,
        .http3_key_pem = h3_fixture.key_pem,
    });
    try srv.listen();
    const port = std.mem.bigToNative(u16, srv.bound_addr.port);
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }
    const got = try h3_test_client.probeReuse(port);
    try std.testing.expectEqual(@as(usize, 1), got.one);
    try std.testing.expectEqual(@as(usize, 8), got.eight);
}

test "HTTP/3 refuses a handshake that does not authenticate and an ALPN other than h3" {
    const id = try quic_tls.loadIdentity(h3_fixture.cert_pem, h3_fixture.key_pem);
    const local = [_]u8{ 3, 3, 3, 3, 3, 3, 3, 3 };
    const client_cid = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const original = [_]u8{ 8, 7, 6, 5, 4, 3, 2, 1 };
    const source = quic.Source{ .addr = 0x7f000001, .port = 9 };

    const alpn_conn = try bootQuic(&id, local);
    defer quic.destroy(std.testing.allocator, alpn_conn);
    var alpn_client = try quic_tls.Handshake.initClient([_]u8{0x11} ** 32, [_]u8{0x21} ** 32, client_cid, original);
    try alpn_client.writeClientHello();
    const alpn_at = std.mem.find(u8, alpn_client.initial_send[0..alpn_client.initial_send_len], "h3") orelse return error.Crypto;
    alpn_client.initial_send[alpn_at + 1] = '2';
    var packet: [1500]u8 = undefined;
    const alpn_n = try sealClientInitial(&alpn_client, &original, &client_cid, &packet);
    var out: [2048]u8 = undefined;
    const alpn_reply = try quic.recvDatagram(alpn_conn, source, packet[0..alpn_n], &out);
    try std.testing.expect(alpn_reply > 0);
    try std.testing.expect(alpn_reply <= 3 * alpn_n);
    try std.testing.expect(alpn_conn.closed);
    try std.testing.expect(alpn_conn.discard);
    try std.testing.expect(!alpn_conn.handshake_done);
    try expectQuicClose(out[0..alpn_reply], original, &alpn_client);

    const bad = try bootQuic(&id, local);
    defer quic.destroy(std.testing.allocator, bad);
    var client = try quic_tls.Handshake.initClient([_]u8{0x12} ** 32, [_]u8{0x22} ** 32, client_cid, original);
    try client.writeClientHello();
    const initial_n = try sealClientInitial(&client, &original, &client_cid, &packet);
    const flight = try quic.recvDatagram(bad, source, packet[0..initial_n], &out);
    try std.testing.expect(flight > 0);
    try std.testing.expect(flight <= 3 * initial_n);
    try std.testing.expect(bad.amp_sent <= 3 * bad.amp_recv);
    try takeServerFlight(&client, original, out[0..flight]);
    var finished = client.handshake_send;
    finished[client.handshake_send_len - 1] ^= 0xff;
    var frame: [256]u8 = undefined;
    const flen = try quic.writeCrypto(&frame, finished[0..client.handshake_send_len]);
    const hs_keys = quic_tls.quicKeys(client.client_hs_secret, client.suite);
    const fin_n = try quic.writeLongPacket(&packet, .handshake, &local, &client_cid, frame[0..flen], hs_keys, 0, 0);
    const fin_reply = try quic.recvDatagram(bad, source, packet[0..fin_n], &out);
    try std.testing.expect(fin_reply > 0);
    try std.testing.expect(bad.closed);
    try std.testing.expect(!bad.handshake_done);
    try expectQuicClose(out[0..fin_reply], original, &client);

    const Calls = struct {
        var n: usize = 0;
        fn handle(_: *const conn.Request, resp: *conn.Response) void {
            n += 1;
            resp.body = conn.plaintext_body;
        }
    };
    Calls.n = 0;
    const good = try bootQuic(&id, [_]u8{ 4, 4, 4, 4, 4, 4, 4, 4 });
    defer quic.destroy(std.testing.allocator, good);
    var good_client = try quic_tls.Handshake.initClient([_]u8{0x13} ** 32, [_]u8{0x23} ** 32, client_cid, original);
    good_client.peer_cid = [_]u8{ 4, 4, 4, 4, 4, 4, 4, 4 };
    try good_client.writeClientHello();
    const good_n = try sealClientInitial(&good_client, &original, &client_cid, &packet);
    const good_flight = try quic.recvDatagram(good, source, packet[0..good_n], &out);
    try takeServerFlight(&good_client, original, out[0..good_flight]);
    const good_fin = try quic.writeCrypto(&frame, good_client.handshake_send[0..good_client.handshake_send_len]);
    const good_keys = quic_tls.quicKeys(good_client.client_hs_secret, good_client.suite);
    const good_fin_n = try quic.writeLongPacket(&packet, .handshake, &[_]u8{ 4, 4, 4, 4, 4, 4, 4, 4 }, &client_cid, frame[0..good_fin], good_keys, 0, 0);
    _ = try quic.recvDatagram(good, source, packet[0..good_fin_n], &out);
    try std.testing.expect(good.handshake_done);
    var req: [512]u8 = undefined;
    const rn = try h3.writeGet(&req, "/plaintext", "localhost");
    var resp: [2048]u8 = undefined;
    const sn = try h3.serve(good, .{}, req[0..rn], Calls.handle, &resp);
    var reply_body: [64]u8 = undefined;
    const parsed = try h3.readReply(resp[0..sn], &reply_body);
    try std.testing.expectEqual(@as(u16, 200), parsed.status);
    try std.testing.expectEqual(@as(usize, 1), Calls.n);
    try std.testing.expectEqualStrings(conn.plaintext_body, reply_body[0..parsed.body_len]);
}

test "HTTP/3 discards 0-RTT, probes a path change, and drops an idle handshake" {
    const id = try quic_tls.loadIdentity(h3_fixture.cert_pem, h3_fixture.key_pem);
    const local = [_]u8{ 5, 5, 5, 5, 5, 5, 5, 5 };
    const client_cid = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const original = [_]u8{ 8, 7, 6, 5, 4, 3, 2, 1 };
    const source = quic.Source{ .addr = 0x7f000001, .port = 9 };
    const slot = try bootQuic(&id, local);
    defer quic.destroy(std.testing.allocator, slot);
    slot.streams[0] = .{ .id = 0, .active = true, .recv_off = 4 };
    slot.stream_count = 1;
    const zero_rtt = [_]u8{
        0xd0, 0x00, 0x00, 0x00, 0x01, 8, 1, 2, 3, 4, 5, 6, 7, 8, 8, 9, 9, 9, 9, 9, 9, 9, 9, 0x00,
    };
    var out: [2048]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try quic.recvDatagram(slot, source, &zero_rtt, &out));
    try std.testing.expectEqual(@as(u64, 4), slot.streams[0].recv_off);
    try std.testing.expect(!slot.handshake_done);

    var client = try quic_tls.Handshake.initClient([_]u8{0x14} ** 32, [_]u8{0x24} ** 32, client_cid, original);
    try client.writeClientHello();
    var packet: [1500]u8 = undefined;
    const initial_n = try sealClientInitial(&client, &original, &client_cid, &packet);
    var coalesced: [1600]u8 = undefined;
    @memcpy(coalesced[0..zero_rtt.len], &zero_rtt);
    @memcpy(coalesced[zero_rtt.len..][0..initial_n], packet[0..initial_n]);
    const flight = try quic.recvDatagram(slot, source, coalesced[0 .. zero_rtt.len + initial_n], &out);
    try std.testing.expect(flight > 0);
    try std.testing.expect(flight <= 3 * (zero_rtt.len + initial_n));
    try std.testing.expectEqual(@as(u64, 4), slot.streams[0].recv_off);
    try takeServerFlight(&client, original, out[0..flight]);
    var frame: [256]u8 = undefined;
    const fin = try quic.writeCrypto(&frame, client.handshake_send[0..client.handshake_send_len]);
    const keys = quic_tls.quicKeys(client.client_hs_secret, client.suite);
    const fin_n = try quic.writeLongPacket(&packet, .handshake, &local, &client_cid, frame[0..fin], keys, 0, 0);
    _ = try quic.recvDatagram(slot, source, packet[0..fin_n], &out);
    try std.testing.expect(slot.handshake_done);
    try std.testing.expect(slot.path.verified);
    try std.testing.expectEqual(@as(u64, 4), slot.streams[0].recv_off);

    var moved = [_]u8{0x41} ++ client_cid ++ [_]u8{ 0, 1, 2, 3 };
    const other = quic.Source{ .addr = source.addr, .port = source.port + 1 };
    const probed = try quic.recvDatagram(slot, other, &moved, &out);
    try std.testing.expect(probed > 0);
    try std.testing.expect(!slot.closed);
    try std.testing.expect(!slot.discard);
    try std.testing.expect(slot.probe_pending);
    try std.testing.expect(slot.extra_cid_set);
    try std.testing.expectEqual(source.port, slot.path.port);
    try std.testing.expectEqual(@as(u64, 4), slot.streams[0].recv_off);
    var response = [_]u8{0x1b} ++ slot.probe_data;
    const app = quic_tls.quicKeys(client.client_app_secret, client.suite);
    var pkt: [256]u8 = undefined;
    const pn = try quic.writeShortPacket(&pkt, &local, &response, app, 0);
    _ = try quic.recvDatagram(slot, other, pkt[0..pn], &out);
    try std.testing.expect(!slot.probe_pending);
    try std.testing.expectEqual(other.port, slot.path.port);
    response[1] ^= 0xff;
    slot.probe_pending = true;
    slot.probe_addr = other.addr;
    slot.probe_port = source.port;
    slot.path.port = source.port;
    const mismatch = try quic.writeShortPacket(&pkt, &local, &response, app, 1);
    _ = try quic.recvDatagram(slot, .{ .addr = other.addr, .port = source.port }, pkt[0..mismatch], &out);
    try std.testing.expect(slot.probe_pending);
    try std.testing.expectEqual(source.port, slot.path.port);

    const idle = try bootQuic(&id, local);
    defer quic.destroy(std.testing.allocator, idle);
    var idle_client = try quic_tls.Handshake.initClient([_]u8{0x15} ** 32, [_]u8{0x25} ** 32, client_cid, original);
    try idle_client.writeClientHello();
    const idle_n = try sealClientInitial(&idle_client, &original, &client_cid, &packet);
    const idle_flight = try quic.recvDatagram(idle, source, packet[0..idle_n], &out);
    try std.testing.expect(idle_flight > 0);
    try std.testing.expect(!idle.handshake_done);
    try takeServerFlight(&idle_client, original, out[0..idle_flight]);
    idle.idle_deadline_ms = 1;
    const late = try quic.writeCrypto(&frame, idle_client.handshake_send[0..idle_client.handshake_send_len]);
    const late_keys = quic_tls.quicKeys(idle_client.client_hs_secret, idle_client.suite);
    const late_n = try quic.writeLongPacket(&packet, .handshake, &local, &client_cid, frame[0..late], late_keys, 0, 0);
    const dropped = try quic.recvDatagram(idle, source, packet[0..late_n], &out);
    try std.testing.expectEqual(@as(usize, 0), dropped);
    try std.testing.expect(idle.discard);
    try std.testing.expect(!idle.handshake_done);
    const again = try quic.recvDatagram(idle, source, packet[0..late_n], &out);
    try std.testing.expectEqual(@as(usize, 0), again);
    try std.testing.expect(!idle.handshake_done);
}

test "HTTP/3 refuses a bad field section, an over-limit body, a second control stream, and a push stream" {
    const Calls = struct {
        var n: usize = 0;
        fn handle(_: *const conn.Request, resp: *conn.Response) void {
            n += 1;
            resp.body = conn.plaintext_body;
        }
    };
    const gpa = std.testing.allocator;
    var req: [1500]u8 = undefined;
    var resp: [2048]u8 = undefined;

    const cases = [_][]const qpack.Header{
        &.{
            .{ .name = ":method", .value = "GET" },
            .{ .name = ":path", .value = "/plaintext" },
            .{ .name = ":authority", .value = "localhost" },
        },
        &.{
            .{ .name = ":method", .value = "GET" },
            .{ .name = ":scheme", .value = "http" },
            .{ .name = ":path", .value = "/plaintext" },
            .{ .name = ":authority", .value = "localhost" },
        },
        &.{
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":path", .value = "/plaintext" },
            .{ .name = ":authority", .value = "localhost" },
        },
        &.{
            .{ .name = ":method", .value = "GET" },
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":authority", .value = "localhost" },
        },
    };
    for (cases) |fields| {
        const qconn = try quic.create(gpa);
        defer quic.destroy(gpa, qconn);
        const rn = try h3Request(&req, fields, &.{});
        Calls.n = 0;
        const sn = h3.serve(qconn, .{}, req[0..rn], Calls.handle, &resp) catch 0;
        try std.testing.expectEqual(@as(usize, 0), Calls.n);
        try std.testing.expect(isStreamReset(resp[0..sn]));
        try std.testing.expect(!qconn.closed);
    }

    const sized = fieldBytes(&h3_pseudo);
    {
        const qconn = try quic.create(gpa);
        defer quic.destroy(gpa, qconn);
        const rn = try h3Request(&req, &h3_pseudo, &.{});
        Calls.n = 0;
        const sn = try h3.serve(qconn, .{ .max_head_len = sized }, req[0..rn], Calls.handle, &resp);
        var body: [64]u8 = undefined;
        const reply = try h3.readReply(resp[0..sn], &body);
        try std.testing.expectEqual(@as(u16, 200), reply.status);
        try std.testing.expectEqual(@as(usize, 1), Calls.n);
        try std.testing.expectEqualStrings(conn.plaintext_body, body[0..reply.body_len]);
    }
    {
        const qconn = try quic.create(gpa);
        defer quic.destroy(gpa, qconn);
        const rn = try h3Request(&req, &h3_pseudo, &.{});
        Calls.n = 0;
        const sn = h3.serve(qconn, .{ .max_head_len = sized - 1 }, req[0..rn], Calls.handle, &resp) catch 0;
        try std.testing.expectEqual(@as(usize, 0), Calls.n);
        try std.testing.expect(isStreamReset(resp[0..sn]));
    }

    const with_len = h3_pseudo ++ [_]qpack.Header{.{ .name = "content-length", .value = "1" }};
    {
        const qconn = try quic.create(gpa);
        defer quic.destroy(gpa, qconn);
        const rn = try h3Request(&req, &with_len, "zz");
        Calls.n = 0;
        const sn = h3.serve(qconn, .{}, req[0..rn], Calls.handle, &resp) catch 0;
        try std.testing.expectEqual(@as(usize, 0), Calls.n);
        try std.testing.expect(isStreamReset(resp[0..sn]));
    }
    {
        const qconn = try quic.create(gpa);
        defer quic.destroy(gpa, qconn);
        const rn = try h3Request(&req, &h3_pseudo, "abcd");
        Calls.n = 0;
        const sn = try h3.serve(qconn, .{ .max_body_len = 4 }, req[0..rn], Calls.handle, &resp);
        try std.testing.expectEqual(@as(usize, 1), Calls.n);
        _ = sn;
    }
    {
        const qconn = try quic.create(gpa);
        defer quic.destroy(gpa, qconn);
        const rn = try h3Request(&req, &h3_pseudo, "abcde");
        Calls.n = 0;
        const sn = h3.serve(qconn, .{ .max_body_len = 4 }, req[0..rn], Calls.handle, &resp) catch 0;
        try std.testing.expectEqual(@as(usize, 0), Calls.n);
        try std.testing.expect(isStreamReset(resp[0..sn]));
    }

    {
        const qconn = try quic.create(gpa);
        defer quic.destroy(gpa, qconn);
        const rn = try h3RawHeaders(&req, &[_]u8{ 0x00, 0x80, 0x81 });
        Calls.n = 0;
        const sn = h3.serve(qconn, .{}, req[0..rn], Calls.handle, &resp) catch 0;
        try std.testing.expectEqual(@as(usize, 0), Calls.n);
        try std.testing.expect(isConnClose(resp[0..sn]));
        try std.testing.expect(qconn.closed);
    }
    {
        const qconn = try quic.create(gpa);
        defer quic.destroy(gpa, qconn);
        var n = try h3Request(&req, &h3_pseudo, &.{});
        n += try qStream(req[n..], 14, &[_]u8{0x00}, false);
        Calls.n = 0;
        const sn = h3.serve(qconn, .{}, req[0..n], Calls.handle, &resp) catch 0;
        try std.testing.expectEqual(@as(usize, 0), Calls.n);
        try std.testing.expect(isConnClose(resp[0..sn]));
    }
    {
        const qconn = try quic.create(gpa);
        defer quic.destroy(gpa, qconn);
        var n = try h3Request(&req, &h3_pseudo, &.{});
        n += try qStream(req[n..], 14, &[_]u8{0x01}, false);
        Calls.n = 0;
        const sn = h3.serve(qconn, .{}, req[0..n], Calls.handle, &resp) catch 0;
        try std.testing.expectEqual(@as(usize, 0), Calls.n);
        try std.testing.expect(isConnClose(resp[0..sn]));
    }

    const neighbor = try quic.create(gpa);
    defer quic.destroy(gpa, neighbor);
    const rn = try h3.writeGet(&req, "/plaintext", "localhost");
    Calls.n = 0;
    const sn = try h3.serve(neighbor, .{}, req[0..rn], Calls.handle, &resp);
    var body: [64]u8 = undefined;
    const reply = try h3.readReply(resp[0..sn], &body);
    try std.testing.expectEqual(@as(u16, 200), reply.status);
    try std.testing.expectEqual(@as(usize, 1), Calls.n);
    try std.testing.expectEqualStrings(conn.plaintext_body, body[0..reply.body_len]);
}

test "HTTP/3 closes when the handler sets a 33rd response header" {
    const gpa = std.testing.allocator;
    const qconn = try quic.create(gpa);
    defer quic.destroy(gpa, qconn);
    var req: [512]u8 = undefined;
    const rn = try h3.writeGet(&req, "/plaintext", "localhost");
    var resp: [512]u8 = undefined;
    const Many = struct {
        fn handle(_: *const conn.Request, response: *conn.Response) void {
            var i: usize = 0;
            while (i < 33) : (i += 1) response.setHeader("x", "y") catch {};
        }
    };
    const sn = try h3.serve(qconn, .{}, req[0..rn], Many.handle, &resp);
    try std.testing.expect(isConnClose(resp[0..sn]));
    try std.testing.expect(qconn.closed);
}

threadlocal var h3_batch_calls: usize = 0;
threadlocal var h3_saw_cancel: bool = false;

fn h3Echo(req: *const conn.Request, resp: *conn.Response) void {
    h3_batch_calls += 1;
    if (std.mem.eql(u8, req.target, "/cancel")) h3_saw_cancel = true;
    resp.body = req.target;
}

test "HTTP/3 three streams match across 100 batches, cancel, the concurrent cap, and a lossy pipe" {
    h3_batch_calls = 0;
    const reliable = try h3_test_client.runBatches(h3Echo, 100, .reliable);
    try std.testing.expectEqual(@as(usize, 300), reliable.matched);
    try std.testing.expectEqual(@as(usize, 300), h3_batch_calls);

    h3_batch_calls = 0;
    h3_saw_cancel = false;
    const qconn = try quic.create(std.testing.allocator);
    defer quic.destroy(std.testing.allocator, qconn);
    qconn.used = true;
    const paths = [_][]const u8{ "/a", "/cancel", "/c" };
    var req: [1024]u8 = undefined;
    var rn = try h3.writeGets(&req, &paths, "localhost", 0, true);
    rn += try h3.writeCancel(req[rn..], 4, false);
    var resp: [2048]u8 = undefined;
    var sn = try h3.serve(qconn, .{}, req[0..rn], h3Echo, &resp);
    try std.testing.expect(!h3_saw_cancel);
    try std.testing.expectEqual(@as(usize, 2), h3_batch_calls);
    var body: [32]u8 = undefined;
    const a = try h3.readReplyOn(resp[0..sn], 0, &body);
    try std.testing.expectEqualStrings("/a", body[0..a.body_len]);
    const c = try h3.readReplyOn(resp[0..sn], 8, &body);
    try std.testing.expectEqualStrings("/c", body[0..c.body_len]);

    h3.releaseAnswered(qconn);
    h3_batch_calls = 0;
    rn = try h3.writeGets(&req, &paths, "localhost", 12, false);
    rn += try h3.writeCancel(req[rn..], 16, true);
    sn = try h3.serve(qconn, .{}, req[0..rn], h3Echo, &resp);
    try std.testing.expect(!h3_saw_cancel);
    try std.testing.expectEqual(@as(usize, 2), h3_batch_calls);

    h3.releaseAnswered(qconn);
    h3_batch_calls = 0;
    const three = [_][]const u8{ "/a", "/b", "/c" };
    rn = try h3.writeGets(&req, &three, "localhost", 24, false);
    sn = try h3.serve(qconn, .{ .max_concurrent_streams = 2 }, req[0..rn], h3Echo, &resp);
    try std.testing.expectEqual(@as(usize, 2), h3_batch_calls);
    const kept = try h3.readReplyOn(resp[0..sn], 24, &body);
    try std.testing.expectEqualStrings("/a", body[0..kept.body_len]);
    const kept_b = try h3.readReplyOn(resp[0..sn], 28, &body);
    try std.testing.expectEqualStrings("/b", body[0..kept_b.body_len]);
    try std.testing.expectError(error.State, h3.readReplyOn(resp[0..sn], 32, &body));

    const lossy = try h3_test_client.runBatches(h3Echo, 1, .lossy);
    try std.testing.expectEqual(@as(usize, 3), lossy.matched);
    try std.testing.expect(lossy.dropped > 0);
    try std.testing.expect(lossy.duplicated > 0);
    try std.testing.expect(lossy.reordered > 0);
    try std.testing.expect(lossy.cwnd < 12000);
}

fn frameGrpc(dst: []u8, flag: u8, declared: usize, payload: []const u8) usize {
    dst[0] = flag;
    std.mem.writeInt(u32, dst[1..5], @intCast(declared), .big);
    @memcpy(dst[5..][0..payload.len], payload);
    return 5 + payload.len;
}

fn h2Post(dst: []u8, path: []const u8, ctype: []const u8, trailers: bool, framed: []const u8) usize {
    var pos: usize = 0;
    @memcpy(dst[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(dst, &pos, .settings, 0, 0, &.{});
    var extra: [192]u8 = undefined;
    var en: usize = 0;
    en += hpack.writeLiteral(extra[en..], 31, "", ctype);
    if (trailers) en += hpack.writeLiteral(extra[en..], null, "te", "trailers");
    var cl: [16]u8 = undefined;
    const cl_txt = std.fmt.bufPrint(&cl, "{d}", .{framed.len}) catch unreachable;
    en += hpack.writeLiteral(extra[en..], 28, "", cl_txt);
    var block: [384]u8 = undefined;
    const bn = h2.encodeRequest(&block, "POST", path, "localhost", extra[0..en]);
    h2.appendFrame(dst, &pos, .headers, h2_end_headers, 1, block[0..bn]);
    h2.appendFrame(dst, &pos, .data, h2_end_stream, 1, framed);
    return pos;
}

const H2Parts = struct { data_len: usize, headers: usize };

fn h2Parts(bytes: []const u8, stream: u31, data_out: []u8, headers_out: [][]const u8) H2Parts {
    var pos: usize = 0;
    var dn: usize = 0;
    var hn: usize = 0;
    while (pos + 9 <= bytes.len) {
        const hdr = transport.FrameHeader.decode(bytes[pos..]) orelse break;
        const len: usize = hdr.length;
        if (pos + 9 + len > bytes.len) break;
        const payload = bytes[pos + 9 .. pos + 9 + len];
        pos += 9 + len;
        if (hdr.stream_id != stream) continue;
        if (hdr.frame_type == .data) {
            if (dn + payload.len > data_out.len) break;
            @memcpy(data_out[dn..][0..payload.len], payload);
            dn += payload.len;
        } else if (hdr.frame_type == .headers and hn < headers_out.len) {
            headers_out[hn] = payload;
            hn += 1;
        }
    }
    return .{ .data_len = dn, .headers = hn };
}

fn trailerValue(block: []const u8, name: []const u8) ?u8 {
    const at = std.mem.find(u8, block, name) orelse return null;
    const i = at + name.len;
    if (i + 1 >= block.len) return null;
    const n = block[i];
    if (i + 1 + n > block.len) return null;
    return block[i + 1];
}

test "gRPC unary HTTP/2 call returns the handler bytes and a trailer" {
    const Echo = struct {
        var calls: usize = 0;
        var len: usize = 0;
        var body: [32]u8 = undefined;
        var timeout: bool = false;
        fn reset() void {
            calls = 0;
            len = 0;
            timeout = false;
        }
        fn handle(req: *const conn.Request, resp: *conn.Response) void {
            calls += 1;
            len = @min(req.body.len, body.len);
            @memcpy(body[0..len], req.body[0..len]);
            timeout = req.header("grpc-timeout") != null;
            resp.status = 418;
            resp.body = req.body;
            resp.setHeader("x-ok", "yes") catch {};
            resp.setHeader("connection", "close") catch {};
        }
    };
    Echo.reset();
    const limits: conn.Limits = .{ .grpc = true, .max_body_len = 32 };
    var framed: [16]u8 = undefined;
    const flen = frameGrpc(&framed, 0, 4, "ping");
    var wire: [1024]u8 = undefined;
    const n = h2Post(&wire, "/Echo/Once", "application/grpc", true, framed[0..flen]);
    var out: [4096]u8 = undefined;
    const got = try h2Serve(wire[0..n], limits, Echo.handle, &out);
    try std.testing.expect(got.keep_open);
    try std.testing.expectEqual(@as(usize, 1), Echo.calls);
    try std.testing.expectEqualStrings("ping", Echo.body[0..Echo.len]);
    var data: [32]u8 = undefined;
    var heads: [4][]const u8 = undefined;
    const parts = h2Parts(got.written, 1, &data, &heads);
    try std.testing.expectEqual(@as(usize, 2), parts.headers);
    try std.testing.expectEqualStrings(framed[0..flen], data[0..parts.data_len]);
    try std.testing.expectEqual(@as(u8, 0x88), heads[0][0]);
    try std.testing.expect(std.mem.find(u8, heads[0], "application/grpc") != null);
    try std.testing.expect(std.mem.find(u8, heads[0], "x-ok") != null);
    try std.testing.expect(std.mem.find(u8, heads[0], "connection") == null);
    try std.testing.expect(std.mem.find(u8, heads[0], "grpc-status") == null);
    try std.testing.expectEqual(@as(u8, '0'), trailerValue(heads[1], "grpc-status").?);

    const Status = struct {
        fn handle(req: *const conn.Request, resp: *conn.Response) void {
            resp.body = req.body;
            resp.setHeader("grpc-status", "12") catch {};
            resp.setHeader("grpc-message", "nope") catch {};
        }
    };
    const got_status = try h2Serve(wire[0..n], limits, Status.handle, &out);
    const status_parts = h2Parts(got_status.written, 1, &data, &heads);
    try std.testing.expectEqual(@as(u8, '1'), trailerValue(heads[1], "grpc-status").?);
    try std.testing.expect(std.mem.find(u8, heads[1], "nope") != null);
    try std.testing.expectEqual(parts.data_len, status_parts.data_len);

    const Chunked = struct {
        fn handle(_: *const conn.Request, resp: *conn.Response) void {
            resp.setChunkedChunks(&.{"ab"}) catch {};
        }
    };
    const got_chunk = try h2Serve(wire[0..n], limits, Chunked.handle, &out);
    const chunk_parts = h2Parts(got_chunk.written, 1, &data, &heads);
    try std.testing.expectEqual(@as(usize, 7), chunk_parts.data_len);
    try std.testing.expectEqualStrings("ab", data[5..7]);

    var empty: [8]u8 = undefined;
    const en = frameGrpc(&empty, 0, 0, "");
    const empty_n = h2Post(&wire, "/Echo/Once", "application/grpc+proto", true, empty[0..en]);
    const Empty = struct {
        var len: usize = 99;
        fn handle(req: *const conn.Request, resp: *conn.Response) void {
            len = req.body.len;
            resp.body = req.body;
        }
    };
    const got_empty = try h2Serve(wire[0..empty_n], limits, Empty.handle, &out);
    try std.testing.expectEqual(@as(usize, 0), Empty.len);
    const empty_parts = h2Parts(got_empty.written, 1, &data, &heads);
    try std.testing.expectEqualStrings(empty[0..en], data[0..empty_parts.data_len]);
    try std.testing.expectEqual(@as(u8, '0'), trailerValue(heads[1], "grpc-status").?);

    Echo.reset();
    const n_off = h2Post(&wire, "/Echo/Once", "application/grpc", true, framed[0..flen]);
    const off = try h2Serve(wire[0..n_off], .{ .max_body_len = 32 }, Echo.handle, &out);
    try std.testing.expectEqual(@as(usize, 1), Echo.calls);
    try std.testing.expectEqual(@as(usize, 9), Echo.len);
    try std.testing.expect(std.mem.find(u8, off.written, "grpc-status") == null);

    var plain: [256]u8 = undefined;
    const pn = h2Get(&plain, "GET", "/plaintext", "a", &.{}, 1, true);
    const get = try h2Serve(plain[0..pn], limits, testHandler, &out);
    try std.testing.expectEqual(@as(usize, 1), get.handler_calls);
    try std.testing.expect(std.mem.find(u8, get.written, "Hello, World!") != null);
    try std.testing.expect(std.mem.find(u8, get.written, "grpc-status") == null);
}

test "gRPC refusals skip the handler and HTTP/1.1 stays HTTP/1.1" {
    const Count = struct {
        var calls: usize = 0;
        var len: usize = 0;
        fn handle(req: *const conn.Request, resp: *conn.Response) void {
            calls += 1;
            len = req.body.len;
            resp.body = req.body;
        }
    };
    const limits: conn.Limits = .{ .grpc = true, .max_body_len = 4 };
    var out: [4096]u8 = undefined;
    var wire: [1024]u8 = undefined;
    var framed: [32]u8 = undefined;
    var data: [32]u8 = undefined;
    var heads: [4][]const u8 = undefined;

    Count.calls = 0;
    var n = frameGrpc(&framed, 1, 1, "a");
    var rn = h2Post(&wire, "/Echo/Once", "application/grpc", true, framed[0..n]);
    var got = try h2Serve(wire[0..rn], limits, Count.handle, &out);
    try std.testing.expect(got.keep_open);
    try std.testing.expectEqual(@as(usize, 0), Count.calls);
    var parts = h2Parts(got.written, 1, &data, &heads);
    try std.testing.expectEqual(@as(u8, '1'), trailerValue(heads[1], "grpc-status").?);
    try std.testing.expectEqual(@as(usize, 0), parts.data_len);

    n = frameGrpc(&framed, 0, 1, "a");
    const second = frameGrpc(framed[n..], 0, 1, "b");
    rn = h2Post(&wire, "/Echo/Once", "application/grpc", true, framed[0 .. n + second]);
    const stream_limits: conn.Limits = .{ .grpc = true, .max_body_len = 32 };
    got = try h2Serve(wire[0..rn], stream_limits, Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 1), Count.calls);
    parts = h2Parts(got.written, 1, &data, &heads);
    try std.testing.expectEqual(@as(u8, '0'), trailerValue(heads[1], "grpc-status").?);

    Count.calls = 0;
    n = frameGrpc(&framed, 0, 4, "a");
    rn = h2Post(&wire, "/Echo/Once", "application/grpc", true, framed[0..n]);
    got = try h2Serve(wire[0..rn], limits, Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 0), Count.calls);
    parts = h2Parts(got.written, 1, &data, &heads);
    try std.testing.expectEqual(@as(u8, '1'), trailerValue(heads[1], "grpc-status").?);

    n = frameGrpc(&framed, 0, 5, "abcde");
    rn = h2Post(&wire, "/Echo/Once", "application/grpc", true, framed[0..n]);
    got = try h2Serve(wire[0..rn], limits, Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 0), Count.calls);
    parts = h2Parts(got.written, 1, &data, &heads);
    try std.testing.expectEqual(@as(usize, 2), parts.headers);
    try std.testing.expectEqual(@as(u8, '8'), trailerValue(heads[1], "grpc-status").?);

    n = frameGrpc(&framed, 0, 4, "abcd");
    rn = h2Post(&wire, "/Echo/Once", "application/grpc", true, framed[0..n]);
    got = try h2Serve(wire[0..rn], limits, Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 1), Count.calls);
    try std.testing.expectEqual(@as(usize, 4), Count.len);
    parts = h2Parts(got.written, 1, &data, &heads);
    try std.testing.expectEqualStrings("abcd", data[5..parts.data_len]);

    const wide: conn.Limits = .{ .grpc = true, .max_body_len = 32 };
    n = frameGrpc(&framed, 0, 4, "abcd");
    rn = h2Post(&wire, "/Echo/Once", "application/grpc", false, framed[0..n]);
    got = try h2Serve(wire[0..rn], wide, Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 1), Count.calls);
    try std.testing.expect(std.mem.find(u8, got.written, "grpc-status") == null);
    parts = h2Parts(got.written, 1, &data, &heads);
    try std.testing.expect(parts.headers >= 1 and heads[0][0] == 0x8c);

    Count.calls = 1;
    rn = h2Post(&wire, "/nope", "application/grpc", true, framed[0..n]);
    got = try h2Serve(wire[0..rn], wide, Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 2), Count.calls);
    try std.testing.expectEqual(@as(usize, 9), Count.len);
    try std.testing.expect(std.mem.find(u8, got.written, "grpc-status") == null);

    rn = h2Post(&wire, "/Echo/Once", "text/plain", true, "hi");
    got = try h2Serve(wire[0..rn], wide, Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 3), Count.calls);
    try std.testing.expectEqual(@as(usize, 2), Count.len);

    Count.calls = 0;
    n = frameGrpc(&framed, 1, 1, "a");
    rn = h2Post(&wire, "/Echo/Once", "application/grpc", true, framed[0..n]);
    _ = try h2Serve(wire[0..rn], wide, Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 0), Count.calls);
    n = frameGrpc(&framed, 0, 4, "ping");
    rn = h2Post(&wire, "/Echo/Once", "application/grpc", true, framed[0..n]);
    got = try h2Serve(wire[0..rn], wide, Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 1), Count.calls);
    parts = h2Parts(got.written, 1, &data, &heads);
    try std.testing.expectEqualStrings("ping", data[5..parts.data_len]);

    var http: [256]u8 = undefined;
    const h1 = drive("GET /plaintext HTTP/1.1\r\nHost: a\r\n\r\n", .{ .grpc = true }, &http);
    try std.testing.expect(std.mem.startsWith(u8, h1.written, "HTTP/1.1 200 OK"));
    try std.testing.expect(std.mem.endsWith(u8, h1.written, "Hello, World!"));
    var post: [160]u8 = undefined;
    const head = "POST /echo HTTP/1.1\r\nHost: a\r\nContent-Type: application/grpc\r\nContent-Length: 9\r\n\r\n";
    @memcpy(post[0..head.len], head);
    const plen = frameGrpc(post[head.len..], 0, 4, "ping");
    const echoed = drive(post[0 .. head.len + plen], .{ .grpc = true }, &http);
    try std.testing.expect(std.mem.startsWith(u8, echoed.written, "HTTP/1.1 200 OK"));
    try std.testing.expect(std.mem.find(u8, echoed.written, "ping") != null);
    const defaults: conn.Limits = .{};
    try std.testing.expect(!defaults.grpc);
    try std.testing.expectEqual(defaults.max_body_len, defaults.requestBodyCap());

    var srv = server.Server.init("127.0.0.1", 0, testHandler, .{ .grpc = true });
    try srv.listen();
    defer if (srv.bound_lfd >= 0) {
        _ = posix.system.close(srv.bound_lfd);
    };
    try std.testing.expect(srv.bound_lfd >= 0);
    try std.testing.expect(srv.udp_fd < 0);
}

test "gRPC server stream sends each message and one trailer" {
    const Stream = struct {
        var calls: usize = 0;
        fn two(_: *const conn.Request, resp: *conn.Response) void {
            calls += 1;
            resp.setGrpcMessages(&.{ "ab", "cd" });
        }
        fn many(_: *const conn.Request, resp: *conn.Response) void {
            calls += 1;
            var msgs: [33][]const u8 = undefined;
            for (&msgs) |*msg| msg.* = "x";
            resp.setGrpcMessages(&msgs);
        }
        fn unary(_: *const conn.Request, resp: *conn.Response) void {
            calls += 1;
            resp.body = "nope";
        }
    };
    const limits: conn.Limits = .{ .grpc = true, .max_body_len = 64 };
    var framed: [16]u8 = undefined;
    const flen = frameGrpc(&framed, 0, 1, "z");
    var wire: [1024]u8 = undefined;
    const n = h2Post(&wire, "/Echo/Once", "application/grpc", true, framed[0..flen]);
    var out: [4096]u8 = undefined;
    Stream.calls = 0;
    const got = try h2Serve(wire[0..n], limits, Stream.two, &out);
    try std.testing.expectEqual(@as(usize, 1), Stream.calls);
    var data: [64]u8 = undefined;
    var heads: [4][]const u8 = undefined;
    const parts = h2Parts(got.written, 1, &data, &heads);
    try std.testing.expectEqual(@as(usize, 2), parts.headers);
    try std.testing.expectEqual(@as(u8, 0), data[0]);
    try std.testing.expectEqualStrings("ab", data[5..7]);
    try std.testing.expectEqualStrings("cd", data[12..14]);
    try std.testing.expectEqual(@as(u8, '0'), trailerValue(heads[1], "grpc-status").?);

    Stream.calls = 0;
    const over = try h2Serve(wire[0..n], limits, Stream.many, &out);
    try std.testing.expectEqual(@as(usize, 1), Stream.calls);
    const over_parts = h2Parts(over.written, 1, &data, &heads);
    try std.testing.expectEqual(@as(usize, 0), over_parts.data_len);
    try std.testing.expectEqual(@as(u8, '8'), trailerValue(heads[1], "grpc-status").?);

    var twice: [16]u8 = undefined;
    var tn: usize = frameGrpc(twice[0..], 0, 1, "a");
    tn += frameGrpc(twice[tn..], 0, 1, "b");
    const rn = h2Post(&wire, "/Echo/Once", "application/grpc", true, twice[0..tn]);
    Stream.calls = 0;
    const streamed = try h2Serve(wire[0..rn], limits, Stream.unary, &out);
    try std.testing.expectEqual(@as(usize, 1), Stream.calls);
    const stream_parts = h2Parts(streamed.written, 1, &data, &heads);
    try std.testing.expectEqual(@as(u8, '0'), trailerValue(heads[1], "grpc-status").?);
    try std.testing.expect(stream_parts.headers >= 2);
}

test "gRPC handler status 5 reaches the trailer and 17 becomes 13" {
    const Status = struct {
        var code: []const u8 = "0";
        fn handle(req: *const conn.Request, resp: *conn.Response) void {
            resp.body = req.body;
            resp.setHeader("grpc-status", code) catch {};
        }
    };
    const limits: conn.Limits = .{ .grpc = true, .max_body_len = 32 };
    var framed: [16]u8 = undefined;
    const flen = frameGrpc(&framed, 0, 4, "ping");
    var wire: [1024]u8 = undefined;
    const n = h2Post(&wire, "/Echo/Once", "application/grpc", true, framed[0..flen]);
    var out: [4096]u8 = undefined;
    var data: [32]u8 = undefined;
    var heads: [4][]const u8 = undefined;

    Status.code = "5";
    var got = try h2Serve(wire[0..n], limits, Status.handle, &out);
    var parts = h2Parts(got.written, 1, &data, &heads);
    try std.testing.expectEqual(@as(u8, '5'), trailerValue(heads[1], "grpc-status").?);

    Status.code = "17";
    got = try h2Serve(wire[0..n], limits, Status.handle, &out);
    parts = h2Parts(got.written, 1, &data, &heads);
    try std.testing.expect(parts.headers >= 2);
    try std.testing.expect(std.mem.find(u8, heads[1], "13") != null);
}

test "gRPC timeout skips an expired call and rejects a malformed timeout" {
    const Count = struct {
        var calls: usize = 0;
        fn handle(req: *const conn.Request, resp: *conn.Response) void {
            calls += 1;
            resp.body = req.body;
        }
    };
    const limits: conn.Limits = .{ .grpc = true, .max_body_len = 32 };
    var framed: [16]u8 = undefined;
    const flen = frameGrpc(&framed, 0, 4, "ping");
    var out: [4096]u8 = undefined;
    var data: [32]u8 = undefined;
    var heads: [4][]const u8 = undefined;

    var wire: [1024]u8 = undefined;
    var n = h2PostTimeout(&wire, framed[0..flen], "1n");
    Count.calls = 0;
    var got = try h2Serve(wire[0..n], limits, Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 0), Count.calls);
    var parts = h2Parts(got.written, 1, &data, &heads);
    try std.testing.expectEqual(@as(u8, '4'), trailerValue(heads[1], "grpc-status").?);

    n = h2PostTimeout(&wire, framed[0..flen], "10S");
    got = try h2Serve(wire[0..n], limits, Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 1), Count.calls);

    n = h2PostTimeout(&wire, framed[0..flen], "nope");
    Count.calls = 0;
    got = try h2Serve(wire[0..n], limits, Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 0), Count.calls);
    parts = h2Parts(got.written, 1, &data, &heads);
    try std.testing.expect(parts.headers >= 2);
    try std.testing.expect(std.mem.find(u8, heads[1], "13") != null);
}

test "gRPC gzip reaches the handler when the flag is on" {
    const Echo = struct {
        var body: [16]u8 = undefined;
        var len: usize = 0;
        fn handle(req: *const conn.Request, resp: *conn.Response) void {
            len = req.body.len;
            @memcpy(body[0..len], req.body);
            resp.body = req.body;
        }
    };
    var gz: [64]u8 = undefined;
    const gz_n = try grpc.gzipCompress("ping", &gz);
    var framed: [80]u8 = undefined;
    framed[0] = 1;
    std.mem.writeInt(u32, framed[1..5], @intCast(gz_n), .big);
    @memcpy(framed[5..][0..gz_n], gz[0..gz_n]);
    var wire: [1024]u8 = undefined;
    const n = h2PostEncoding(&wire, framed[0 .. 5 + gz_n], "gzip");
    var out: [4096]u8 = undefined;

    Echo.len = 0;
    _ = try h2Serve(wire[0..n], .{ .grpc = true, .grpc_gzip = true, .max_body_len = 32 }, Echo.handle, &out);
    try std.testing.expectEqualStrings("ping", Echo.body[0..Echo.len]);

    Echo.len = 0;
    var data: [32]u8 = undefined;
    var heads: [4][]const u8 = undefined;
    const off = try h2Serve(wire[0..n], .{ .grpc = true, .max_body_len = 32 }, Echo.handle, &out);
    try std.testing.expectEqual(@as(usize, 0), Echo.len);
    const parts = h2Parts(off.written, 1, &data, &heads);
    try std.testing.expect(parts.headers >= 2);
    try std.testing.expect(std.mem.find(u8, heads[1], "13") != null);

    framed[5] ^= 0xff;
    const bad = h2PostEncoding(&wire, framed[0 .. 5 + gz_n], "gzip");
    Echo.len = 0;
    const corrupt = try h2Serve(wire[0..bad], .{ .grpc = true, .grpc_gzip = true, .max_body_len = 32 }, Echo.handle, &out);
    try std.testing.expectEqual(@as(usize, 0), Echo.len);
    const bad_parts = h2Parts(corrupt.written, 1, &data, &heads);
    try std.testing.expect(bad_parts.headers >= 2);
    try std.testing.expect(std.mem.find(u8, heads[1], "13") != null);
}

fn h2PostTimeout(dst: []u8, framed: []const u8, timeout: []const u8) usize {
    return h2PostExtra(dst, framed, "grpc-timeout", timeout);
}

fn h2PostEncoding(dst: []u8, framed: []const u8, encoding: []const u8) usize {
    return h2PostExtra(dst, framed, "grpc-encoding", encoding);
}

fn h2PostExtra(dst: []u8, framed: []const u8, name: []const u8, value: []const u8) usize {
    var pos: usize = 0;
    @memcpy(dst[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(dst, &pos, .settings, 0, 0, &.{});
    var extra: [256]u8 = undefined;
    var en: usize = 0;
    en += hpack.writeLiteral(extra[en..], 31, "", "application/grpc");
    en += hpack.writeLiteral(extra[en..], null, "te", "trailers");
    en += hpack.writeLiteral(extra[en..], null, name, value);
    var cl: [16]u8 = undefined;
    const cl_txt = std.fmt.bufPrint(&cl, "{d}", .{framed.len}) catch unreachable;
    en += hpack.writeLiteral(extra[en..], 28, "", cl_txt);
    var block: [384]u8 = undefined;
    const bn = h2.encodeRequest(&block, "POST", "/Echo/Once", "localhost", extra[0..en]);
    h2.appendFrame(dst, &pos, .headers, h2_end_headers, 1, block[0..bn]);
    h2.appendFrame(dst, &pos, .data, h2_end_stream, 1, framed);
    return pos;
}

test "HTTP/2 writes each setStream chunk as DATA" {
    const Chunks = struct {
        fn handle(_: *const conn.Request, resp: *conn.Response) void {
            resp.setStream(&.{ "ab", "cd" }) catch {};
        }
    };
    var built: [512]u8 = undefined;
    const n = h2Get(&built, "GET", "/plain", "localhost", &.{}, 1, true);
    var out: [4096]u8 = undefined;
    const got = try h2Serve(built[0..n], .{}, Chunks.handle, &out);
    var data: [32]u8 = undefined;
    var heads: [4][]const u8 = undefined;
    const parts = h2Parts(got.written, 1, &data, &heads);
    try std.testing.expectEqualStrings("abcd", data[0..parts.data_len]);
}

test "websocket upgrade echoes a masked text frame" {
    const Ws = struct {
        fn handle(req: *const conn.Request, resp: *conn.Response) void {
            if (req.header("sec-websocket-key")) |key| {
                resp.acceptWebSocket(key) catch {};
                return;
            }
            resp.body = req.body;
        }
    };
    const req = "GET /chat HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";
    var rbuf: [256]u8 = undefined;
    @memcpy(rbuf[0..req.len], req);
    var rlen: usize = req.len;
    var wbuf: [512]u8 = undefined;
    var wlen: usize = 0;
    var body: [64]u8 = undefined;
    var sent = false;
    var ext: []const u8 = "";
    const step = conn.processBuffer(&rbuf, &rlen, &wbuf, &wlen, &body, .{}, Ws.handle, false, &sent, &ext);
    try std.testing.expect(step.websocket);
    try std.testing.expect(std.mem.find(u8, wbuf[0..wlen], "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") != null);
    const path = conn.takeWebSocket().?;
    const mask = [_]u8{ 1, 2, 3, 4 };
    rbuf[0] = 0x81;
    rbuf[1] = 0x82;
    @memcpy(rbuf[2..6], &mask);
    rbuf[6] = 'h' ^ mask[0];
    rbuf[7] = 'i' ^ mask[1];
    rlen = 8;
    wlen = 0;
    const pumped = ws_mod.pump(&rbuf, &rlen, &wbuf, &wlen, path, Ws.handle);
    try std.testing.expect(pumped.keep_open);
    try std.testing.expectEqual(@as(u8, 0x81), wbuf[0]);
    try std.testing.expectEqualStrings("hi", wbuf[2..4]);
}

fn tlsReadPush(fd: posix.fd_t, client: *tls_mod.Session, plain: []u8, plain_len: *usize) !void {
    var rec: [4096]u8 = undefined;
    var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const ready = posix.poll(&pfd, 1000) catch return error.Poll;
    if (ready == 0) return error.Timeout;
    const rc = posix.system.read(fd, &rec, rec.len);
    if (posix.errno(rc) != .SUCCESS) return error.Read;
    const n: usize = @intCast(rc);
    if (n == 0) return error.Read;
    var flight: [4096]u8 = undefined;
    const pushed = try client.push(rec[0..n], &flight, plain[plain_len.*..]);
    plain_len.* += pushed.plain_len;
    if (pushed.written > 0) try writeAllFd(fd, flight[0..pushed.written]);
}

test "TLS listen rejects a bad certificate and serves HTTP/1.1 and HTTP/2" {
    var bad = server.Server.init("127.0.0.1", 0, testHandler, .{ .tls = true, .tls_cert_pem = "nope", .tls_key_pem = "nope" });
    try std.testing.expectError(error.Crypto, bad.listen());
    try std.testing.expect(bad.bound_lfd < 0);

    var srv = server.Server.init("127.0.0.1", 0, testHandler, .{
        .workers = 1,
        .tls = true,
        .tls_cert_pem = h3_fixture.cert_pem,
        .tls_key_pem = h3_fixture.key_pem,
    });
    try srv.listen();
    const port = std.mem.bigToNative(u16, srv.bound_addr.port);
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }

    // A client that does not start TLS is closed without a response.
    const clear = try tcpConnect(port);
    defer _ = posix.system.close(clear);
    try writeAllFd(clear, "GET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n");
    var clear_buf: [64]u8 = undefined;
    const clear_rc = posix.system.read(clear, &clear_buf, clear_buf.len);
    // Closing with unread bytes may surface as a reset instead of an end of stream.
    switch (posix.errno(clear_rc)) {
        .SUCCESS => try std.testing.expectEqual(@as(usize, 0), @as(usize, @intCast(clear_rc))),
        .CONNRESET => {},
        else => return error.TestUnexpectedResult,
    }

    const fd = try tcpConnect(port);
    defer _ = posix.system.close(fd);
    var client = try tls_mod.Session.initClient([_]u8{0x11} ** 32, [_]u8{0x21} ** 32, .http1);
    var hello: [512]u8 = undefined;
    const hn = try client.clientHello(&hello);
    try writeAllFd(fd, hello[0..hn]);
    var plain: [2048]u8 = undefined;
    var pn: usize = 0;
    var sent = false;
    var turns: u8 = 0;
    while (turns < 8 and std.mem.find(u8, plain[0..pn], conn.plaintext_body) == null) : (turns += 1) {
        try tlsReadPush(fd, &client, &plain, &pn);
        if (client.ready and !sent) {
            var sealed: [512]u8 = undefined;
            const req = "GET /plaintext HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
            const sn = try client.seal(req, &sealed);
            try writeAllFd(fd, sealed[0..sn]);
            sent = true;
        }
    }
    try std.testing.expect(std.mem.find(u8, plain[0..pn], conn.plaintext_body) != null);

    const fd2 = try tcpConnect(port);
    defer _ = posix.system.close(fd2);
    var h2client = try tls_mod.Session.initClient([_]u8{0x12} ** 32, [_]u8{0x22} ** 32, .h2);
    const hn2 = try h2client.clientHello(&hello);
    try writeAllFd(fd2, hello[0..hn2]);
    pn = 0;
    sent = false;
    turns = 0;
    while (turns < 8 and std.mem.find(u8, plain[0..pn], conn.plaintext_body) == null) : (turns += 1) {
        try tlsReadPush(fd2, &h2client, &plain, &pn);
        if (h2client.ready and !sent) {
            var built: [512]u8 = undefined;
            const bn = h2Get(&built, "GET", "/plaintext", "localhost", &.{}, 1, true);
            h2UseHttps(built[0..bn]);
            var sealed: [1024]u8 = undefined;
            const sn = try h2client.seal(built[0..bn], &sealed);
            try writeAllFd(fd2, sealed[0..sn]);
            sent = true;
        }
    }
    try std.testing.expect(std.mem.find(u8, plain[0..pn], conn.plaintext_body) != null);
}

const live_body_len = 1 << 20;

/// Byte `i` of the `/big` body. The period is not a power of two, so a lost or repeated piece shows.
fn liveByte(i: usize) u8 {
    return @truncate(i % 251);
}

var live_body: [live_body_len]u8 = undefined;

fn liveHandler(req: *const conn.Request, resp: *conn.Response) void {
    if (std.mem.eql(u8, req.target, "/big")) {
        resp.body = &live_body;
    } else if (std.mem.eql(u8, req.target, "/echo")) {
        resp.body = req.body;
    } else {
        _ = resp.formatBody("{s} host={s}", .{ req.target, req.header("host") orelse "-" });
    }
}

/// A server with one worker, so every connection of a test shares its buffers.
const LiveServer = struct {
    srv: server.Server,
    th: std.Thread,
    port: u16,

    fn start(self: *LiveServer, tls: bool) !void {
        for (&live_body, 0..) |*byte, i| byte.* = liveByte(i);
        self.srv = server.Server.init("127.0.0.1", 0, liveHandler, .{
            .workers = 1,
            .tls = tls,
            .tls_cert_pem = h3_fixture.cert_pem,
            .tls_key_pem = h3_fixture.key_pem,
        });
        try self.srv.listen();
        self.port = std.mem.bigToNative(u16, self.srv.bound_addr.port);
        self.th = try std.Thread.spawn(.{}, runTestServer, .{&self.srv});
    }

    fn stop(self: *LiveServer) void {
        self.srv.stop();
        self.th.join();
    }
};

/// Collects what a connection receives and takes responses from it in order.
const LiveClient = struct {
    fd: posix.fd_t,
    got: std.ArrayList(u8) = .empty,
    off: usize = 0,
    tls: ?tls_mod.Session = null,

    fn connect(port: u16) !LiveClient {
        const fd = try tcpConnect(port);
        // A small window makes the server wait for this reader.
        const small: c_int = 16384;
        try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVBUF, std.mem.asBytes(&small));
        return .{ .fd = fd };
    }

    fn connectTls(port: u16, seed: u8) !LiveClient {
        var self = try connect(port);
        errdefer self.close();
        self.tls = try tls_mod.Session.initClient([_]u8{seed} ** 32, [_]u8{seed + 1} ** 32, .http1);
        var hello: [512]u8 = undefined;
        const n = try self.tls.?.clientHello(&hello);
        try writeAllFd(self.fd, hello[0..n]);
        while (!self.tls.?.ready) try self.fill();
        return self;
    }

    fn close(self: *LiveClient) void {
        _ = posix.system.close(self.fd);
        self.got.deinit(std.testing.allocator);
        if (self.tls) |*session| session.deinit();
    }

    fn send(self: *LiveClient, bytes: []const u8) !void {
        const session = if (self.tls) |*s| s else return writeAllFd(self.fd, bytes);
        var rec: [tls_mod.max_record]u8 = undefined;
        var off: usize = 0;
        while (off < bytes.len) {
            const take = @min(bytes.len - off, tls_mod.max_plain);
            const n = try session.seal(bytes[off..][0..take], &rec);
            try writeAllFd(self.fd, rec[0..n]);
            off += take;
        }
    }

    fn fill(self: *LiveClient) !void {
        const gpa = std.testing.allocator;
        var pfd = [_]posix.pollfd{.{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&pfd, 5000) == 0) return error.Timeout;
        var buf: [8192]u8 = undefined;
        const rc = posix.system.read(self.fd, &buf, buf.len);
        if (posix.errno(rc) != .SUCCESS) return error.Read;
        if (rc == 0) return error.EndOfStream;
        const bytes = buf[0..@intCast(rc)];
        const session = if (self.tls) |*s| s else return self.got.appendSlice(gpa, bytes);
        var flight: [4096]u8 = undefined;
        var plain: [buf.len + tls_mod.max_plain]u8 = undefined;
        const pushed = try session.push(bytes, &flight, &plain);
        if (pushed.written > 0) try writeAllFd(self.fd, flight[0..pushed.written]);
        try self.got.appendSlice(gpa, plain[0..pushed.plain_len]);
    }

    /// The body of the next response. It is valid until the next call.
    fn body(self: *LiveClient) ![]const u8 {
        const end = while (true) {
            if (std.mem.find(u8, self.got.items[self.off..], "\r\n\r\n")) |at| break self.off + at + 4;
            try self.fill();
        };
        const head = self.got.items[self.off..end];
        try std.testing.expect(std.mem.startsWith(u8, head, "HTTP/1.1 200"));
        const name = "content-length: ";
        const at = std.mem.find(u8, head, name).? + name.len;
        const len = try std.fmt.parseInt(usize, head[at..][0..std.mem.find(u8, head[at..], "\r\n").?], 10);
        while (self.got.items.len < end + len) try self.fill();
        self.off = end + len;
        return self.got.items[end..][0..len];
    }
};

fn pauseMs(ms: u32) void {
    var ts: posix.timespec = .{ .sec = 0, .nsec = @as(i64, ms) * std.time.ns_per_ms };
    _ = posix.system.nanosleep(&ts, null);
}

test "a custom handler sees Host on the benchmark targets" {
    var live: LiveServer = undefined;
    try live.start(false);
    defer live.stop();
    var client = try LiveClient.connect(live.port);
    defer client.close();
    try client.send("GET /plaintext HTTP/1.1\r\nHost: one.example\r\n\r\nGET /document HTTP/1.1\r\nHost: two.example\r\n\r\n");
    try std.testing.expectEqualStrings("/plaintext host=one.example", try client.body());
    try std.testing.expectEqualStrings("/document host=two.example", try client.body());
}

test "live-socket pipelining past a full output buffer answers every request in order" {
    var live: LiveServer = undefined;
    try live.start(false);
    defer live.stop();
    var client = try LiveClient.connect(live.port);
    defer client.close();

    const gpa = std.testing.allocator;
    var reqs: std.ArrayList(u8) = .empty;
    defer reqs.deinit(gpa);
    for (0..300) |i| try reqs.print(gpa, "GET /item/{d} HTTP/1.1\r\nHost: a\r\n\r\n", .{i});
    for (0..3) |i| try reqs.print(gpa, "GET /big HTTP/1.1\r\nHost: a\r\n\r\nGET /after/{d} HTTP/1.1\r\nHost: a\r\n\r\n", .{i});
    try client.send(reqs.items);
    pauseMs(20);

    var want: [64]u8 = undefined;
    for (0..300) |i| {
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want, "/item/{d} host=a", .{i}), try client.body());
    }
    for (0..3) |i| {
        try std.testing.expect(std.mem.eql(u8, &live_body, try client.body()));
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want, "/after/{d} host=a", .{i}), try client.body());
    }
}

test "live-socket slow TLS readers each get a whole body" {
    var live: LiveServer = undefined;
    try live.start(true);
    defer live.stop();
    var clients: [2]LiveClient = undefined;
    clients[0] = try LiveClient.connectTls(live.port, 0x11);
    defer clients[0].close();
    clients[1] = try LiveClient.connectTls(live.port, 0x31);
    defer clients[1].close();
    for (&clients) |*client| try client.send("GET /big HTTP/1.1\r\nHost: a\r\n\r\nGET /after HTTP/1.1\r\nHost: a\r\n\r\n");
    pauseMs(20);
    // Take turns, so the server moves between the two sessions while both are blocked.
    for (0..32) |_| for (&clients) |*client| try client.fill();
    for (&clients) |*client| {
        try std.testing.expect(std.mem.eql(u8, &live_body, try client.body()));
        try std.testing.expectEqualStrings("/after host=a", try client.body());
    }
}

test "live-socket echo to a slow reader is exact while another connection uploads" {
    const gpa = std.testing.allocator;
    const len = 1_000_000;
    const upload = try gpa.alloc(u8, len);
    defer gpa.free(upload);
    const head = std.fmt.comptimePrint("POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: {d}\r\n\r\n", .{len});

    for ([_]bool{ false, true }) |tls| {
        var live: LiveServer = undefined;
        try live.start(tls);
        defer live.stop();
        var clients: [3]LiveClient = undefined;
        var open: usize = 0;
        defer for (clients[0..open]) |*client| client.close();
        for (&clients, 0..) |*client, i| {
            const seed: u8 = @intCast(0x11 + 2 * i);
            client.* = if (tls) try LiveClient.connectTls(live.port, seed) else try LiveClient.connect(live.port);
            open += 1;
        }
        for (&clients, 0..) |*client, i| {
            for (upload, 0..) |*byte, at| byte.* = liveByte(at + i * 100);
            try client.send(head);
            try client.send(upload);
            pauseMs(10);
        }
        for (&clients, 0..) |*client, i| {
            for (upload, 0..) |*byte, at| byte.* = liveByte(at + i * 100);
            try std.testing.expect(std.mem.eql(u8, upload, try client.body()));
        }
    }
}

/// Forwards UDP between one client and a server, and loses the datagrams it is told to.
const LossyRelay = struct {
    listen_fd: posix.fd_t,
    server_fd: posix.fd_t,
    port: u16,
    /// Bit `i` loses datagram `i` in that direction.
    drop_up: u64 = 0,
    drop_down: u64 = 0,
    /// Lose every nth datagram, counted over both directions. 0 loses none.
    drop_every: u32 = 0,
    dropped: u32 = 0,
    stop: std.atomic.Value(bool) = .init(false),

    fn open(server_port: u16) !LossyRelay {
        const any = posix.sockaddr.in{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        const up = posix.sockaddr.in{ .port = std.mem.nativeToBig(u16, server_port), .addr = any.addr };
        const a = posix.system.socket(posix.AF.INET, posix.SOCK.DGRAM, 0);
        const b = posix.system.socket(posix.AF.INET, posix.SOCK.DGRAM, 0);
        if (posix.errno(a) != .SUCCESS or posix.errno(b) != .SUCCESS) return error.Socket;
        const listen_fd: posix.fd_t = @intCast(a);
        const server_fd: posix.fd_t = @intCast(b);
        if (posix.errno(posix.system.bind(listen_fd, @ptrCast(&any), @sizeOf(posix.sockaddr.in))) != .SUCCESS) return error.Socket;
        if (posix.errno(posix.system.connect(server_fd, @ptrCast(&up), @sizeOf(posix.sockaddr.in))) != .SUCCESS) return error.Socket;
        var bound: posix.sockaddr.in = undefined;
        var len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
        if (posix.errno(posix.system.getsockname(listen_fd, @ptrCast(&bound), &len)) != .SUCCESS) return error.Socket;
        return .{ .listen_fd = listen_fd, .server_fd = server_fd, .port = std.mem.bigToNative(u16, bound.port) };
    }

    fn close(self: *LossyRelay) void {
        _ = posix.system.close(self.listen_fd);
        _ = posix.system.close(self.server_fd);
    }

    fn loses(self: *LossyRelay, mask: u64, index: u32, total: u32) bool {
        const hit = (index < 64 and mask >> @intCast(index) & 1 != 0) or
            (self.drop_every != 0 and total % self.drop_every == self.drop_every - 1);
        if (hit) self.dropped += 1;
        return hit;
    }

    fn run(self: *LossyRelay) void {
        var client: posix.sockaddr.in = undefined;
        var client_len: posix.socklen_t = 0;
        var ups: u32 = 0;
        var downs: u32 = 0;
        var buf: [4096]u8 = undefined;
        while (!self.stop.load(.acquire)) {
            var pfds = [2]posix.pollfd{
                .{ .fd = self.listen_fd, .events = posix.POLL.IN, .revents = 0 },
                .{ .fd = self.server_fd, .events = posix.POLL.IN, .revents = 0 },
            };
            if ((posix.poll(&pfds, 20) catch return) == 0) continue;
            if (pfds[0].revents != 0) {
                client_len = @sizeOf(posix.sockaddr.in);
                const rc = posix.system.recvfrom(self.listen_fd, &buf, buf.len, 0, @ptrCast(&client), &client_len);
                if (posix.errno(rc) == .SUCCESS) {
                    const lost = self.loses(self.drop_up, ups, ups + downs);
                    ups += 1;
                    if (!lost) _ = posix.system.send(self.server_fd, &buf, @intCast(rc), 0);
                }
            }
            if (pfds[1].revents != 0) {
                const rc = posix.system.recv(self.server_fd, &buf, buf.len, 0);
                if (posix.errno(rc) == .SUCCESS and client_len != 0) {
                    const lost = self.loses(self.drop_down, downs, ups + downs);
                    downs += 1;
                    if (!lost) _ = posix.system.sendto(self.listen_fd, &buf, @intCast(rc), 0, @ptrCast(&client), client_len);
                }
            }
        }
    }
};

const LossCase = struct {
    /// More than two packets of response.
    const body_len = 3000;
    const names = "abcdefghijklmnopqrstuvwxyz";
    var body: [body_len]u8 = undefined;
    var calls: [names.len]std.atomic.Value(u32) = [_]std.atomic.Value(u32){.init(0)} ** names.len;

    relay: LossyRelay,
    index: usize,
    result: anyerror!void = error.Unfinished,

    fn handle(req: *const conn.Request, resp: *conn.Response) void {
        _ = calls[req.target[1] - 'a'].fetchAdd(1, .monotonic);
        resp.body = &body;
    }

    fn run(self: *LossCase) void {
        self.result = self.check();
    }

    fn check(self: *LossCase) !void {
        const th = try std.Thread.spawn(.{}, LossyRelay.run, .{&self.relay});
        defer {
            self.relay.stop.store(true, .release);
            th.join();
        }
        var got_body: [4096]u8 = undefined;
        const path = [_]u8{ '/', names[self.index] };
        const got = try h3_test_client.fetch(self.relay.port, &path, "localhost", &got_body);
        try std.testing.expectEqual(@as(u16, 200), got.status);
        try std.testing.expectEqualSlices(u8, &body, got.body);
        try std.testing.expectEqual(@as(u32, 1), calls[self.index].load(.monotonic));
    }
};

test "HTTP/3 answers once when any single datagram is lost, and when one in four is" {
    for (&LossCase.body, 0..) |*b, i| b.* = @truncate(i *% 7);
    for ([_]server.Backend{ .auto, .poll }) |backend| {
        for (&LossCase.calls) |*n| n.store(0, .monotonic);
        var srv = server.Server.init("127.0.0.1", 0, LossCase.handle, .{
            .workers = 1,
            .http3 = true,
            .http3_cert_pem = h3_fixture.cert_pem,
            .http3_key_pem = h3_fixture.key_pem,
        });
        srv.backend = backend;
        try srv.listen();
        const port = std.mem.bigToNative(u16, srv.bound_addr.port);
        const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
        defer {
            srv.stop();
            th.join();
        }

        // The cases run together, so the test takes as long as the slowest one.
        var cases: [14]LossCase = undefined;
        var threads: [cases.len]std.Thread = undefined;
        for (&cases, 0..) |*c, i| {
            c.* = .{ .relay = try LossyRelay.open(port), .index = i };
            const nth = @as(u64, 1) << @intCast(i / 2);
            if (i >= 12) {
                c.relay.drop_every = 4;
            } else if (i % 2 == 0) c.relay.drop_up = nth else c.relay.drop_down = nth;
        }
        for (&cases, &threads) |*c, *t| t.* = try std.Thread.spawn(.{}, LossCase.run, .{c});
        for (threads) |t| t.join();
        for (&cases, 0..) |*c, i| {
            defer c.relay.close();
            c.result catch |err| {
                std.debug.print("loss case {d}: {s}\n", .{ i, @errorName(err) });
                return err;
            };
            // The first client and server datagrams always exist, so those cases must have lost one.
            if (i < 2 or i >= 12) try std.testing.expect(c.relay.dropped > 0);
        }
    }
}

test "HTTP/3 server repairs a lost response before the client asks again" {
    for (&LossCase.body, 0..) |*b, i| b.* = @truncate(i *% 7);
    var srv = server.Server.init("127.0.0.1", 0, LossCase.handle, .{
        .workers = 1,
        .http3 = true,
        .http3_cert_pem = h3_fixture.cert_pem,
        .http3_key_pem = h3_fixture.key_pem,
    });
    try srv.listen();
    const th = try std.Thread.spawn(.{}, runTestServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }
    // Everything the server sends after its first two datagrams is the response. Losing all of it
    // leaves the client nothing to acknowledge, and this client repeats nothing, so only the server's
    // own timer can repair it.
    var relay = try LossyRelay.open(std.mem.bigToNative(u16, srv.bound_addr.port));
    defer relay.close();
    relay.drop_down = 0b111100;
    const relay_th = try std.Thread.spawn(.{}, LossyRelay.run, .{&relay});
    defer {
        relay.stop.store(true, .release);
        relay_th.join();
    }
    var got_body: [4096]u8 = undefined;
    var net: h3_test_client.Net = .{ .probes = false };
    const got = try h3_test_client.fetchOver(relay.port, "/a", &got_body, &net);
    try std.testing.expectEqualSlices(u8, &LossCase.body, got.body);
    try std.testing.expectEqual(@as(u32, 4), relay.dropped);
}
