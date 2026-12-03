const std = @import("std");
const posix = std.posix;
const conn = @import("conn.zig");
const server = @import("server.zig");

const large_static_asset = [_]u8{'A'} ** 65536;

fn testHandler(req: *const conn.Request, resp: *conn.Response) void {
    if (std.mem.eql(u8, req.target, "/large-asset")) {
        resp.setHeader("content-type", "application/octet-stream") catch {};
        resp.body = &large_static_asset;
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
    th.join();
}

test "Wave 2: arbitrary status codes (418, 299) and Server.listen synchronous validation" {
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

test "Wave 4: live-socket large POST body (>16 KiB read_cap up to 1 MiB) streams into worker stream_buf" {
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

test "Wave 8: vectored writev streams 64 KiB response body (>16 KiB write_cap) zero-copy" {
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
    try std.testing.expect(std.mem.indexOf(u8, full, "content-length: 65536\r\n") != null);
    const hdr_end = std.mem.indexOf(u8, full, "\r\n\r\n").? + 4;
    try std.testing.expectEqual(@as(usize, 65536), full.len - hdr_end);
}

test "Wave 9: extended HTTP methods (PUT/DELETE/OPTIONS/PATCH), IMF-fixdate Date header, and chunked response encoding" {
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
    try std.testing.expect(std.mem.indexOf(u8, r_chunk.written, "transfer-encoding: chunked\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_chunk.written, "content-length:") == null);
    try std.testing.expect(std.mem.indexOf(u8, r_chunk.written, "date: ") != null);
    try std.testing.expect(std.mem.endsWith(u8, r_chunk.written, "\r\n\r\n5\r\nHello\r\n2\r\n, \r\n8\r\nChunked!\r\n0\r\n\r\n"));
}

test "Wave 10: HTTP/2 connection preface is rejected cleanly without response and isolated transport boundary passes" {
    var out: [4096]u8 = undefined;
    const transport = @import("transport.zig");

    const h2_res = drive(transport.h2_connection_preface, .{}, &out);
    try std.testing.expect(!h2_res.keep_open);
    try std.testing.expectEqual(@as(usize, 0), h2_res.written.len);

    // contracts/framing.md §Header block: first Host satisfies FR-011, and whitespace in Host is rejected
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
    try std.testing.expect(std.mem.indexOf(u8, r_bad_mf.written, "Hello, World!") == null);

    // Three well-formed pipelined requests with distinct targets answered in order
    const three_pipe =
        "GET /plaintext HTTP/1.1\r\nHost: a\r\n\r\n" ++
        "GET /document HTTP/1.1\r\nHost: a\r\n\r\n" ++
        "POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\n\r\nping";
    const r_three = drive(three_pipe, .{}, &out);
    try std.testing.expect(r_three.keep_open);
    try std.testing.expectEqual(@as(usize, 0), r_three.remain);
    const idx1 = std.mem.indexOf(u8, r_three.written, "Hello, World!").?;
    const idx2 = std.mem.indexOf(u8, r_three.written, "{\"message\":\"Hello, World!\"}").?;
    const idx3 = std.mem.indexOf(u8, r_three.written, "ping").?;
    try std.testing.expect(idx1 < idx2 and idx2 < idx3);
}





