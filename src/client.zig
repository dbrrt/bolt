const std = @import("std");
const posix = std.posix;

const parse = @import("parse.zig");
const conn = @import("conn.zig");
const h2 = @import("h2.zig");
const hpack = @import("hpack.zig");
const tls = @import("tls.zig");
const quic = @import("quic.zig");
const quic_tls = @import("quic_tls.zig");
const h3_test_client = @import("h3_test_client.zig");

pub const Protocol = enum {
    http1,
    h2c,
    https,
    http3,
};

pub const Error = error{
    UnsupportedProtocol,
    BadAddress,
    Connect,
    Write,
    Read,
    Protocol,
    HeadersTooLarge,
    BodyTooLarge,
    NoSpace,
    Crypto,
};

/// Certificate the HTTPS client requires. Empty fails before connect.
pub const Tls = struct {
    cert_pem: []const u8 = "",
};

/// One request. Header and body slices stay valid until `fetch` returns.
pub const Call = struct {
    protocol: Protocol = .http1,
    host: []const u8,
    port: u16,
    method: conn.Method = .GET,
    target: []const u8 = "/",
    headers: []const parse.Header = &.{},
    body: []const u8 = "",
    tls: Tls = .{},
    /// HTTPS only. The handshake offers this protocol and no other.
    alpn: tls.Alpn = .http1,
};

/// Caller-owned storage. Response header names and values alias `wire`.
/// `body` is copied into `body`.
pub const Buffers = struct {
    wire: []u8,
    headers: []parse.Header,
    body: []u8,
};

