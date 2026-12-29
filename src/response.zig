const std = @import("std");
const parse = @import("parse.zig");

pub const max_extra_headers = 32;
pub const max_grpc_messages = 32;
pub const max_stream_chunks = 8;

const ws_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const Response = struct {
    status: u16 = 200,
    headers_buf: [max_extra_headers]parse.Header = undefined,
    headers_len: usize = 0,
    body: []const u8 = "",
    close: bool = false,
    chunked: bool = false,
    overflowed_headers: bool = false,
    scratch: []u8 = "",
    /// `acceptWebSocket` switched this response to status 101.
    websocket: bool = false,
    /// `setStream` keeps the chunks separate. `chunked` is also set.
    streaming: bool = false,
    stream_chunks: [max_stream_chunks][]const u8 = undefined,
    stream_count: u8 = 0,
    /// `setGrpcMessages` built a framed response list.
    grpc_stream: bool = false,
    /// More than 32 messages, or the framed bytes do not fit. Trailer status 8.
    grpc_overflow: bool = false,
    grpc_framed: []const u8 = "",
    grpc_count: u8 = 0,
    /// Connection body buffer. The handler fills it; slices must not alias it.
    grpc_buf: []u8 = "",
    grpc_cap: usize = 0,
    trailers_buf: [8]parse.Header = undefined,
    trailers_len: usize = 0,
    hints: bool = false,
    hint_link: []const u8 = "",

    /// Sets every field except `headers_buf`, which stays uninitialised until `setHeader`.
    pub inline fn reset(self: *Response, scratch: []u8) void {
        self.status = 200;
        self.headers_len = 0;
        self.body = "";
        self.close = false;
        self.chunked = false;
        self.overflowed_headers = false;
        self.scratch = scratch;
        self.websocket = false;
        self.streaming = false;
        self.stream_count = 0;
        self.grpc_stream = false;
        self.grpc_overflow = false;
        self.grpc_framed = "";
        self.grpc_count = 0;
        self.grpc_buf = "";
        self.grpc_cap = 0;
        self.trailers_len = 0;
        self.hints = false;
        self.hint_link = "";
    }

    pub fn setTrailer(self: *Response, name: []const u8, value: []const u8) error{TooManyHeaders}!void {
        if (self.trailers_len >= self.trailers_buf.len) return error.TooManyHeaders;
        self.trailers_buf[self.trailers_len] = .{ .name = name, .value = value };
        self.trailers_len += 1;
    }

    pub fn earlyHints(self: *Response, link: []const u8) void {
        self.hints = true;
        self.hint_link = link;
    }

    pub fn sse(self: *Response, events: []const []const u8) error{ NoSpaceLeft, TooManyHeaders }!void {
        try self.setHeader("content-type", "text/event-stream");
        try self.setStream(events);
    }

    /// One `Range: bytes=` slice. No range leaves the body. Unsatisfiable sets 416.
    pub fn applyRange(self: *Response, range: ?[]const u8) void {
        const text = range orelse return;
        if (!std.mem.startsWith(u8, text, "bytes=")) return;
        const spec = text["bytes=".len..];
        if (std.mem.findScalar(u8, spec, ',') != null) return;
        const dash = std.mem.findScalar(u8, spec, '-') orelse return;
        const start = std.fmt.parseInt(usize, spec[0..dash], 10) catch return;
        const end = if (dash + 1 == spec.len) self.body.len -| 1 else std.fmt.parseInt(usize, spec[dash + 1 ..], 10) catch return;
        if (self.body.len == 0 or start >= self.body.len or end < start) {
            self.status = 416;
            self.body = "";
            return;
        }
        const last = @min(end, self.body.len - 1);
        self.status = 206;
        self.body = self.body[start .. last + 1];
    }

    pub fn setHeader(self: *Response, name: []const u8, value: []const u8) error{TooManyHeaders}!void {
        if (self.headers_len >= max_extra_headers) {
            self.overflowed_headers = true;
            return error.TooManyHeaders;
        }
        self.headers_buf[self.headers_len] = .{ .name = name, .value = value };
        self.headers_len += 1;
    }

    pub fn setDateHeader(self: *Response) error{TooManyHeaders}!void {
        return self.setHeader("date", cachedHttpDate());
    }

    pub fn formatBody(self: *Response, comptime fmt: []const u8, args: anytype) []u8 {
        const out = std.fmt.bufPrint(self.scratch, fmt, args) catch unreachable;
        self.body = out;
        return out;
    }

    /// Writes a page. `markup` must stay valid until the response is copied.
    pub fn html(self: *Response, markup: []const u8) error{TooManyHeaders}!void {
        try self.setHeader("content-type", "text/html; charset=utf-8");
        self.body = markup;
    }

    /// Sets `cache-control`. `value` must stay valid until the response is copied.
    pub fn cache(self: *Response, value: []const u8) error{TooManyHeaders}!void {
        try self.setHeader("cache-control", value);
    }

    /// Sets `etag`. When `if_none_match` is `*` or lists that tag, the status
    /// becomes 304 and the body is empty. A weak tag matches the same opaque tag.
    pub fn notModified(self: *Response, if_none_match: ?[]const u8, tag: []const u8) error{TooManyHeaders}!bool {
        try self.setHeader("etag", tag);
        const presented = if_none_match orelse return false;
        if (!etagListed(presented, tag)) return false;
        self.status = 304;
        self.body = "";
        return true;
    }

    /// Writes `value` as JSON into `scratch` and sets `content-type`.
    /// A value that does not fit returns `error.NoSpaceLeft` and leaves the body empty.
    pub fn json(self: *Response, value: anytype) error{ NoSpaceLeft, TooManyHeaders }!void {
        var writer = std.Io.Writer.fixed(self.scratch);
        std.json.Stringify.value(value, .{}, &writer) catch return error.NoSpaceLeft;
        const encoded = writer.buffered();
        try self.setHeader("content-type", "application/json");
        self.body = encoded;
    }

    /// Encodes a slice of chunks using RFC 9112 §7.1 `Transfer-Encoding: chunked`
    /// into `self.scratch` and marks the response as `chunked = true` so
    /// `serializeResponse` emits `transfer-encoding: chunked` instead of `content-length`.
    pub fn setChunkedChunks(self: *Response, chunks: []const []const u8) error{NoSpaceLeft}!void {
        const n = encodeChunked(self.scratch, chunks) orelse return error.NoSpaceLeft;
        self.body = self.scratch[0..n];
        self.chunked = true;
        self.streaming = false;
    }

    /// Sends `chunks` as HTTP/1.1 chunked encoding, or as separate DATA frames on HTTP/2 and HTTP/3.
    /// The slices stay caller-owned. More than 8 chunks is `error.NoSpaceLeft`.
    pub fn setStream(self: *Response, chunks: []const []const u8) error{NoSpaceLeft}!void {
        if (chunks.len > max_stream_chunks) return error.NoSpaceLeft;
        for (chunks, 0..) |chunk, i| self.stream_chunks[i] = chunk;
        self.stream_count = @intCast(chunks.len);
        self.streaming = true;
        self.chunked = true;
        self.body = "";
    }

    /// One request, many response messages. An empty list is a stream of zero messages.
    /// Over 32 messages, over `grpc_cap` of payload, or a slice that aliases `grpc_buf` sets `grpc_overflow`.
    pub fn setGrpcMessages(self: *Response, messages: []const []const u8) void {
        self.grpc_stream = true;
        self.grpc_overflow = false;
        self.grpc_framed = "";
        self.grpc_count = 0;
        if (messages.len > max_grpc_messages) {
            self.grpc_overflow = true;
            return;
        }
        var total: usize = 0;
        for (messages) |msg| {
            if (aliases(msg, self.grpc_buf)) {
                self.grpc_overflow = true;
                return;
            }
            total +|= msg.len;
        }
        const framed = total +| (messages.len * 5);
        if (total > self.grpc_cap or framed > self.grpc_buf.len) {
            self.grpc_overflow = true;
            return;
        }
        var pos: usize = 0;
        for (messages) |msg| {
            self.grpc_buf[pos] = 0;
            std.mem.writeInt(u32, self.grpc_buf[pos + 1 ..][0..4], @intCast(msg.len), .big);
            pos += 5;
            if (msg.len > 0) {
                @memcpy(self.grpc_buf[pos..][0..msg.len], msg);
                pos += msg.len;
            }
        }
        self.grpc_framed = self.grpc_buf[0..pos];
        self.grpc_count = @intCast(messages.len);
    }

    /// HTTP/1.1 WebSocket upgrade. `key` is `Sec-WebSocket-Key`. The accept value lives in `scratch`.
    pub fn acceptWebSocket(self: *Response, key: []const u8) error{ BadKey, TooManyHeaders }!void {
        if (self.scratch.len < 28 or key.len == 0 or key.len > 128) return error.BadKey;
        var sum: [20]u8 = undefined;
        var hasher = std.crypto.hash.Sha1.init(.{});
        hasher.update(key);
        hasher.update(ws_guid);
        hasher.final(&sum);
        const accept = std.base64.standard.Encoder.encode(self.scratch[0..28], &sum);
        try self.setHeader("upgrade", "websocket");
        try self.setHeader("connection", "Upgrade");
        try self.setHeader("sec-websocket-accept", self.scratch[0..accept.len]);
        self.status = 101;
        self.websocket = true;
        self.body = "";
        self.chunked = false;
        self.streaming = false;
    }
};

