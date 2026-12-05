const std = @import("std");
const posix = std.posix;
const conn = @import("conn.zig");
const server = @import("server.zig");
const h2 = @import("h2.zig");
const hpack = @import("hpack.zig");
const transport = @import("transport.zig");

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

fn h2Serve(input: []const u8, limits: conn.Limits, handler: conn.Handler, out: []u8) !h2.ServeResult {
    const gpa = std.testing.allocator;
    const body = try gpa.alloc(u8, @max(limits.max_body_len, 64));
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

test "HTTP/2 US1: one retrieval, header mapping, stripped hop headers, second stream" {
    var built: [512]u8 = undefined;
    const n1 = h2Get(&built, "GET", "/plaintext", "ex.ample", &.{}, 1, true);
    var out: [4096]u8 = undefined;
    const one = try h2Serve(built[0..n1], .{}, h2Observe, &out);
    try std.testing.expect(one.keep_open);
    try std.testing.expectEqual(@as(usize, 1), one.handler_calls);
    try std.testing.expect(std.mem.indexOf(u8, one.written, "GET /plaintext host=ex.ample ver=http_2") != null);
    try std.testing.expect(std.mem.indexOf(u8, one.written, "connection") == null);
    try std.testing.expect(std.mem.indexOf(u8, one.written, "transfer-encoding") == null);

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
    const first = std.mem.indexOf(u8, two.written, "GET /one").?;
    const second = std.mem.indexOf(u8, two.written, "GET /two").?;
    try std.testing.expect(first < second);
}

test "HTTP/2 US3: illegal framing does not call the handler" {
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
    try std.testing.expect(std.mem.indexOf(u8, ping.written, "01234567") != null);

    pos = 0;
    @memcpy(req[0..h2.preface.len], h2.preface);
    pos = h2.preface.len;
    h2.appendFrame(&req, &pos, .settings, 0, 0, &.{});
    h2.appendFrame(&req, &pos, .push_promise, 0, 1, &.{ 0, 0, 0, 0 });
    const push = try h2Serve(req[0..pos], .{}, h2Observe, &out);
    try std.testing.expectEqual(@as(usize, 0), push.handler_calls);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.protocol), push.goaway_code.?);
}

test "HTTP/2 US4 and US5: multiplex, reset, body, HEAD, and limits" {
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
        const a = std.mem.indexOf(u8, got.written, "/one").?;
        const b = std.mem.indexOf(u8, got.written, "/two").?;
        const c = std.mem.indexOf(u8, got.written, "/three").?;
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
    try std.testing.expect(std.mem.indexOf(u8, cancelled.written, "/one") == null);
    try std.testing.expect(std.mem.indexOf(u8, cancelled.written, "/two") != null);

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
    try std.testing.expect(std.mem.indexOf(u8, echoed.written, "ping") != null);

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
    try std.testing.expect(std.mem.indexOf(u8, head.written, "Hello, World!") == null);

    var over: [256]u8 = undefined;
    var op: usize = 0;
    @memcpy(over[0..h2.preface.len], h2.preface);
    op = h2.preface.len;
    h2.appendFrame(&over, &op, .settings, 0, 0, &.{});
    const cl1 = [_]u8{0x0f, 0x0d, 0x01, '1'};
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
    try std.testing.expect(std.mem.indexOf(u8, exact_body.written, "a") != null);
}