pub const Result = struct {
    status: u16,
    headers: []const parse.Header,
    body: []const u8,

    pub fn header(self: *const Result, name: []const u8) ?[]const u8 {
        for (self.headers) |h| {
            if (h.name.len == name.len and std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }
};

/// HTTP/1.1, HTTP/2, and HTTPS client. One request per `fetch`. No redirects, cookies, or pool.
pub const Client = struct {
    pub fn fetch(_: *const Client, call: Call, bufs: Buffers) Error!Result {
        if (call.host.len == 0 or call.target.len == 0 or call.target[0] != '/') return error.Protocol;
        if (call.headers.len > 32) return error.HeadersTooLarge;
        if (bufs.wire.len < 16 or bufs.body.len == 0) return error.NoSpace;

        var cert_der: [768]u8 = undefined;
        var cert_len: usize = 0;
        if (call.protocol == .https or call.protocol == .http3) {
            if (call.tls.cert_pem.len == 0) return error.Crypto;
            cert_len = quic_tls.certDer(call.tls.cert_pem, &cert_der) catch return error.Crypto;
        }

        if (call.protocol == .http3) {
            const authority = call.host;
            const got = h3_test_client.fetchPublic(call.host, call.port, call.target, authority, bufs.body, cert_der[0..cert_len]) catch |err| switch (err) {
                error.NoSpace => return error.BodyTooLarge,
                error.Crypto => return error.Crypto,
                error.Timeout => return error.Read,
                else => return error.Protocol,
            };
            return .{
                .status = got.status,
                .headers = bufs.headers[0..0],
                .body = got.body,
            };
        }

        const fd = try connectHost(call.host, call.port);
        defer _ = posix.system.close(fd);

        var session: tls.Session = undefined;
        var stream: Stream = .{ .fd = fd };
        if (call.protocol == .https) {
            var seed: [32]u8 = undefined;
            var rnd: [32]u8 = undefined;
            quic.randomBytes(&seed);
            quic.randomBytes(&rnd);
            session = tls.Session.initClient(seed, rnd, call.alpn) catch return error.Crypto;
            session.expect_der = cert_der[0..cert_len];
            try handshake(&stream, &session);
            stream.session = &session;
        }

        if (call.protocol == .h2c or (call.protocol == .https and call.alpn == .h2)) {
            return fetchH2c(&stream, call, bufs);
        }

        var req_buf: [16 * 1024]u8 = undefined;
        const req_len = try writeCall(&req_buf, call);
        try stream.writeAll(req_buf[0..req_len]);
        if (call.body.len > 0) try stream.writeAll(call.body);

        return readResult(&stream, call.method, bufs);
    }
};

const Stream = struct {
    fd: posix.fd_t,
    session: ?*tls.Session = null,
    plain: [8192]u8 = undefined,
    plain_len: usize = 0,
    plain_off: usize = 0,

    fn writeAll(self: *Stream, bytes: []const u8) Error!void {
        if (self.session) |session| {
            var sealed: [16 * 1024 + 128]u8 = undefined;
            var off: usize = 0;
            while (off < bytes.len) {
                const chunk = @min(bytes.len - off, 16 * 1024);
                const n = session.seal(bytes[off..][0..chunk], &sealed) catch return error.Crypto;
                try writeAllFd(self.fd, sealed[0..n]);
                off += chunk;
            }
            return;
        }
        try writeAllFd(self.fd, bytes);
    }

    fn readSome(self: *Stream, dst: []u8) Error!usize {
        if (self.session) |session| {
            if (self.plain_off < self.plain_len) {
                const n = @min(dst.len, self.plain_len - self.plain_off);
                @memcpy(dst[0..n], self.plain[self.plain_off..][0..n]);
                self.plain_off += n;
                if (self.plain_off == self.plain_len) {
                    self.plain_off = 0;
                    self.plain_len = 0;
                }
                return n;
            }
            var rec: [8192]u8 = undefined;
            const got = try readFd(self.fd, &rec);
            if (got == 0) return 0;
            var flight: [256]u8 = undefined;
            const pushed = session.push(rec[0..got], &flight, &self.plain) catch return error.Crypto;
            if (pushed.written > 0) try writeAllFd(self.fd, flight[0..pushed.written]);
            self.plain_len = pushed.plain_len;
            self.plain_off = 0;
            if (self.plain_len == 0) return self.readSome(dst);
            return self.readSome(dst);
        }
        return readFd(self.fd, dst);
    }
};

fn handshake(stream: *Stream, session: *tls.Session) Error!void {
    var hello: [512]u8 = undefined;
    const hn = session.clientHello(&hello) catch return error.Crypto;
    try writeAllFd(stream.fd, hello[0..hn]);
    var plain: [64]u8 = undefined;
    while (!session.ready) {
        var rec: [8192]u8 = undefined;
        const got = try readFd(stream.fd, &rec);
        if (got == 0) return error.Crypto;
        var flight: [4096]u8 = undefined;
        const pushed = session.push(rec[0..got], &flight, &plain) catch return error.Crypto;
        if (pushed.written > 0) try writeAllFd(stream.fd, flight[0..pushed.written]);
    }
}

fn readFd(fd: posix.fd_t, dst: []u8) Error!usize {
    while (true) {
        const rrc = posix.system.read(fd, dst.ptr, dst.len);
        switch (posix.errno(rrc)) {
            .SUCCESS => return @intCast(rrc),
            .INTR => continue,
            else => return error.Read,
        }
    }
}

fn connectHost(host: []const u8, port: u16) Error!posix.fd_t {
    const ip4 = std.Io.net.Ip4Address.parse(host, port) catch return error.BadAddress;
    const addr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, ip4.port),
        .addr = @bitCast(ip4.bytes),
    };

    const rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    if (posix.errno(rc) != .SUCCESS) return error.Connect;
    const fd: posix.fd_t = @intCast(rc);
    _ = posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
    const one: c_int = 1;
    posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.NODELAY, std.mem.asBytes(&one)) catch {};
    if (@hasDecl(posix.SO, "NOSIGPIPE")) {
        posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, std.mem.asBytes(&one)) catch {};
    }
    if (posix.errno(posix.system.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in))) != .SUCCESS) {
        _ = posix.system.close(fd);
        return error.Connect;
    }
    return fd;
}