fn aliases(msg: []const u8, buf: []u8) bool {
    if (msg.len == 0 or buf.len == 0) return false;
    const a = @intFromPtr(msg.ptr);
    const b = @intFromPtr(buf.ptr);
    return a < b + buf.len and b < a + msg.len;
}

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
    // Fast path for standard 200 OK keep-alive response with 1 header (e.g. content-type)
    if (resp.status == 200 and resp.headers_len == 1 and keep_alive and !resp.close and !resp.chunked) {
        const h = resp.headers_buf[0];
        const body_len = if (is_head_method) 0 else resp.body.len;
        const max_needed = 17 + h.name.len + 2 + h.value.len + 2 + 16 + 20 + 4 + body_len;
        if (max_needed <= dst.len) {
            var pos: usize = 0;
            @memcpy(dst[0..17], "HTTP/1.1 200 OK\r\n");
            pos = 17;
            @memcpy(dst[pos..][0..h.name.len], h.name);
            pos += h.name.len;
            @memcpy(dst[pos..][0..2], ": ");
            pos += 2;
            @memcpy(dst[pos..][0..h.value.len], h.value);
            pos += h.value.len;
            @memcpy(dst[pos..][0..18], "\r\ncontent-length: ");
            pos += 18;
            pos += writeUsizeDecimal(dst[pos..], resp.body.len);
            @memcpy(dst[pos..][0..4], "\r\n\r\n");
            pos += 4;
            if (body_len > 0) {
                @memcpy(dst[pos..][0..body_len], resp.body);
                pos += body_len;
            }
            return pos;
        }
    }

    var pos: usize = writeStatusLine(dst, resp.status) orelse return null;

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

    if (resp.websocket) {
        if (pos + 4 > dst.len) return null;
        @memcpy(dst[pos..][0..4], "\r\n\r\n");
        return pos + 4;
    }

    if (resp.chunked) {
        const te_chunked = "transfer-encoding: chunked";
        if (pos + te_chunked.len > dst.len) return null;
        @memcpy(dst[pos..][0..te_chunked.len], te_chunked);
        pos += te_chunked.len;
    } else {
        const cl_prefix = "content-length: ";
        if (pos + cl_prefix.len + 24 > dst.len) return null;
        @memcpy(dst[pos..][0..cl_prefix.len], cl_prefix);
        pos += cl_prefix.len;
        pos += writeUsizeDecimal(dst[pos..], resp.body.len);
    }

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

    if (resp.streaming) {
        if (is_head_method) return pos;
        const n = encodeChunked(dst[pos..], resp.stream_chunks[0..resp.stream_count]) orelse return null;
        pos += n;
        if (resp.trailers_len == 0) return pos;
    }

    if (!is_head_method and resp.body.len > 0) {
        if (pos + resp.body.len > dst.len) return null;
        @memcpy(dst[pos..][0..resp.body.len], resp.body);
        pos += resp.body.len;
    }

    if (resp.chunked and resp.trailers_len > 0 and !is_head_method) {
        if (pos >= 2 and dst[pos - 2] == '\r' and dst[pos - 1] == '\n') pos -= 2;
        for (resp.trailers_buf[0..resp.trailers_len]) |h| {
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
        if (pos + 2 > dst.len) return null;
        @memcpy(dst[pos..][0..2], "\r\n");
        pos += 2;
    }

    return pos;
}