test "HTTP/2 measurement report is not a speed claim" {
    var dst: [512]u8 = undefined;
    const rows = [_]h2.H2Row{
        .{ .workload = "h2-plaintext-keepalive", .rps = 10, .p50_ms = 1.5, .p99_ms = 4.25 },
        .{ .workload = "h2-plaintext-multiplex", .rps = 20, .p50_ms = 2, .p99_ms = 8 },
    };
    const text = h2.formatH2Measurement(&dst, "test-cpu", "zig build rank -- --protocol h2", &rows);
    try std.testing.expect(std.mem.indexOf(u8, text, "h2-plaintext-keepalive") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "h2-plaintext-multiplex") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "rps:") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "p50_ms:") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "p99_ms:") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "test-cpu") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "zig build rank -- --protocol h2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fastest") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "lead") == null);
    try std.testing.expectEqual(h2.FirstBytes.http1, h2.classifyFirstBytes("GET / HTTP/1.1\r\n"));
    try std.testing.expectEqual(h2.FirstBytes.need_more, h2.classifyFirstBytes("PRI * "));
    try std.testing.expectEqual(h2.FirstBytes.refuse, h2.classifyFirstBytes("PRI * X"));
    try std.testing.expectEqual(h2.FirstBytes.http2, h2.classifyFirstBytes(h2.preface));
    try std.testing.expectEqual(h2.FirstBytes.refuse, h2.classifyFirstBytes(&.{ 0x16, 0x03, 0x03 }));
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
    try std.testing.expect(std.mem.indexOf(u8, zero_stream.written, "/two") != null);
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
    try std.testing.expect(std.mem.indexOf(u8, gone.written, "/one") != null);
    try std.testing.expect(std.mem.indexOf(u8, gone.written, "/two") == null);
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
    try std.testing.expect(std.mem.indexOf(u8, method.written, "405") != null);
    try std.testing.expect(std.mem.indexOf(u8, method.written, "/two") != null);

    const put_n = h2Get(&req, "PUT", "/rest-item", "a", &.{}, 1, true);
    const put_off = try h2Serve(req[0..put_n], .{}, testHandler, &out);
    try std.testing.expectEqual(@as(usize, 0), put_off.handler_calls);
    const put_on = try h2Serve(req[0..put_n], .{ .allow_extended_methods = true }, testHandler, &out);
    try std.testing.expectEqual(@as(usize, 1), put_on.handler_calls);
    try std.testing.expect(std.mem.indexOf(u8, put_on.written, "method=PUT") != null);

    const close_n = h2Get(&req, "GET", "/close", "a", &.{}, 1, true);
    const closed = try h2Serve(req[0..close_n], .{}, h2CloseHandler, &out);
    try std.testing.expect(!closed.keep_open);
    try std.testing.expectEqual(@as(u32, 0), closed.goaway_code.?);
    try std.testing.expect(std.mem.indexOf(u8, closed.written, "bye") != null);

    const chunk_n = h2Get(&req, "GET", "/chunked-out", "a", &.{}, 1, true);
    const chunked = try h2Serve(req[0..chunk_n], .{}, testHandler, &out);
    try std.testing.expect(std.mem.indexOf(u8, chunked.written, "Hello, Chunked!") != null);
    try std.testing.expect(std.mem.indexOf(u8, chunked.written, "transfer-encoding") == null);

    const many_n = h2Get(&req, "GET", "/plaintext", "a", &.{}, 1, true);
    const many = try h2Serve(req[0..many_n], .{}, h2TooMany, &out);
    try std.testing.expect(!many.keep_open);
    try std.testing.expectEqual(@intFromEnum(h2.ErrorCode.internal), many.goaway_code.?);

    var expect_bytes: [32]u8 = undefined;
    const en = hpack.writeLiteral(&expect_bytes, null, "expect", "100-continue");
    const exp_n = h2Get(&req, "GET", "/plaintext", "a", expect_bytes[0..en], 1, true);
    const expected = try h2Serve(req[0..exp_n], .{}, h2ExpectWatch, &out);
    try std.testing.expectEqual(@as(usize, 1), expected.handler_calls);
    try std.testing.expect(std.mem.indexOf(u8, expected.written, "saw-expect") != null);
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
    try std.testing.expect(std.mem.indexOf(u8, trailed.written, "ping") != null);
    try std.testing.expect(std.mem.indexOf(u8, trailed.written, "saw-trailer") == null);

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
                if (needle.len > 0 and std.mem.indexOf(u8, buf[0..got], needle) != null) return got;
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
        try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "Hello, World!") != null);
    }

    var h2req: [256]u8 = undefined;
    const h2n = h2Get(&h2req, "GET", "/plaintext", "localhost", &.{}, 1, true);
    {
        const fd = try tcpConnect(port);
        defer _ = posix.system.close(fd);
        try writeAllFd(fd, h2req[0..h2n]);
        var buf: [2048]u8 = undefined;
        const n = try readFor(fd, &buf, "Hello, World!");
        try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "Hello, World!") != null);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "HTTP/1.1") == null);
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
        try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "Hello, World!") != null);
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
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "Hello, World!") != null);

    pos = 0;
    h2.appendFrame(&batch, &pos, .headers, h2_end_headers | h2_end_stream, 3, block[0..bn]);
    try writeAllFd(fd, batch[0..pos]);
    var buf2: [2048]u8 = undefined;
    const n2 = try readFor(fd, &buf2, "Hello, World!");
    try std.testing.expect(std.mem.indexOf(u8, buf2[0..n2], "Hello, World!") != null);
}