fn writeCall(dst: []u8, call: Call) Error!usize {
    var n: usize = 0;
    n += try put(dst[n..], methodName(call.method));
    n += try put(dst[n..], " ");
    n += try put(dst[n..], call.target);
    n += try put(dst[n..], " HTTP/1.1\r\nHost: ");
    n += try put(dst[n..], call.host);
    if (call.port != 80) {
        n += try put(dst[n..], ":");
        n += try putPort(dst[n..], call.port);
    }
    n += try put(dst[n..], "\r\nConnection: close\r\n");
    if (call.body.len > 0 or call.method == .POST) {
        n += try put(dst[n..], "Content-Length: ");
        n += try putPort(dst[n..], call.body.len);
        n += try put(dst[n..], "\r\n");
    }
    for (call.headers) |h| {
        if (h.name.len == 0) return error.Protocol;
        n += try put(dst[n..], h.name);
        n += try put(dst[n..], ": ");
        n += try put(dst[n..], h.value);
        n += try put(dst[n..], "\r\n");
    }
    n += try put(dst[n..], "\r\n");
    return n;
}

fn methodName(method: conn.Method) []const u8 {
    return switch (method) {
        .GET => "GET",
        .HEAD => "HEAD",
        .POST => "POST",
        .PUT => "PUT",
        .DELETE => "DELETE",
        .OPTIONS => "OPTIONS",
        .PATCH => "PATCH",
    };
}

fn put(dst: []u8, src: []const u8) Error!usize {
    if (src.len > dst.len) return error.NoSpace;
    @memcpy(dst[0..src.len], src);
    return src.len;
}

fn putPort(dst: []u8, value: usize) Error!usize {
    var tmp: [20]u8 = undefined;
    var n = tmp.len;
    var rest = value;
    if (rest == 0) {
        return put(dst, "0");
    }
    while (rest > 0) {
        n -= 1;
        tmp[n] = @intCast('0' + (rest % 10));
        rest /= 10;
    }
    return put(dst, tmp[n..]);
}

fn writeAllFd(fd: posix.fd_t, bytes: []const u8) Error!void {
    var off: usize = 0;
    while (off < bytes.len) {
        const wrc = posix.system.write(fd, bytes[off..].ptr, bytes.len - off);
        switch (posix.errno(wrc)) {
            .SUCCESS => {
                const wrote: usize = @intCast(wrc);
                if (wrote == 0) return error.Write;
                off += wrote;
            },
            .INTR => continue,
            else => return error.Write,
        }
    }
}

fn readResult(stream: *Stream, method: conn.Method, bufs: Buffers) Error!Result {
    var n: usize = 0;
    while (true) {
        if (try tryFinish(method, bufs, n, false)) |done| return done;
        if (n == bufs.wire.len) return error.NoSpace;
        const got = try stream.readSome(bufs.wire[n..]);
        if (got == 0) {
            if (try tryFinish(method, bufs, n, true)) |done| return done;
            return error.Protocol;
        }
        n += got;
    }
}

const Head = struct {
    status: u16,
    header_end: usize,
    headers_len: usize,
    content_length: ?usize,
    chunked: bool,
    no_body: bool,
};

fn tryFinish(method: conn.Method, bufs: Buffers, n: usize, eof: bool) Error!?Result {
    const head = parseResponseHead(bufs.wire[0..n], bufs.headers) catch |err| switch (err) {
        error.Incomplete => return null,
        error.HeadersTooLarge => return error.HeadersTooLarge,
        error.Protocol => return error.Protocol,
    };
    const body_at = head.header_end;
    const rest = bufs.wire[body_at..n];

    if (head.no_body or method == .HEAD) {
        return .{
            .status = head.status,
            .headers = bufs.headers[0..head.headers_len],
            .body = bufs.body[0..0],
        };
    }

    if (head.chunked) {
        switch (parse.decodeChunked(rest, bufs.body, bufs.body.len)) {
            .incomplete => {
                if (eof) return error.Protocol;
                return null;
            },
            .reject => return error.Protocol,
            .complete => |c| {
                if (c.decoded_len > bufs.body.len) return error.BodyTooLarge;
                return .{
                    .status = head.status,
                    .headers = bufs.headers[0..head.headers_len],
                    .body = bufs.body[0..c.decoded_len],
                };
            },
        }
    }

    if (head.content_length) |want| {
        if (want > bufs.body.len) return error.BodyTooLarge;
        if (rest.len < want) {
            if (eof) return error.Protocol;
            return null;
        }
        @memcpy(bufs.body[0..want], rest[0..want]);
        return .{
            .status = head.status,
            .headers = bufs.headers[0..head.headers_len],
            .body = bufs.body[0..want],
        };
    }

    if (!eof) {
        if (rest.len > bufs.body.len) return error.BodyTooLarge;
        return null;
    }
    if (rest.len > bufs.body.len) return error.BodyTooLarge;
    @memcpy(bufs.body[0..rest.len], rest);
    return .{
        .status = head.status,
        .headers = bufs.headers[0..head.headers_len],
        .body = bufs.body[0..rest.len],
    };
}

