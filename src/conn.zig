const std = @import("std");
const parse = @import("parse.zig");
const response_mod = @import("response.zig");

pub const Method = parse.Method;
pub const Version = parse.Version;
pub const Header = parse.Header;
pub const Response = response_mod.Response;

/// Body for `GET /plaintext`. The ranking contract allows this to be prebuilt.
pub const plaintext_body = "Hello, World!";

/// Body for `GET /document`. Callers must format this on every request.
pub inline fn documentBody(buf: []u8) []u8 {
    return std.fmt.bufPrint(buf, "{{\"message\":\"{s}\"}}", .{plaintext_body}) catch unreachable;
}

pub const Request = struct {
    method: Method,
    target: []const u8,
    version: Version,
    headers: []const Header,
    body: []const u8,
    keep_alive: bool,
    /// gRPC request messages. Empty outside a gRPC call. Unary calls hold one slice, also in `body`.
    grpc_messages: []const []const u8 = &.{},
    trailers: []const Header = &.{},

    pub fn header(self: *const Request, name: []const u8) ?[]const u8 {
        for (self.headers) |h| {
            if (h.name.len == name.len and std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    pub inline fn path(self: *const Request) []const u8 {
        const q = std.mem.findScalar(u8, self.target, '?') orelse return self.target;
        return self.target[0..q];
    }

    pub inline fn query(self: *const Request) ?[]const u8 {
        const q = std.mem.findScalar(u8, self.target, '?') orelse return null;
        return self.target[q + 1 ..];
    }
};

pub const Handler = *const fn (req: *const Request, resp: *Response) void;

pub const Limits = struct {
    max_head_len: usize = parse.default_max_head_len,
    max_body_len: usize = parse.default_max_body_len,
    idle_timeout_ms: u64 = 60_000,
    workers: ?usize = null,
    allow_extended_methods: bool = false,
    /// Advertised `SETTINGS_MAX_CONCURRENT_STREAMS`. Values above 128 are clamped.
    max_concurrent_streams: u32 = 128,
    /// `false` means no UDP socket is bound.
    http3: bool = false,
    /// Caller-owned PEM. Required when `http3` is true. ECDSA P-256. Parsed in `listen`.
    http3_cert_pem: []const u8 = "",
    /// Caller-owned PEM. Required when `http3` is true. Must match the certificate.
    http3_key_pem: []const u8 = "",
    /// `false` means an Initial with an empty token runs the handshake. `true` answers with Retry first.
    http3_retry: bool = false,
    /// `false` means HTTP/1.1 and HTTP/2 stay cleartext. Does not use the HTTP/3 certificate fields.
    tls: bool = false,
    /// Caller-owned PEM. Required when `tls` is true. ECDSA P-256. Parsed in `listen`.
    tls_cert_pem: []const u8 = "",
    /// Caller-owned PEM. Required when `tls` is true. Must match `tls_cert_pem`.
    tls_key_pem: []const u8 = "",
    /// `false` means HTTP/2 and HTTP/3 do not decode a gRPC message. Does not bind a socket.
    grpc: bool = false,
    /// `false` rejects `grpc-encoding: gzip`. Identity stays the default.
    grpc_gzip: bool = false,
    /// `::` accepts IPv4-mapped connections when true. Default keeps an IPv6 bind IPv6-only.
    dual_stack: bool = false,
    /// RFC 8441 WebSocket over HTTP/2. Not implemented: `true` fails `listen` with `error.Unsupported`.
    websocket_h2: bool = false,
    /// TLS 1.3 session tickets. Not implemented: `true` fails `listen` with `error.Unsupported`.
    tls_resumption: bool = false,
    /// QPACK dynamic table capacity. Not implemented: only `0` is accepted, and any other value fails
    /// `listen` with `error.Unsupported`.
    qpack_capacity: usize = 0,

    /// True when a field asks for something no code path serves yet. Remove a field here in the
    /// change that implements it.
    pub fn hasUnsupported(self: Limits) bool {
        return self.websocket_h2 or self.tls_resumption or self.qpack_capacity != 0;
    }

    /// Bytes the connection body buffer must hold. The five-byte gRPC prefix is extra.
    pub fn requestBodyCap(self: Limits) usize {
        return self.max_body_len + if (self.grpc) @as(usize, 5) else 0;
    }
};

pub const plaintext_response_wire =
    "HTTP/1.1 200 OK\r\n" ++
    "content-type: text/plain; charset=utf-8\r\n" ++
    "content-length: 13\r\n" ++
    "\r\n" ++
    plaintext_body;

pub const doc_header_prefix =
    "HTTP/1.1 200 OK\r\n" ++
    "content-type: application/json\r\n" ++
    "content-length: ";

pub const doc_header_27 =
    "HTTP/1.1 200 OK\r\n" ++
    "content-type: application/json\r\n" ++
    "content-length: 27\r\n" ++
    "\r\n";

/// Formats the `/document` HTTP response directly into `dst` (freshly calling
/// `documentBody` on every invocation as required by the ranking contract).
pub inline fn writeFastDocumentResponse(dst: []u8) usize {
    var body_buf: [64]u8 = undefined;
    const body = documentBody(&body_buf);
    if (body.len == 27) {
        @memcpy(dst[0..doc_header_27.len], doc_header_27);
        @memcpy(dst[doc_header_27.len..][0..27], body[0..27]);
        return doc_header_27.len + 27;
    }
    var pos: usize = 0;
    @memcpy(dst[pos..][0..doc_header_prefix.len], doc_header_prefix);
    pos += doc_header_prefix.len;
    pos += response_mod.writeUsizeDecimal(dst[pos..], body.len);
    @memcpy(dst[pos..][0..4], "\r\n\r\n");
    pos += 4;
    @memcpy(dst[pos..][0..body.len], body);
    pos += body.len;
    return pos;
}

/// Default benchmark handler serving `GET /plaintext` and `GET /document`.
pub fn benchmarkHandler(req: *const Request, resp: *Response) void {
    if (std.mem.eql(u8, req.target, "/plaintext")) {
        resp.setHeader("content-type", "text/plain; charset=utf-8") catch {};
        resp.body = plaintext_body;
        return;
    }
    if (req.method == .POST and std.mem.eql(u8, req.target, "/Greeter/SayHello")) {
        resp.body = plaintext_body;
        return;
    }
    if (std.mem.eql(u8, req.target, "/document")) {
        resp.setHeader("content-type", "application/json") catch {};
        resp.body = documentBody(resp.scratch[0..64]);
        return;
    }
    resp.status = 404;
    resp.setHeader("content-type", "text/plain; charset=utf-8") catch {};
    resp.body = "not found\n";
}

const get_plaintext_w0: u64 = @bitCast([8]u8{ 'G', 'E', 'T', ' ', '/', 'p', 'l', 'a' });
const get_plaintext_w1: u64 = @bitCast([8]u8{ 'i', 'n', 't', 'e', 'x', 't', ' ', 'H' });
const get_plaintext_w2: u64 = @bitCast([8]u8{ 'T', 'T', 'P', '/', '1', '.', '1', '\r' });

const get_document_w0: u64 = @bitCast([8]u8{ 'G', 'E', 'T', ' ', '/', 'd', 'o', 'c' });
const get_document_w1: u64 = @bitCast([8]u8{ 'u', 'm', 'e', 'n', 't', ' ', 'H', 'T' });
const get_document_w2: u64 = @bitCast([8]u8{ 'T', 'P', '/', '1', '.', '1', '\r', '\n' });

/// Processes a stream of raw client bytes inside `rbuf[0..*rlen]` and appends
/// responses into `wbuf[0..*wlen]`, returning `(keep_connection_open, need_more_bytes, ext_body)`.
/// When a response body is too large to fit in `wbuf`, its headers are written
/// into `wbuf` and `ext_body` returns the zero-copy body slice for `writev`.
pub fn processBuffer(
    rbuf: []u8,
    rlen: *usize,
    wbuf: []u8,
    wlen: *usize,
    body_buf: []u8,
    limits: Limits,
    handler: Handler,
    use_fast_routes: bool,
    sent_continue: *bool,
    ext_body_out: *[]const u8,
) struct { keep_open: bool, need_more: bool, websocket: bool } {
    var cursor: usize = 0;
    var keep_open = true;
    var websocket = false;
    var scratch_resp_body: [512]u8 = undefined;

    while (cursor < rlen.*) {
        const unread = rbuf[cursor..rlen.*];

        // Word-wide u64 inline fast path for canonical keep-alive GET requests
        if (unread.len >= 32) {
            const w0 = std.mem.readInt(u64, unread[0..8], .native);
            const w1 = std.mem.readInt(u64, unread[8..16], .native);
            const w2 = std.mem.readInt(u64, unread[16..24], .native);

            if (w0 == get_plaintext_w0 and w1 == get_plaintext_w1 and w2 == get_plaintext_w2 and unread[24] == '\n') {
                if (matchSimpleHostHeader(unread[25..])) |hdr_len| {
                    const head_len = 25 + hdr_len;
                    if (head_len <= limits.max_head_len) {
                        if (use_fast_routes) {
                            if (wlen.* + plaintext_response_wire.len > wbuf.len) break;
                            @memcpy(wbuf[wlen.*..][0..plaintext_response_wire.len], plaintext_response_wire);
                            wlen.* += plaintext_response_wire.len;
                        } else {
                            const req: Request = .{
                                .method = .GET,
                                .target = "/plaintext",
                                .version = .http_1_1,
                                .headers = &.{},
                                .body = "",
                                .keep_alive = true,
                            };
                            if (!invokeHandler(&req, wbuf, wlen, handler)) {
                                keep_open = false;
                                cursor = rlen.*;
                                break;
                            }
                        }
                        cursor += head_len;
                        sent_continue.* = false;
                        continue;
                    }
                }
            } else if (w0 == get_document_w0 and w1 == get_document_w1 and w2 == get_document_w2) {
                if (matchSimpleHostHeader(unread[24..])) |hdr_len| {
                    const head_len = 24 + hdr_len;
                    if (head_len <= limits.max_head_len) {
                        if (use_fast_routes) {
                            if (wlen.* + 128 > wbuf.len) break;
                            wlen.* += writeFastDocumentResponse(wbuf[wlen.*..]);
                        } else {
                            const req: Request = .{
                                .method = .GET,
                                .target = "/document",
                                .version = .http_1_1,
                                .headers = &.{},
                                .body = "",
                                .keep_alive = true,
                            };
                            if (!invokeHandler(&req, wbuf, wlen, handler)) {
                                keep_open = false;
                                cursor = rlen.*;
                                break;
                            }
                        }
                        cursor += head_len;
                        sent_continue.* = false;
                        continue;
                    }
                }
            }
        }

        switch (parse.parseHeadEx(unread, limits.max_head_len, limits.max_body_len, limits.allow_extended_methods)) {
            .incomplete => break,
            .fast_plaintext => |fp| {
                if (use_fast_routes) {
                    if (wlen.* + plaintext_response_wire.len > wbuf.len) break;
                    @memcpy(wbuf[wlen.*..][0..plaintext_response_wire.len], plaintext_response_wire);
                    wlen.* += plaintext_response_wire.len;
                    cursor += fp.head_len;
                    sent_continue.* = false;
                    continue;
                }
                const req: Request = .{
                    .method = .GET,
                    .target = "/plaintext",
                    .version = .http_1_1,
                    .headers = &.{},
                    .body = "",
                    .keep_alive = true,
                };
                if (!invokeHandler(&req, wbuf, wlen, handler)) {
                    keep_open = false;
                    cursor = rlen.*;
                    break;
                }
                cursor += fp.head_len;
                sent_continue.* = false;
            },
            .fast_document => |fd| {
                if (use_fast_routes) {
                    if (wlen.* + 128 > wbuf.len) break;
                    wlen.* += writeFastDocumentResponse(wbuf[wlen.*..]);
                    cursor += fd.head_len;
                    sent_continue.* = false;
                    continue;
                }
                const req: Request = .{
                    .method = .GET,
                    .target = "/document",
                    .version = .http_1_1,
                    .headers = &.{},
                    .body = "",
                    .keep_alive = true,
                };
                if (!invokeHandler(&req, wbuf, wlen, handler)) {
                    keep_open = false;
                    cursor = rlen.*;
                    break;
                }
                cursor += fd.head_len;
                sent_continue.* = false;
            },
            .reject => |rej| {
                switch (rej) {
                    .method_not_allowed => {
                        const head_end = parse.findHeaderEnd(unread).? + 4;
                        const head_slice = unread[0..head_end];
                        const is_http10 = std.mem.indexOfPosLinear(u8, head_slice, 0, "HTTP/1.0") != null;
                        const wants_close = is_http10 or
                            std.mem.indexOfPosLinear(u8, head_slice, 0, "Connection: close") != null or
                            std.mem.indexOfPosLinear(u8, head_slice, 0, "connection: close") != null;
                        const msg = if (wants_close) response_mod.resp_405_close else response_mod.resp_405_keepalive;
                        if (wlen.* + msg.len <= wbuf.len) {
                            @memcpy(wbuf[wlen.*..][0..msg.len], msg);
                            wlen.* += msg.len;
                        }
                        cursor += head_end;
                        if (wants_close) {
                            keep_open = false;
                            cursor = rlen.*;
                            break;
                        }
                        continue;
                    },
                    .bad_request => appendStatic(wbuf, wlen, response_mod.resp_400),
                    .payload_too_large => appendStatic(wbuf, wlen, response_mod.resp_413),
                    .expectation_failed => appendStatic(wbuf, wlen, response_mod.resp_417),
                    .headers_too_large => appendStatic(wbuf, wlen, response_mod.resp_431),
                    .close_silent => {},
                }
                keep_open = false;
                cursor = rlen.*;
                break;
            },
            .parsed => |*head| {
                const after_head = unread[head.head_len..];

                if (head.expect_continue and head.body_kind != .none and !sent_continue.*) {
                    appendStatic(wbuf, wlen, response_mod.resp_100_continue);
                    sent_continue.* = true;
                }

                var body_slice: []const u8 = "";
                var total_consumed: usize = head.head_len;
                var trailer_store: [8]Header = undefined;
                var trailer_count: usize = 0;

                switch (head.body_kind) {
                    .none => {},
                    .content_length => |cl| {
                        if (after_head.len < cl) break;
                        body_slice = after_head[0..cl];
                        total_consumed += cl;
                    },
                    .chunked => {
                        switch (parse.decodeChunked(after_head, body_buf, limits.max_body_len)) {
                            .incomplete => break,
                            .complete => |done| {
                                body_slice = body_buf[0..done.decoded_len];
                                total_consumed += done.consumed;
                                if (!parseTrailers(after_head[done.trailer_start..done.trailer_end], &trailer_store, &trailer_count)) {
                                    appendStatic(wbuf, wlen, response_mod.resp_400);
                                    keep_open = false;
                                    cursor = rlen.*;
                                    break;
                                }
                            },
                            .reject => |rej| {
                                const wire = switch (rej) {
                                    .payload_too_large => response_mod.resp_413,
                                    .bad_request, .method_not_allowed, .expectation_failed, .headers_too_large, .close_silent => response_mod.resp_400,
                                };
                                appendStatic(wbuf, wlen, wire);
                                keep_open = false;
                                cursor = rlen.*;
                                break;
                            },
                        }
                    },
                }

                const req: Request = .{
                    .method = head.method,
                    .target = head.target,
                    .version = head.version,
                    .headers = head.headers_buf[0..head.headers_len],
                    .body = body_slice,
                    .keep_alive = head.keep_alive,
                    .trailers = trailer_store[0..trailer_count],
                };

                var resp: Response = undefined;
                resp.reset(&scratch_resp_body);
                handler(&req, &resp);

                if (resp.overflowed_headers) {
                    keep_open = false;
                    cursor = rlen.*;
                    break;
                }

                if (resp.hints) {
                    const hint = "HTTP/1.1 103 Early Hints\r\nlink: ";
                    if (wlen.* + hint.len + resp.hint_link.len + 4 <= wbuf.len) {
                        @memcpy(wbuf[wlen.*..][0..hint.len], hint);
                        wlen.* += hint.len;
                        @memcpy(wbuf[wlen.*..][0..resp.hint_link.len], resp.hint_link);
                        wlen.* += resp.hint_link.len;
                        @memcpy(wbuf[wlen.*..][0..4], "\r\n\r\n");
                        wlen.* += 4;
                    }
                }

                if (response_mod.serializeResponse(
                    wbuf[wlen.*..],
                    &resp,
                    req.method == .HEAD,
                    req.keep_alive,
                )) |serialized| {
                    wlen.* += serialized;
                    cursor += total_consumed;
                    sent_continue.* = false;
                    if (resp.websocket) {
                        noteWebSocket(req.path());
                        websocket = true;
                        keep_open = true;
                        break;
                    }

                    if (!req.keep_alive or resp.close) {
                        keep_open = false;
                        cursor = rlen.*;
                        break;
                    }
                } else {
                    // Fallback to zero-copy vectored body when body exceeds wbuf space
                    const hdr_bytes = response_mod.serializeResponseHead(
                        wbuf[wlen.*..],
                        &resp,
                        req.keep_alive,
                    ) orelse {
                        keep_open = false;
                        cursor = rlen.*;
                        break;
                    };
                    wlen.* += hdr_bytes;
                    if (req.method != .HEAD) {
                        ext_body_out.* = resp.body;
                    }
                    cursor += total_consumed;
                    sent_continue.* = false;
                    if (!req.keep_alive or resp.close) {
                        keep_open = false;
                        cursor = rlen.*;
                    }
                    break;
                }
            },
        }
    }

    if (cursor > 0) {
        const remain = rlen.* - cursor;
        if (remain > 0) {
            std.mem.copyForwards(u8, rbuf[0..remain], rbuf[cursor..rlen.*]);
        }
        rlen.* = remain;
    }

    return .{ .keep_open = keep_open, .need_more = keep_open and rlen.* < rbuf.len, .websocket = websocket };
}

threadlocal var pending_ws_path: [256]u8 = undefined;
threadlocal var pending_ws_len: usize = 0;
threadlocal var pending_ws: bool = false;

fn noteWebSocket(path: []const u8) void {
    const n = @min(path.len, pending_ws_path.len);
    @memcpy(pending_ws_path[0..n], path[0..n]);
    pending_ws_len = n;
    pending_ws = true;
}

/// Path saved by the upgrade that just finished. One shot.
pub fn takeWebSocket() ?[]const u8 {
    if (!pending_ws) return null;
    pending_ws = false;
    return pending_ws_path[0..pending_ws_len];
}

const host_colon_space_lower: u32 = @bitCast([4]u8{ 'o', 's', 't', ':' });
const crlfcrlf_marker: u32 = @bitCast([4]u8{ '\r', '\n', '\r', '\n' });

inline fn matchSimpleHostHeader(rest: []const u8) ?usize {
    if (rest.len < 10) return null;
    if ((rest[0] | 0x20) != 'h') return null;
    if (std.mem.readInt(u32, rest[1..5], .native) != host_colon_space_lower) return null;

    if (rest[5] == ' ') {
        // Fast path 1: 16-byte SIMD scan covering both keep-alive (e.g. "Host: 127.0.0.1:8080\r\n\r\n" = 24B)
        // and pipelined requests in a single branchless vector comparison
        if (rest.len >= 22) {
            const Vec = @Vector(16, u8);
            const chunk: Vec = rest[6..22].*;
            const ctrl_or_space: u16 = @bitCast(chunk <= @as(Vec, @splat(' ')));
            if (ctrl_or_space != 0) {
                const host_len: usize = @ctz(ctrl_or_space);
                const pos = 6 + host_len;
                if (host_len > 0 and pos + 4 <= rest.len and
                    std.mem.readInt(u32, rest[pos..][0..4], .native) == crlfcrlf_marker)
                {
                    return pos + 4;
                }
            }
        } else if (std.mem.readInt(u32, rest[rest.len - 4 ..][0..4], .native) == crlfcrlf_marker) {
            // Fast path 2: short single request (< 22 bytes, e.g. "Host: localhost\r\n\r\n")
            const host_val = rest[6 .. rest.len - 4];
            if (host_val.len > 0) {
                var ok = true;
                for (host_val) |ch| {
                    if (ch <= ' ') {
                        ok = false;
                        break;
                    }
                }
                if (ok) return rest.len;
            }
        }
    }

    const max_scan = @min(rest.len, 64);
    var i: usize = 5;
    var non_space = false;
    while (i + 4 <= max_scan) : (i += 1) {
        const ch = rest[i];
        if (ch == 0) return null;
        if (std.mem.readInt(u32, rest[i..][0..4], .native) == crlfcrlf_marker) {
            return if (non_space) i + 4 else null;
        }
        if (ch <= ' ') {
            if (non_space or (ch != ' ' and ch != '\t')) return null;
        } else {
            non_space = true;
        }
    }
    return null;
}

fn parseTrailers(src: []const u8, store: *[8]Header, count: *usize) bool {
    var rest = src;
    count.* = 0;
    while (rest.len > 0) {
        const line_end = std.mem.find(u8, rest, "\r\n") orelse rest.len;
        const line = rest[0..line_end];
        rest = if (line_end + 2 <= rest.len) rest[line_end + 2 ..] else rest[rest.len..];
        if (line.len == 0) break;
        const colon = std.mem.findScalar(u8, line, ':') orelse return false;
        const name = line[0..colon];
        var value = line[colon + 1 ..];
        if (value.len > 0 and (value[0] == ' ' or value[0] == '\t')) value = value[1..];
        if (std.ascii.eqlIgnoreCase(name, "content-length") or
            std.ascii.eqlIgnoreCase(name, "transfer-encoding") or
            std.ascii.eqlIgnoreCase(name, "host")) return false;
        if (count.* >= store.len) return false;
        store[count.*] = .{ .name = name, .value = value };
        count.* += 1;
    }
    return true;
}

fn invokeHandler(req: *const Request, wbuf: []u8, wlen: *usize, handler: Handler) bool {
    var scratch_resp_body: [512]u8 = undefined;
    var resp: Response = undefined;
    resp.reset(&scratch_resp_body);
    handler(req, &resp);
    if (resp.overflowed_headers) return false;
    const n = response_mod.serializeResponse(
        wbuf[wlen.*..],
        &resp,
        req.method == .HEAD,
        req.keep_alive,
    ) orelse return false;
    wlen.* += n;
    return !resp.close;
}

fn appendStatic(wbuf: []u8, wlen: *usize, bytes: []const u8) void {
    if (wlen.* + bytes.len <= wbuf.len) {
        @memcpy(wbuf[wlen.*..][0..bytes.len], bytes);
        wlen.* += bytes.len;
    }
}
