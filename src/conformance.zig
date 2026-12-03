const std = @import("std");
const posix = std.posix;
const conn = @import("conn.zig");
const server = @import("server.zig");

fn testHandler(req: *const conn.Request, resp: *conn.Response) void {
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
    );

    return .{
        .written = out_buf[0..wlen],
        .keep_open = step.keep_open,
        .remain = rlen,
    };
}

test "US1: single and reused-connection plaintext, HEAD, and Connection: close" {
    var out: [4096]u8 = undefined;

    // Two keep-alive requests in sequence
    const two_reqs =
        "GET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "GET /document HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const res1 = drive(two_reqs, .{}, &out);
    try std.testing.expect(res1.keep_open);
    try std.testing.expectEqual(@as(usize, 0), res1.remain);
    try std.testing.expect(std.mem.indexOf(u8, res1.written, "Hello, World!") != null);
    try std.testing.expect(std.mem.indexOf(u8, res1.written, "{\"message\":\"Hello, World!\"}") != null);

    // HEAD omits body bytes but keeps Content-Length: 13
    const head_req = "HEAD /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const res_head = drive(head_req, .{}, &out);
    try std.testing.expect(res_head.keep_open);
    try std.testing.expect(std.mem.indexOf(u8, res_head.written, "content-length: 13\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, res_head.written, "\r\n\r\n"));

    // Connection: close closes after answering the first request and ignores trailing bytes
    const close_req =
        "GET /plaintext HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n" ++
        "GET /document HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const res_close = drive(close_req, .{}, &out);
    try std.testing.expect(!res_close.keep_open);
    try std.testing.expectEqual(@as(usize, 0), res_close.remain);
    try std.testing.expect(std.mem.indexOf(u8, res_close.written, "{\"message\"") == null);
}

test "US2 & SC-007: malformed/smuggled requests are rejected and never parse leftover bytes" {
    var out: [4096]u8 = undefined;

    // Disagreeing Content-Length followed by a smuggled GET
    const smuggled_cl =
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\nContent-Length: 99\r\n\r\n" ++
        "GET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const r1 = drive(smuggled_cl, .{}, &out);
    try std.testing.expect(!r1.keep_open);
    try std.testing.expectEqual(@as(usize, 0), r1.remain);
    try std.testing.expect(std.mem.startsWith(u8, r1.written, "HTTP/1.1 400"));
    try std.testing.expect(std.mem.indexOf(u8, r1.written, "Hello, World!") == null);

    // Content-Length + Transfer-Encoding together followed by smuggled GET
    const smuggled_te =
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "GET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const r2 = drive(smuggled_te, .{}, &out);
    try std.testing.expect(!r2.keep_open);
    try std.testing.expectEqual(@as(usize, 0), r2.remain);
    try std.testing.expect(std.mem.startsWith(u8, r2.written, "HTTP/1.1 400"));
    try std.testing.expect(std.mem.indexOf(u8, r2.written, "Hello, World!") == null);

    // Invalid chunk framing followed by smuggled GET
    const bad_chunk =
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "ZZ\r\nGET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const r3 = drive(bad_chunk, .{}, &out);
    try std.testing.expect(!r3.keep_open);
    try std.testing.expectEqual(@as(usize, 0), r3.remain);
    try std.testing.expect(std.mem.startsWith(u8, r3.written, "HTTP/1.1 400"));
    try std.testing.expect(std.mem.indexOf(u8, r3.written, "Hello, World!") == null);

    // Good request followed by bad request keeps first 200 intact and rejects second
    const good_then_bad =
        "GET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "GET /plaintext HTTP/1.1\r\nNoHostHeader: 1\r\n\r\n";
    const r4 = drive(good_then_bad, .{}, &out);
    try std.testing.expect(!r4.keep_open);
    try std.testing.expect(std.mem.indexOf(u8, r4.written, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, r4.written, "HTTP/1.1 400 Bad Request") != null);
}

test "US3 & Edge cases: exact header/body limits, Expect: 100-continue, HTTP/1.0, 405" {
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
    try std.testing.expect(std.mem.indexOf(u8, ok_405.written, "Hello, World!") != null);
}

fn runTestServer(srv: *server.Server) void {
    srv.run() catch {};
}

test "FR-014: incomplete request is closed after idle_timeout_ms without sending a response" {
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
    const wake_rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    if (posix.errno(wake_rc) == .SUCCESS) {
        const wfd: posix.fd_t = @intCast(wake_rc);
        _ = posix.system.connect(wfd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
        _ = posix.system.close(wfd);
    }
    th.join();
}