const HeadError = error{ Incomplete, HeadersTooLarge, Protocol };

fn parseResponseHead(buf: []const u8, store: []parse.Header) HeadError!Head {
    const header_end = parse.findHeaderEnd(buf) orelse return error.Incomplete;
    const head = buf[0..header_end];
    const line_end = std.mem.find(u8, head, "\r\n") orelse return error.Protocol;
    const status_line = head[0..line_end];
    if (status_line.len < 12) return error.Protocol;
    if (!std.mem.startsWith(u8, status_line, "HTTP/1.1 ") and !std.mem.startsWith(u8, status_line, "HTTP/1.0 ")) {
        return error.Protocol;
    }
    const status = std.fmt.parseInt(u16, status_line[9..12], 10) catch return error.Protocol;
    if (status < 100 or status > 599) return error.Protocol;
    if (status_line.len > 12 and status_line[12] != ' ') return error.Protocol;

    var headers_len: usize = 0;
    var content_length: ?usize = null;
    var chunked = false;
    var saw_te = false;
    var rest = head[line_end + 2 ..];
    while (rest.len > 0) {
        const next = std.mem.find(u8, rest, "\r\n") orelse rest.len;
        const line = rest[0..next];
        rest = if (next + 2 <= rest.len) rest[next + 2 ..] else rest[rest.len..];
        if (line.len == 0) break;
        const colon = std.mem.findScalar(u8, line, ':') orelse return error.Protocol;
        if (colon == 0) return error.Protocol;
        const name = line[0..colon];
        var value = line[colon + 1 ..];
        if (value.len > 0 and (value[0] == ' ' or value[0] == '\t')) value = value[1..];
        if (headers_len >= store.len) return error.HeadersTooLarge;
        store[headers_len] = .{ .name = name, .value = value };
        headers_len += 1;
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            if (content_length != null) return error.Protocol;
            content_length = std.fmt.parseInt(usize, std.mem.trim(u8, value, " \t"), 10) catch return error.Protocol;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            saw_te = true;
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, " \t"), "chunked")) chunked = true else return error.Protocol;
        }
    }
    if (saw_te and content_length != null) return error.Protocol;

    const no_body = status < 200 or status == 204 or status == 304;
    return .{
        .status = status,
        .header_end = header_end + 4,
        .headers_len = headers_len,
        .content_length = content_length,
        .chunked = chunked,
        .no_body = no_body,
    };
}