/// Serializes the whole response into memory the caller frees. `null` when there is no memory.
pub fn serializeAlloc(gpa: std.mem.Allocator, resp: *const Response, is_head_method: bool, keep_alive: bool) ?[]u8 {
    // The status line, the framing headers and the last chunk fit in the first 512 bytes.
    var need: usize = 512 + resp.body.len;
    for (resp.headers_buf[0..resp.headers_len]) |h| need += h.name.len + h.value.len + 4;
    if (resp.trailers_len > 0) {
        for (resp.trailers_buf[0..resp.trailers_len]) |h| need += h.name.len + h.value.len + 4;
    }
    if (resp.streaming) {
        for (resp.stream_chunks[0..resp.stream_count]) |chunk| need += chunk.len + 24;
    }
    const buf = gpa.alloc(u8, need) catch return null;
    const n = serializeResponse(buf, resp, is_head_method, keep_alive) orelse {
        gpa.free(buf);
        return null;
    };
    return gpa.realloc(buf, n) catch {
        gpa.free(buf);
        return null;
    };
}

/// Serializes only the HTTP response status line and headers (including
/// `Content-Length` from `resp.body.len`) into `dst`, leaving `resp.body` to be
/// sent zero-copy via vectored I/O (`writev`).
pub fn serializeResponseHead(
    dst: []u8,
    resp: *const Response,
    keep_alive: bool,
) ?usize {
    var pos: usize = writeStatusLine(dst, resp.status) orelse return null;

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

pub inline fn writeStatusLine(dst: []u8, status: u16) ?usize {
    if (statusLineWire(status)) |wire| {
        if (wire.len > dst.len) return null;
        @memcpy(dst[0..wire.len], wire);
        return wire.len;
    }
    const code: u16 = if (status >= 100 and status <= 599) status else 200;
    const prefix = "HTTP/1.1 ";
    const suffix = " Status\r\n";
    const needed = prefix.len + 3 + suffix.len;
    if (needed > dst.len) return null;
    @memcpy(dst[0..prefix.len], prefix);
    dst[prefix.len + 0] = @intCast('0' + (code / 100));
    dst[prefix.len + 1] = @intCast('0' + ((code / 10) % 10));
    dst[prefix.len + 2] = @intCast('0' + (code % 10));
    @memcpy(dst[prefix.len + 3 ..][0..suffix.len], suffix);
    return needed;
}

inline fn statusLineWire(status: u16) ?[]const u8 {
    return switch (status) {
        101 => "HTTP/1.1 101 Switching Protocols\r\n",
        200 => "HTTP/1.1 200 OK\r\n",
        201 => "HTTP/1.1 201 Created\r\n",
        202 => "HTTP/1.1 202 Accepted\r\n",
        204 => "HTTP/1.1 204 No Content\r\n",
        301 => "HTTP/1.1 301 Moved Permanently\r\n",
        302 => "HTTP/1.1 302 Found\r\n",
        304 => "HTTP/1.1 304 Not Modified\r\n",
        307 => "HTTP/1.1 307 Temporary Redirect\r\n",
        308 => "HTTP/1.1 308 Permanent Redirect\r\n",
        400 => "HTTP/1.1 400 Bad Request\r\n",
        401 => "HTTP/1.1 401 Unauthorized\r\n",
        403 => "HTTP/1.1 403 Forbidden\r\n",
        404 => "HTTP/1.1 404 Not Found\r\n",
        405 => "HTTP/1.1 405 Method Not Allowed\r\n",
        408 => "HTTP/1.1 408 Request Timeout\r\n",
        409 => "HTTP/1.1 409 Conflict\r\n",
        413 => "HTTP/1.1 413 Payload Too Large\r\n",
        415 => "HTTP/1.1 415 Unsupported Media Type\r\n",
        417 => "HTTP/1.1 417 Expectation Failed\r\n",
        418 => "HTTP/1.1 418 I'm a teapot\r\n",
        422 => "HTTP/1.1 422 Unprocessable Content\r\n",
        429 => "HTTP/1.1 429 Too Many Requests\r\n",
        431 => "HTTP/1.1 431 Request Header Fields Too Large\r\n",
        500 => "HTTP/1.1 500 Internal Server Error\r\n",
        501 => "HTTP/1.1 501 Not Implemented\r\n",
        502 => "HTTP/1.1 502 Bad Gateway\r\n",
        503 => "HTTP/1.1 503 Service Unavailable\r\n",
        504 => "HTTP/1.1 504 Gateway Timeout\r\n",
        else => null,
    };
}

/// Encodes `chunks` into RFC 9112 §7.1 chunked transfer-coding format inside `dst`,
/// ending with `"0\r\n\r\n"`. Returns total bytes written or `null` if `dst` is too small.
pub fn encodeChunked(dst: []u8, chunks: []const []const u8) ?usize {
    var pos: usize = 0;
    for (chunks) |chunk| {
        if (chunk.len == 0) continue;
        if (pos + 20 + chunk.len + 2 > dst.len) return null;
        pos += writeUsizeHex(dst[pos..], chunk.len);
        dst[pos] = '\r';
        dst[pos + 1] = '\n';
        pos += 2;
        @memcpy(dst[pos..][0..chunk.len], chunk);
        pos += chunk.len;
        dst[pos] = '\r';
        dst[pos + 1] = '\n';
        pos += 2;
    }
    if (pos + 5 > dst.len) return null;
    @memcpy(dst[pos..][0..5], "0\r\n\r\n");
    return pos + 5;
}

inline fn writeUsizeHex(dst: []u8, value: usize) usize {
    const hex = "0123456789abcdef";
    if (value < 16) {
        dst[0] = hex[value];
        return 1;
    }
    var tmp: [16]u8 = undefined;
    var v = value;
    var i: usize = 16;
    while (v > 0) {
        i -= 1;
        tmp[i] = hex[v & 0xF];
        v >>= 4;
    }
    const len = 16 - i;
    @memcpy(dst[0..len], tmp[i..16]);
    return len;
}

threadlocal var tls_date_sec: i64 = -1;
threadlocal var tls_date_buf: [29]u8 = "Thu, 01 Jan 1970 00:00:00 GMT".*;

/// Returns a thread-local per-second cached RFC 9110 IMF-fixdate string
/// (e.g. `"Thu, 03 Dec 2026 12:00:00 GMT"`), recomputing at most once per second.
pub fn cachedHttpDate() []const u8 {
    var ts: std.posix.timespec = undefined;
    _ = std.posix.system.clock_gettime(.REALTIME, &ts);
    if (ts.sec != tls_date_sec) {
        tls_date_sec = ts.sec;
        const secs: u64 = if (ts.sec >= 0) @intCast(ts.sec) else 0;
        _ = formatImfFixdate(secs, &tls_date_buf);
    }
    return &tls_date_buf;
}

/// Formats a Unix epoch timestamp (`epoch_secs`) into RFC 9110 §5.6.7 IMF-fixdate
/// format (`"Day, DD Mon YYYY HH:MM:SS GMT"`, exactly 29 bytes).
pub fn formatImfFixdate(epoch_secs: u64, out: *[29]u8) []const u8 {
    const day_names = [_]*const [3]u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
    const month_names = [_]*const [3]u8{
        "Jan", "Feb", "Mar", "Apr", "May", "Jun",
        "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    };

    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = epoch_secs };
    const epoch_day = epoch_seconds.getEpochDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    const wday = day_names[@intCast(epoch_day.day % 7)];
    const mname = month_names[month_day.month.numeric() - 1];
    const day_num: u8 = month_day.day_index + 1;
    const year: u16 = year_day.year;
    const hour: u8 = day_seconds.getHoursIntoDay();
    const minute: u8 = day_seconds.getMinutesIntoHour();
    const second: u8 = day_seconds.getSecondsIntoMinute();

    @memcpy(out[0..3], wday);
    out[3] = ',';
    out[4] = ' ';
    write2Digits(out[5..7], day_num);
    out[7] = ' ';
    @memcpy(out[8..11], mname);
    out[11] = ' ';
    out[12] = @intCast('0' + ((year / 1000) % 10));
    out[13] = @intCast('0' + ((year / 100) % 10));
    out[14] = @intCast('0' + ((year / 10) % 10));
    out[15] = @intCast('0' + (year % 10));
    out[16] = ' ';
    write2Digits(out[17..19], hour);
    out[19] = ':';
    write2Digits(out[20..22], minute);
    out[22] = ':';
    write2Digits(out[23..25], second);
    @memcpy(out[25..29], " GMT");
    return out;
}

fn tagOpaque(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t");
    if (s.len >= 2 and (s[0] == 'W' or s[0] == 'w') and s[1] == '/') {
        s = std.mem.trim(u8, s[2..], " \t");
    }
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') return s[1 .. s.len - 1];
    return s;
}

fn splitEtag(header: []const u8) struct { item: []const u8, rest: []const u8 } {
    var quoted = false;
    for (header, 0..) |byte, i| {
        if (byte == '"') quoted = !quoted;
        if (byte == ',' and !quoted) return .{ .item = header[0..i], .rest = header[i + 1 ..] };
    }
    return .{ .item = header, .rest = header[header.len..] };
}

fn etagListed(header: []const u8, tag: []const u8) bool {
    const wanted = tagOpaque(tag);
    if (wanted.len == 0) return false;
    var rest = header;
    while (rest.len > 0) {
        const split = splitEtag(rest);
        const item = std.mem.trim(u8, split.item, " \t");
        if (std.mem.eql(u8, item, "*")) return true;
        if (std.mem.eql(u8, tagOpaque(split.item), wanted)) return true;
        if (split.rest.len == 0) break;
        rest = split.rest;
    }
    return false;
}

inline fn write2Digits(dst: *[2]u8, val: u8) void {
    dst[0] = '0' + (val / 10);
    dst[1] = '0' + (val % 10);
}

test "html and json set the body and content type" {
    var scratch: [64]u8 = undefined;
    var page: Response = .{ .scratch = &scratch };
    try page.html("<p>Hi</p>");
    try std.testing.expectEqualStrings("<p>Hi</p>", page.body);
    try std.testing.expectEqualStrings("text/html; charset=utf-8", page.headers_buf[0].value);

    var api: Response = .{ .scratch = &scratch };
    const Note = struct { id: u32, name: []const u8 };
    try api.json(Note{ .id = 3, .name = "bolt" });
    try std.testing.expectEqualStrings("{\"id\":3,\"name\":\"bolt\"}", api.body);
    try std.testing.expectEqualStrings("application/json", api.headers_buf[0].value);

    var tiny: [4]u8 = undefined;
    var short: Response = .{ .scratch = &tiny };
    try std.testing.expectError(error.NoSpaceLeft, short.json(Note{ .id = 3, .name = "bolt" }));
    try std.testing.expectEqualStrings("", short.body);
}

test "cache and notModified answer 304 when the tag matches" {
    var scratch: [64]u8 = undefined;
    var page: Response = .{ .scratch = &scratch };
    try page.cache("public, max-age=60");
    page.body = "Hello, World!";
    try std.testing.expectEqualStrings("cache-control", page.headers_buf[0].name);
    try std.testing.expectEqualStrings("public, max-age=60", page.headers_buf[0].value);
    try std.testing.expect(!try page.notModified(null, "\"v1\""));
    try std.testing.expectEqual(@as(u16, 200), page.status);
    try std.testing.expectEqualStrings("Hello, World!", page.body);

    var fresh: Response = .{ .scratch = &scratch, .body = "Hello, World!" };
    try std.testing.expect(try fresh.notModified("W/\"v1\", \"other\"", "\"v1\""));
    try std.testing.expectEqual(@as(u16, 304), fresh.status);
    try std.testing.expectEqualStrings("", fresh.body);
    try std.testing.expectEqualStrings("\"v1\"", fresh.headers_buf[0].value);

    var star: Response = .{ .scratch = &scratch, .body = "kept" };
    try std.testing.expect(try star.notModified("*", "\"v1\""));
    try std.testing.expectEqual(@as(u16, 304), star.status);

    var miss: Response = .{ .scratch = &scratch, .body = "kept" };
    try std.testing.expect(!try miss.notModified("\"a,b\", \"c\"", "\"a\""));
    try std.testing.expect(try miss.notModified("\"a,b\"", "\"a,b\""));

    var wire: [128]u8 = undefined;
    const n = serializeResponse(&wire, &fresh, false, true).?;
    const bytes = wire[0..n];
    try std.testing.expect(std.mem.find(u8, bytes, "HTTP/1.1 304 Not Modified\r\n") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "content-length: 0\r\n") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "Hello, World!") == null);
}

