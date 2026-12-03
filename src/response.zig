const std = @import("std");
const parse = @import("parse.zig");

pub const max_extra_headers = 32;

pub const Response = struct {
    status: u16 = 200,
    headers_buf: [max_extra_headers]parse.Header = undefined,
    headers_len: usize = 0,
    body: []const u8 = "",
    close: bool = false,
    overflowed_headers: bool = false,
    scratch: []u8,

    pub fn setHeader(self: *Response, name: []const u8, value: []const u8) error{TooManyHeaders}!void {
        if (self.headers_len >= max_extra_headers) {
            self.overflowed_headers = true;
            return error.TooManyHeaders;
        }
        self.headers_buf[self.headers_len] = .{ .name = name, .value = value };
        self.headers_len += 1;
    }

    pub fn formatBody(self: *Response, comptime fmt: []const u8, args: anytype) []u8 {
        const out = std.fmt.bufPrint(self.scratch, fmt, args) catch unreachable;
        self.body = out;
        return out;
    }
};

pub const resp_100_continue = "HTTP/1.1 100 Continue\r\n\r\n";

pub const resp_400 =
    "HTTP/1.1 400 Bad Request\r\n" ++
    "content-length: 0\r\n" ++
    "connection: close\r\n\r\n";

pub const resp_405_keepalive =
    "HTTP/1.1 405 Method Not Allowed\r\n" ++
    "allow: GET, HEAD, POST\r\n" ++
    "content-length: 0\r\n\r\n";

pub const resp_405_close =
    "HTTP/1.1 405 Method Not Allowed\r\n" ++
    "allow: GET, HEAD, POST\r\n" ++
    "content-length: 0\r\n" ++
    "connection: close\r\n\r\n";

pub const resp_413 =
    "HTTP/1.1 413 Payload Too Large\r\n" ++
    "content-length: 0\r\n" ++
    "connection: close\r\n\r\n";

pub const resp_417 =
    "HTTP/1.1 417 Expectation Failed\r\n" ++
    "content-length: 0\r\n" ++
    "connection: close\r\n\r\n";

pub const resp_431 =
    "HTTP/1.1 431 Request Header Fields Too Large\r\n" ++
    "content-length: 0\r\n" ++
    "connection: close\r\n\r\n";

pub fn serializeResponse(
    dst: []u8,
    resp: *const Response,
    is_head_method: bool,
    keep_alive: bool,
) ?usize {
    const status_line = statusLineWire(resp.status);
    var pos: usize = 0;

    if (pos + status_line.len > dst.len) return null;
    @memcpy(dst[pos..][0..status_line.len], status_line);
    pos += status_line.len;

    for (resp.headers_buf[0..resp.headers_len]) |h| {
        const needed = h.name.len + 2 + h.value.len + 2;
        if (pos + needed > dst.len) return null;
        @memcpy(dst[pos..][0..h.name.len], h.name);
        pos += h.name.len;
        @memcpy(dst[pos..][0..2], ": ");
        pos += 2;
        @memcpy(dst[pos..][0..h.value.len], h.value);
        pos += h.value.len;
        @memcpy(dst[pos..][0..2], "\r\n");
        pos += 2;
    }

    const cl_prefix = "content-length: ";
    if (pos + cl_prefix.len + 24 > dst.len) return null;
    @memcpy(dst[pos..][0..cl_prefix.len], cl_prefix);
    pos += cl_prefix.len;
    pos += writeUsizeDecimal(dst[pos..], resp.body.len);

    if (!keep_alive or resp.close) {
        const conn_close = "\r\nconnection: close\r\n\r\n";
        if (pos + conn_close.len > dst.len) return null;
        @memcpy(dst[pos..][0..conn_close.len], conn_close);
        pos += conn_close.len;
    } else {
        if (pos + 4 > dst.len) return null;
        @memcpy(dst[pos..][0..4], "\r\n\r\n");
        pos += 4;
    }

    if (!is_head_method and resp.body.len > 0) {
        if (pos + resp.body.len > dst.len) return null;
        @memcpy(dst[pos..][0..resp.body.len], resp.body);
        pos += resp.body.len;
    }

    return pos;
}

pub inline fn writeUsizeDecimal(dst: []u8, value: usize) usize {
    if (value < 10) {
        dst[0] = @intCast('0' + value);
        return 1;
    }
    if (value < 100) {
        dst[0] = @intCast('0' + (value / 10));
        dst[1] = @intCast('0' + (value % 10));
        return 2;
    }
    if (value < 1000) {
        dst[0] = @intCast('0' + (value / 100));
        dst[1] = @intCast('0' + ((value / 10) % 10));
        dst[2] = @intCast('0' + (value % 10));
        return 3;
    }
    var tmp: [20]u8 = undefined;
    var v = value;
    var i: usize = 20;
    while (v > 0) {
        i -= 1;
        tmp[i] = @intCast('0' + (v % 10));
        v /= 10;
    }
    const len = 20 - i;
    @memcpy(dst[0..len], tmp[i..20]);
    return len;
}

inline fn statusLineWire(status: u16) []const u8 {
    return switch (status) {
        200 => "HTTP/1.1 200 OK\r\n",
        201 => "HTTP/1.1 201 Created\r\n",
        204 => "HTTP/1.1 204 No Content\r\n",
        400 => "HTTP/1.1 400 Bad Request\r\n",
        404 => "HTTP/1.1 404 Not Found\r\n",
        405 => "HTTP/1.1 405 Method Not Allowed\r\n",
        413 => "HTTP/1.1 413 Payload Too Large\r\n",
        417 => "HTTP/1.1 417 Expectation Failed\r\n",
        431 => "HTTP/1.1 431 Request Header Fields Too Large\r\n",
        500 => "HTTP/1.1 500 Internal Server Error\r\n",
        else => "HTTP/1.1 200 OK\r\n",
    };
}