fn fetchH2c(stream: *Stream, call: Call, bufs: Buffers) Error!Result {
    var open_buf: [16 * 1024]u8 = undefined;
    var op: usize = 0;
    if (h2.preface.len > open_buf.len) return error.NoSpace;
    @memcpy(open_buf[0..h2.preface.len], h2.preface);
    op = h2.preface.len;
    h2.appendFrame(&open_buf, &op, .settings, 0, 0, &.{});

    var block: [8192]u8 = undefined;
    const bn = try encodeH2Call(&block, call);
    const end_headers: u8 = 0x4;
    const end_stream: u8 = 0x1;
    const headers_flags: u8 = if (call.body.len == 0) end_headers | end_stream else end_headers;
    if (op + 9 + bn > open_buf.len) return error.NoSpace;
    h2.appendFrame(&open_buf, &op, .headers, headers_flags, 1, block[0..bn]);
    try stream.writeAll(open_buf[0..op]);
    if (call.body.len > 0) {
        var data_buf: [16 * 1024]u8 = undefined;
        var off: usize = 0;
        while (off < call.body.len) {
            const chunk = @min(call.body.len - off, 16 * 1024 - 9);
            var n: usize = 0;
            const last = off + chunk == call.body.len;
            h2.appendFrame(&data_buf, &n, .data, if (last) end_stream else 0, 1, call.body[off..][0..chunk]);
            try stream.writeAll(data_buf[0..n]);
            off += chunk;
        }
    }

    var header_block: [8192]u8 = undefined;
    var header_len: usize = 0;
    var body_len: usize = 0;
    var saw_headers = false;
    var ended = false;
    var n: usize = 0;
    var cursor: usize = 0;

    while (!ended) {
        if (h2.nextFrame(bufs.wire[0..n], &cursor)) |fr| {
            switch (fr.kind) {
                .settings => {
                    if ((fr.flags & 0x1) == 0) {
                        var ack: [9]u8 = undefined;
                        var an: usize = 0;
                        h2.appendFrame(&ack, &an, .settings, 0x1, 0, &.{});
                        try stream.writeAll(ack[0..an]);
                    }
                },
                .ping => {
                    if ((fr.flags & 0x1) == 0) {
                        if (fr.payload.len != 8) return error.Protocol;
                        var pong: [17]u8 = undefined;
                        var pn: usize = 0;
                        h2.appendFrame(&pong, &pn, .ping, 0x1, 0, fr.payload);
                        try stream.writeAll(pong[0..pn]);
                    }
                },
                .window_update, .priority => {},
                .headers, .continuation => {
                    if (fr.stream_id != 1) return error.Protocol;
                    if (header_len + fr.payload.len > header_block.len) return error.HeadersTooLarge;
                    @memcpy(header_block[header_len..][0..fr.payload.len], fr.payload);
                    header_len += fr.payload.len;
                    if ((fr.flags & end_headers) != 0) saw_headers = true;
                    if ((fr.flags & end_stream) != 0) ended = true;
                },
                .data => {
                    if (fr.stream_id != 1) return error.Protocol;
                    if (call.method == .HEAD) {
                        if ((fr.flags & end_stream) != 0) ended = true;
                        continue;
                    }
                    if (body_len + fr.payload.len > bufs.body.len) return error.BodyTooLarge;
                    @memcpy(bufs.body[body_len..][0..fr.payload.len], fr.payload);
                    body_len += fr.payload.len;
                    if (fr.payload.len > 0) {
                        var win: [4]u8 = undefined;
                        std.mem.writeInt(u32, &win, @intCast(fr.payload.len), .big);
                        var wu: [13]u8 = undefined;
                        var wn: usize = 0;
                        h2.appendFrame(&wu, &wn, .window_update, 0, 0, &win);
                        try stream.writeAll(wu[0..wn]);
                        wn = 0;
                        h2.appendFrame(&wu, &wn, .window_update, 0, 1, &win);
                        try stream.writeAll(wu[0..wn]);
                    }
                    if ((fr.flags & end_stream) != 0) ended = true;
                },
                .rst_stream, .goaway, .push_promise => return error.Protocol,
                else => return error.Protocol,
            }
            continue;
        }
        if (cursor > 0) {
            const remain = n - cursor;
            if (remain > 0) std.mem.copyForwards(u8, bufs.wire[0..remain], bufs.wire[cursor..n]);
            n = remain;
            cursor = 0;
        }
        if (n == bufs.wire.len) return error.NoSpace;
        const got = try stream.readSome(bufs.wire[n..]);
        if (got == 0) return error.Protocol;
        n += got;
    }
    if (!saw_headers) return error.Protocol;

    var table: hpack.DynamicTable = .{};
    var decoded: [64]hpack.Header = undefined;
    const decoded_n = hpack.decode(&table, header_block[0..header_len], &decoded, bufs.wire) catch return error.Protocol;
    var status: ?u16 = null;
    var headers_len: usize = 0;
    var arena_off: usize = decoded_n.arena_used;
    for (decoded[0..decoded_n.headers]) |h| {
        if (std.mem.eql(u8, h.name, ":status")) {
            status = std.fmt.parseInt(u16, h.value, 10) catch return error.Protocol;
            continue;
        }
        if (h.name.len > 0 and h.name[0] == ':') continue;
        if (headers_len >= bufs.headers.len) return error.HeadersTooLarge;
        if (arena_off + h.name.len + h.value.len > bufs.wire.len) return error.NoSpace;
        const name_at = arena_off;
        @memcpy(bufs.wire[name_at..][0..h.name.len], h.name);
        arena_off += h.name.len;
        const value_at = arena_off;
        @memcpy(bufs.wire[value_at..][0..h.value.len], h.value);
        arena_off += h.value.len;
        bufs.headers[headers_len] = .{
            .name = bufs.wire[name_at..][0..h.name.len],
            .value = bufs.wire[value_at..][0..h.value.len],
        };
        headers_len += 1;
    }
    const code = status orelse return error.Protocol;
    if (code < 100 or code > 599) return error.Protocol;
    return .{
        .status = code,
        .headers = bufs.headers[0..headers_len],
        .body = if (call.method == .HEAD) bufs.body[0..0] else bufs.body[0..body_len],
    };
}