test "setStream writes chunked encoding without joining the slices first" {
    var scratch: [32]u8 = undefined;
    var resp: Response = .{ .scratch = &scratch };
    try resp.setStream(&.{ "hello", "", "!" });
    try std.testing.expect(resp.streaming);
    try std.testing.expectEqualStrings("", resp.body);
    var wire: [128]u8 = undefined;
    const n = serializeResponse(&wire, &resp, false, true).?;
    const bytes = wire[0..n];
    try std.testing.expect(std.mem.find(u8, bytes, "transfer-encoding: chunked\r\n") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "5\r\nhello\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, bytes, "1\r\n!\r\n0\r\n\r\n"));
    try std.testing.expectError(error.NoSpaceLeft, resp.setStream(&.{ "", "", "", "", "", "", "", "", "" }));
}

test "acceptWebSocket matches the RFC 6455 accept value" {
    var scratch: [64]u8 = undefined;
    var resp: Response = .{ .scratch = &scratch };
    try resp.acceptWebSocket("dGhlIHNhbXBsZSBub25jZQ==");
    try std.testing.expect(resp.websocket);
    try std.testing.expectEqual(@as(u16, 101), resp.status);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", resp.headers_buf[2].value);
    var wire: [256]u8 = undefined;
    const n = serializeResponse(&wire, &resp, false, true).?;
    const bytes = wire[0..n];
    try std.testing.expect(std.mem.startsWith(u8, bytes, "HTTP/1.1 101 Switching Protocols\r\n"));
    try std.testing.expect(std.mem.find(u8, bytes, "content-length:") == null);
    try std.testing.expect(std.mem.endsWith(u8, bytes, "\r\n\r\n"));
}

test "setGrpcMessages frames a list and refuses an alias or a 33rd message" {
    var scratch: [32]u8 = undefined;
    var store: [128]u8 = undefined;
    var resp: Response = .{ .scratch = &scratch };
    resp.grpc_buf = &store;
    resp.grpc_cap = 64;
    resp.setGrpcMessages(&.{ "ab", "cd" });
    try std.testing.expect(resp.grpc_stream);
    try std.testing.expect(!resp.grpc_overflow);
    try std.testing.expectEqual(@as(u8, 2), resp.grpc_count);
    try std.testing.expectEqual(@as(u8, 0), resp.grpc_framed[0]);
    try std.testing.expectEqualStrings("ab", resp.grpc_framed[5..7]);
    resp.setGrpcMessages(&.{store[0..1]});
    try std.testing.expect(resp.grpc_overflow);
    var many: [33][]const u8 = undefined;
    for (&many) |*msg| msg.* = "x";
    resp.setGrpcMessages(&many);
    try std.testing.expect(resp.grpc_overflow);
    try std.testing.expectEqual(@as(usize, 0), resp.grpc_framed.len);
    resp.setGrpcMessages(&.{});
    try std.testing.expect(resp.grpc_stream);
    try std.testing.expect(!resp.grpc_overflow);
    try std.testing.expectEqual(@as(usize, 0), resp.grpc_framed.len);
}

test "range trailers sse and early hints helpers" {
    var resp: Response = undefined;
    var scratch: [64]u8 = undefined;
    resp.reset(&scratch);
    resp.body = "Hello, World!";
    resp.applyRange("bytes=0-4");
    try std.testing.expectEqual(@as(u16, 206), resp.status);
    try std.testing.expectEqualStrings("Hello", resp.body);
    resp.reset(&scratch);
    resp.body = "Hello, World!";
    resp.applyRange("bytes=99-100");
    try std.testing.expectEqual(@as(u16, 416), resp.status);
    resp.reset(&scratch);
    resp.body = "Hello, World!";
    resp.applyRange(null);
    try std.testing.expectEqual(@as(u16, 200), resp.status);

    resp.reset(&scratch);
    try resp.setStream(&.{"ab"});
    try resp.setTrailer("x-end", "1");
    var wire: [256]u8 = undefined;
    const n = serializeResponse(&wire, &resp, false, true).?;
    try std.testing.expect(std.mem.find(u8, wire[0..n], "x-end: 1") != null);

    resp.reset(&scratch);
    try resp.sse(&.{ "data: a\n\n", "data: b\n\n" });
    try std.testing.expect(resp.streaming);
    resp.earlyHints("</style.css>");
    try std.testing.expect(resp.hints);
}