fn encodeH2Call(dst: []u8, call: Call) Error!usize {
    var n: usize = 0;
    const method = methodName(call.method);
    if (std.mem.eql(u8, method, "GET")) {
        if (n >= dst.len) return error.NoSpace;
        n += hpack.writeIndexed(dst[n..], 2);
    } else if (std.mem.eql(u8, method, "POST")) {
        if (n >= dst.len) return error.NoSpace;
        n += hpack.writeIndexed(dst[n..], 3);
    } else {
        n += hpack.writeLiteral(dst[n..], 2, "", method);
    }
    n += hpack.writeIndexed(dst[n..], 6);
    n += hpack.writeLiteral(dst[n..], 4, "", call.target);
    var authority_buf: [280]u8 = undefined;
    const authority = try writeAuthority(&authority_buf, call.host, call.port);
    n += hpack.writeLiteral(dst[n..], 1, "", authority);
    for (call.headers) |h| {
        n += hpack.writeLiteral(dst[n..], null, h.name, h.value);
    }
    if (n > dst.len) return error.NoSpace;
    return n;
}

fn writeAuthority(dst: []u8, host: []const u8, port: u16) Error![]const u8 {
    var n = try put(dst, host);
    if (port != 80) {
        n += try put(dst[n..], ":");
        n += try putPort(dst[n..], port);
    }
    return dst[0..n];
}

fn testHandler(req: *const conn.Request, resp: *conn.Response) void {
    if (std.mem.eql(u8, req.target, "/plaintext")) {
        resp.body = conn.plaintext_body;
        return;
    }
    if (req.method == .POST and std.mem.eql(u8, req.target, "/echo")) {
        resp.body = req.body;
        return;
    }
    if (req.method == .PUT and std.mem.eql(u8, req.target, "/item")) {
        resp.body = req.header("x-token") orelse "";
        return;
    }
    resp.status = 404;
    resp.body = "not found\n";
}

fn runServer(srv: *@import("server.zig").Server) void {
    srv.run() catch {};
}

fn boundPort(srv: *const @import("server.zig").Server) !u16 {
    var addr: posix.sockaddr.in = undefined;
    var len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
    if (posix.errno(posix.system.getsockname(srv.bound_lfd, @ptrCast(&addr), &len)) != .SUCCESS) {
        return error.Socket;
    }
    return std.mem.bigToNative(u16, addr.port);
}

test "https without a certificate and http3 fail before connect" {
    const client: Client = .{};
    var wire: [256]u8 = undefined;
    var headers: [8]parse.Header = undefined;
    var body: [32]u8 = undefined;
    const bufs: Buffers = .{ .wire = &wire, .headers = &headers, .body = &body };
    try std.testing.expectError(error.Crypto, client.fetch(.{
        .protocol = .https,
        .host = "127.0.0.1",
        .port = 1,
        .target = "/plaintext",
    }, bufs));
    try std.testing.expectError(error.Crypto, client.fetch(.{
        .protocol = .http3,
        .host = "127.0.0.1",
        .port = 1,
        .target = "/plaintext",
    }, bufs));
}

test "HTTP/1.1 client GET POST 404 and short body buffer" {
    const server = @import("server.zig");
    var srv = server.Server.init("127.0.0.1", 0, testHandler, .{ .workers = 1 });
    try srv.listen();
    const th = try std.Thread.spawn(.{}, runServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }
    const port = try boundPort(&srv);

    const client: Client = .{};
    var wire: [2048]u8 = undefined;
    var headers: [16]parse.Header = undefined;
    var body: [64]u8 = undefined;
    const bufs: Buffers = .{ .wire = &wire, .headers = &headers, .body = &body };

    const got = try client.fetch(.{
        .host = "127.0.0.1",
        .port = port,
        .target = "/plaintext",
    }, bufs);
    try std.testing.expectEqual(@as(u16, 200), got.status);
    try std.testing.expectEqualStrings(conn.plaintext_body, got.body);

    const posted = try client.fetch(.{
        .host = "127.0.0.1",
        .port = port,
        .method = .POST,
        .target = "/echo",
        .body = "ping",
    }, bufs);
    try std.testing.expectEqual(@as(u16, 200), posted.status);
    try std.testing.expectEqualStrings("ping", posted.body);

    const missing = try client.fetch(.{
        .host = "127.0.0.1",
        .port = port,
        .target = "/missing",
    }, bufs);
    try std.testing.expectEqual(@as(u16, 404), missing.status);
    try std.testing.expectEqualStrings("not found\n", missing.body);

    var tiny: [4]u8 = undefined;
    try std.testing.expectError(error.BodyTooLarge, client.fetch(.{
        .host = "127.0.0.1",
        .port = port,
        .target = "/plaintext",
    }, .{ .wire = &wire, .headers = &headers, .body = &tiny }));
}

test "HTTP/2 client GET plaintext and https still fails before connect" {
    const server = @import("server.zig");
    var srv = server.Server.init("127.0.0.1", 0, testHandler, .{ .workers = 1 });
    try srv.listen();
    const th = try std.Thread.spawn(.{}, runServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }
    const port = try boundPort(&srv);

    const client: Client = .{};
    var wire: [4096]u8 = undefined;
    var headers: [16]parse.Header = undefined;
    var body: [64]u8 = undefined;
    const bufs: Buffers = .{ .wire = &wire, .headers = &headers, .body = &body };

    const got = try client.fetch(.{
        .protocol = .h2c,
        .host = "127.0.0.1",
        .port = port,
        .target = "/plaintext",
    }, bufs);
    try std.testing.expectEqual(@as(u16, 200), got.status);
    try std.testing.expectEqualStrings(conn.plaintext_body, got.body);

    try std.testing.expectError(error.Crypto, client.fetch(.{
        .protocol = .https,
        .host = "127.0.0.1",
        .port = port,
        .target = "/plaintext",
    }, bufs));
}

fn otherCertPem(dst: []u8) ![]const u8 {
    const fixture = @import("h3_fixture.zig");
    var der: [768]u8 = undefined;
    const n = try quic_tls.certDer(fixture.cert_pem, &der);
    der[n - 1] ^= 0x01;
    const prefix = "-----BEGIN CERTIFICATE-----\n";
    const suffix = "\n-----END CERTIFICATE-----\n";
    if (dst.len < prefix.len + suffix.len + ((n + 2) / 3) * 4) return error.NoSpace;
    @memcpy(dst[0..prefix.len], prefix);
    const enc = std.base64.standard.Encoder.encode(dst[prefix.len..], der[0..n]);
    const at = prefix.len + enc.len;
    @memcpy(dst[at..][0..suffix.len], suffix);
    return dst[0 .. at + suffix.len];
}

test "HTTPS client matches the certificate on HTTP/1.1 and HTTP/2" {
    const fixture = @import("h3_fixture.zig");
    const server = @import("server.zig");
    var srv = server.Server.init("127.0.0.1", 0, testHandler, .{
        .workers = 1,
        .tls = true,
        .tls_cert_pem = fixture.cert_pem,
        .tls_key_pem = fixture.key_pem,
    });
    try srv.listen();
    const th = try std.Thread.spawn(.{}, runServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }
    const port = try boundPort(&srv);

    const client: Client = .{};
    var wire: [4096]u8 = undefined;
    var headers: [16]parse.Header = undefined;
    var body: [64]u8 = undefined;
    const bufs: Buffers = .{ .wire = &wire, .headers = &headers, .body = &body };

    const http1 = try client.fetch(.{
        .protocol = .https,
        .host = "127.0.0.1",
        .port = port,
        .target = "/plaintext",
        .tls = .{ .cert_pem = fixture.cert_pem },
    }, bufs);
    try std.testing.expectEqual(@as(u16, 200), http1.status);
    try std.testing.expectEqualStrings(conn.plaintext_body, http1.body);

    const http2 = try client.fetch(.{
        .protocol = .https,
        .alpn = .h2,
        .host = "127.0.0.1",
        .port = port,
        .target = "/plaintext",
        .tls = .{ .cert_pem = fixture.cert_pem },
    }, bufs);
    try std.testing.expectEqual(@as(u16, 200), http2.status);
    try std.testing.expectEqualStrings(conn.plaintext_body, http2.body);

    var pem_buf: [2048]u8 = undefined;
    const bad_pem = try otherCertPem(&pem_buf);
    try std.testing.expectError(error.Crypto, client.fetch(.{
        .protocol = .https,
        .host = "127.0.0.1",
        .port = port,
        .target = "/plaintext",
        .tls = .{ .cert_pem = bad_pem },
    }, bufs));
}

test "HTTP/3 client GET plaintext, missing cert, and mismatched cert" {
    const fixture = @import("h3_fixture.zig");
    const server = @import("server.zig");
    var srv = server.Server.init("127.0.0.1", 0, testHandler, .{
        .workers = 1,
        .http3 = true,
        .http3_cert_pem = fixture.cert_pem,
        .http3_key_pem = fixture.key_pem,
    });
    try srv.listen();
    const th = try std.Thread.spawn(.{}, runServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }
    const port = try boundPort(&srv);

    const client: Client = .{};
    var wire: [4096]u8 = undefined;
    var headers: [16]parse.Header = undefined;
    var body: [64]u8 = undefined;
    const bufs: Buffers = .{ .wire = &wire, .headers = &headers, .body = &body };

    const got = try client.fetch(.{
        .protocol = .http3,
        .host = "127.0.0.1",
        .port = port,
        .target = "/plaintext",
        .tls = .{ .cert_pem = fixture.cert_pem },
    }, bufs);
    try std.testing.expectEqual(@as(u16, 200), got.status);
    try std.testing.expectEqualStrings(conn.plaintext_body, got.body);

    var pem_buf: [2048]u8 = undefined;
    const bad_pem = try otherCertPem(&pem_buf);
    try std.testing.expectError(error.Crypto, client.fetch(.{
        .protocol = .http3,
        .host = "127.0.0.1",
        .port = port,
        .target = "/plaintext",
        .tls = .{ .cert_pem = bad_pem },
    }, bufs));
}

test "client sends a custom header and an extended method" {
    const server = @import("server.zig");
    var srv = server.Server.init("127.0.0.1", 0, testHandler, .{
        .workers = 1,
        .allow_extended_methods = true,
    });
    try srv.listen();
    const th = try std.Thread.spawn(.{}, runServer, .{&srv});
    defer {
        srv.stop();
        th.join();
    }
    const port = try boundPort(&srv);

    const client: Client = .{};
    var wire: [2048]u8 = undefined;
    var headers: [16]parse.Header = undefined;
    var body: [64]u8 = undefined;
    const got = try client.fetch(.{
        .host = "127.0.0.1",
        .port = port,
        .method = .PUT,
        .target = "/item",
        .headers = &.{.{ .name = "x-token", .value = "abc" }},
    }, .{ .wire = &wire, .headers = &headers, .body = &body });
    try std.testing.expectEqual(@as(u16, 200), got.status);
    try std.testing.expectEqualStrings("abc", got.body);
}
