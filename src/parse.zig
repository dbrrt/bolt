const std = @import("std");

pub const max_headers = 64;
pub const default_max_head_len: usize = 8192;
pub const default_max_body_len: usize = 1024 * 1024;

pub const Method = enum {
    GET,
    HEAD,
    POST,
    PUT,
    DELETE,
    OPTIONS,
    PATCH,
};

pub const Version = enum {
    http_1_0,
    http_1_1,
    http_2,
    http_3,
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const BodyKind = union(enum) {
    none,
    content_length: usize,
    chunked,
};

pub const Head = struct {
    method: Method,
    target: []const u8,
    version: Version,
    keep_alive: bool,
    expect_continue: bool,
    body_kind: BodyKind,
    head_len: usize,
    headers_buf: [max_headers]Header = undefined,
    headers_len: usize = 0,

    pub fn headers(self: *const Head) []const Header {
        return self.headers_buf[0..self.headers_len];
    }

    pub fn header(self: *const Head, name: []const u8) ?[]const u8 {
        for (self.headers_buf[0..self.headers_len]) |h| {
            if (h.name.len == name.len and std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }
};

pub const ParseOutcome = union(enum) {
    incomplete,
    fast_plaintext: struct {
        head_len: usize,
        is_head: bool,
    },
    fast_document: struct {
        head_len: usize,
        is_head: bool,
    },
    parsed: Head,
    reject: Reject,
};

pub const Reject = enum {
    bad_request, // 400 + close
    method_not_allowed, // 405 (keep-alive if framing intact)
    payload_too_large, // 413 + close
    expectation_failed, // 417 + close
    headers_too_large, // 431 + close
    close_silent, // drop without response
};

/// Fast SIMD-assisted scan for "\r\n\r\n". Returns the index of the first '\r'
/// of the 4-byte sequence, or null if not present.
pub inline fn findHeaderEnd(bytes: []const u8) ?usize {
    if (bytes.len < 4) return null;

    const marker: u32 = @bitCast([4]u8{ '\r', '\n', '\r', '\n' });
    var i: usize = 0;

    const Vec = @Vector(16, u8);
    const cr_vec: Vec = @splat('\r');
    while (i + 19 <= bytes.len) : (i += 16) {
        const chunk: Vec = bytes[i..][0..16].*;
        const mask: u16 = @bitCast(chunk == cr_vec);
        if (mask != 0) {
            var m = mask;
            while (m != 0) {
                const bit = @ctz(m);
                const pos = i + bit;
                if (std.mem.readInt(u32, bytes[pos..][0..4], .native) == marker) {
                    return pos;
                }
                m &= m - 1;
            }
        }
    }

    while (i + 4 <= bytes.len) : (i += 1) {
        if (std.mem.readInt(u32, bytes[i..][0..4], .native) == marker) {
            return i;
        }
    }
    return null;
}

const http_1_1_word: u64 = @bitCast([8]u8{ 'H', 'T', 'T', 'P', '/', '1', '.', '1' });
const http_1_0_word: u64 = @bitCast([8]u8{ 'H', 'T', 'T', 'P', '/', '1', '.', '0' });

/// Parses an HTTP/1.x request head from `buf` enforcing RFC 9110 / RFC 9112
/// framing rules and an ultra-fast one-pass shortcut for canonical benchmark
/// GET requests (`GET /plaintext` and `GET /document`).
pub fn parseHead(
    buf: []const u8,
    max_head_len: usize,
    max_body_len: usize,
) ParseOutcome {
    return parseHeadEx(buf, max_head_len, max_body_len, false, true);
}

/// `canonical_routes` allows the `fast_plaintext` and `fast_document` outcomes, which carry no
/// headers. Only the benchmark handler may use them.
pub fn parseHeadEx(
    buf: []const u8,
    max_head_len: usize,
    max_body_len: usize,
    allow_extended_methods: bool,
    canonical_routes: bool,
) ParseOutcome {
    const check_len = @min(buf.len, max_head_len);
    const maybe_end = findHeaderEnd(buf[0..check_len]);
    if (maybe_end == null) {
        if (buf.len >= max_head_len) return .{ .reject = .headers_too_large };
        // Reject obvious HTTP/2 connection preface immediately.
        if (buf.len >= 6 and std.mem.eql(u8, buf[0..6], "PRI * ")) {
            return .{ .reject = .close_silent };
        }
        return .incomplete;
    }

    const end = maybe_end.?;
    const head_len = end + 4;
    if (head_len > max_head_len) return .{ .reject = .headers_too_large };

    const head_bytes = buf[0..head_len];

    // Ultra-fast canonical path for standard keep-alive GET requests with only a Host header:
    // "GET /plaintext HTTP/1.1\r\nHost: ...\r\n\r\n" or "GET /document HTTP/1.1\r\nHost: ...\r\n\r\n"
    if (canonical_routes and head_len >= 32 and head_len <= 64) {
        if (std.mem.eql(u8, head_bytes[0..25], "GET /plaintext HTTP/1.1\r\n")) {
            if (isSingleHostHeaderOnly(head_bytes[25 .. head_len - 2])) {
                return .{ .fast_plaintext = .{ .head_len = head_len, .is_head = false } };
            }
        } else if (std.mem.eql(u8, head_bytes[0..24], "GET /document HTTP/1.1\r\n")) {
            if (isSingleHostHeaderOnly(head_bytes[24 .. head_len - 2])) {
                return .{ .fast_document = .{ .head_len = head_len, .is_head = false } };
            }
        }
    }

    // General-purpose fast path for any HTTP/1.1 GET request with a single Host header
    if (head_len >= 26 and head_len <= 128 and std.mem.eql(u8, head_bytes[0..5], "GET /")) {
        if (tryParseSimpleGet(head_bytes)) |fast_head| {
            return .{ .parsed = fast_head };
        }
    }

    // NUL bytes anywhere in the head are forbidden.
    if (std.mem.findScalar(u8, head_bytes, 0) != null) {
        return .{ .reject = .bad_request };
    }

    // Request line
    const req_line_end = std.mem.indexOfPosLinear(u8, head_bytes, 0, "\r\n") orelse
        return .{ .reject = .bad_request };
    const req_line = head_bytes[0..req_line_end];

    const sp1 = std.mem.findScalar(u8, req_line, ' ') orelse
        return .{ .reject = .bad_request };
    const method_tok = req_line[0..sp1];
    if (method_tok.len == 0) return .{ .reject = .bad_request };

    const rest1 = req_line[sp1 + 1 ..];
    const sp2 = std.mem.findScalar(u8, rest1, ' ') orelse
        return .{ .reject = .bad_request };
    const target = rest1[0..sp2];
    const version_tok = rest1[sp2 + 1 ..];

    if (target.len == 0 or target[0] != '/') {
        if (head_bytes.len >= 6 and std.mem.eql(u8, head_bytes[0..6], "PRI * ")) {
            return .{ .reject = .close_silent };
        }
        return .{ .reject = .bad_request };
    }
    if (version_tok.len != 8) {
        if (std.mem.findScalar(u8, version_tok, ' ') != null) {
            return .{ .reject = .bad_request };
        }
        return .{ .reject = .bad_request };
    }

    const ver_word = std.mem.readInt(u64, version_tok[0..8], .native);
    const version: Version = if (ver_word == http_1_1_word)
        .http_1_1
    else if (ver_word == http_1_0_word)
        .http_1_0
    else
        return .{ .reject = .bad_request };

    var method_unknown = false;
    const method: Method = switch (method_tok.len) {
        3 => if (std.mem.eql(u8, method_tok, "GET"))
            .GET
        else if (allow_extended_methods and std.mem.eql(u8, method_tok, "PUT"))
            .PUT
        else blk: {
            for (method_tok) |ch| if (!isTokenChar(ch)) return .{ .reject = .bad_request };
            method_unknown = true;
            break :blk .GET;
        },
        4 => if (std.mem.eql(u8, method_tok, "POST"))
            .POST
        else if (std.mem.eql(u8, method_tok, "HEAD"))
            .HEAD
        else blk: {
            for (method_tok) |ch| if (!isTokenChar(ch)) return .{ .reject = .bad_request };
            method_unknown = true;
            break :blk .GET;
        },
        5 => if (allow_extended_methods and std.mem.eql(u8, method_tok, "PATCH"))
            .PATCH
        else blk: {
            for (method_tok) |ch| if (!isTokenChar(ch)) return .{ .reject = .bad_request };
            method_unknown = true;
            break :blk .GET;
        },
        6 => if (allow_extended_methods and std.mem.eql(u8, method_tok, "DELETE"))
            .DELETE
        else blk: {
            for (method_tok) |ch| if (!isTokenChar(ch)) return .{ .reject = .bad_request };
            method_unknown = true;
            break :blk .GET;
        },
        7 => if (allow_extended_methods and std.mem.eql(u8, method_tok, "OPTIONS"))
            .OPTIONS
        else blk: {
            for (method_tok) |ch| if (!isTokenChar(ch)) return .{ .reject = .bad_request };
            method_unknown = true;
            break :blk .GET;
        },
        else => blk: {
            for (method_tok) |ch| {
                if (!isTokenChar(ch)) return .{ .reject = .bad_request };
            }
            method_unknown = true;
            break :blk .GET;
        },
    };

    var out: Head = .{
        .method = method,
        .target = target,
        .version = version,
        .keep_alive = (version == .http_1_1),
        .expect_continue = false,
        .body_kind = .none,
        .head_len = head_len,
    };

    var saw_host = false;
    var content_length: ?usize = null;
    var saw_transfer_encoding = false;
    var saw_close = false;

    var pos: usize = req_line_end + 2;
    while (pos < end) {
        const rel_end = std.mem.indexOfPosLinear(u8, head_bytes[pos..end], 0, "\r\n") orelse (end - pos);
        const line = head_bytes[pos .. pos + rel_end];
        pos += rel_end + 2;

        if (line.len == 0) break;
        // Obsolete line folding (obs-fold) MUST be rejected.
        if (line[0] == ' ' or line[0] == '\t') {
            return .{ .reject = .bad_request };
        }

        const colon = std.mem.findScalar(u8, line, ':') orelse
            return .{ .reject = .bad_request };
        const name = line[0..colon];
        if (name.len == 0) return .{ .reject = .bad_request };
        for (name) |ch| {
            if (!isTokenChar(ch)) return .{ .reject = .bad_request };
        }

        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (out.headers_len < max_headers) {
            out.headers_buf[out.headers_len] = .{ .name = name, .value = value };
            out.headers_len += 1;
        }

        // Dispatch by header name length first to avoid full case-insensitive comparisons
        switch (name.len) {
            4 => if (std.ascii.eqlIgnoreCase(name, "host")) {
                if (value.len == 0) return .{ .reject = .bad_request };
                for (value) |ch| {
                    if (ch <= ' ') return .{ .reject = .bad_request };
                }
                saw_host = true;
            },
            6 => if (std.ascii.eqlIgnoreCase(name, "expect")) {
                if (std.ascii.eqlIgnoreCase(value, "100-continue")) {
                    out.expect_continue = true;
                } else {
                    return .{ .reject = .expectation_failed };
                }
            },
            10 => if (std.ascii.eqlIgnoreCase(name, "connection")) {
                if (containsTokenIgnoreCase(value, "close")) {
                    saw_close = true;
                }
            },
            14 => if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                if (value.len == 0) return .{ .reject = .bad_request };
                for (value) |ch| {
                    if (ch < '0' or ch > '9') return .{ .reject = .bad_request };
                }
                const parsed_len = std.fmt.parseInt(usize, value, 10) catch
                    return .{ .reject = .payload_too_large };
                if (content_length) |prev| {
                    if (prev != parsed_len) return .{ .reject = .bad_request };
                } else {
                    content_length = parsed_len;
                }
            },
            17 => if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
                if (saw_transfer_encoding) return .{ .reject = .bad_request };
                if (!std.ascii.eqlIgnoreCase(value, "chunked")) {
                    return .{ .reject = .bad_request };
                }
                saw_transfer_encoding = true;
            },
            else => {},
        }
    }

    if (version == .http_1_1 and !saw_host) {
        return .{ .reject = .bad_request };
    }
    if (saw_transfer_encoding and content_length != null) {
        return .{ .reject = .bad_request };
    }

    if (saw_transfer_encoding) {
        out.body_kind = .chunked;
    } else if (content_length) |cl| {
        if (cl > max_body_len) return .{ .reject = .payload_too_large };
        out.body_kind = if (cl == 0) .none else .{ .content_length = cl };
    }

    if (version == .http_1_0 or saw_close) {
        out.keep_alive = false;
    }

    if (method_unknown) {
        // Only allow keep-alive on 405 when there is no body to desynchronize framing.
        if (out.body_kind != .none) return .{ .reject = .bad_request };
        return .{ .reject = .method_not_allowed };
    }

    return .{ .parsed = out };
}

inline fn isSingleHostHeaderOnly(hdr: []const u8) bool {
    if (hdr.len < 8) return false;
    const prefix = hdr[0..5];
    if (!(std.mem.eql(u8, prefix, "Host:") or std.mem.eql(u8, prefix, "host:"))) return false;
    if (!std.mem.endsWith(u8, hdr, "\r\n")) return false;
    const val = std.mem.trim(u8, hdr[5 .. hdr.len - 2], " \t");
    if (val.len == 0) return false;
    for (val) |ch| {
        if (ch <= ' ') return false;
    }
    return true;
}

inline fn tryParseSimpleGet(head_bytes: []const u8) ?Head {
    // Scan target after "GET " until ' '
    var i: usize = 4;
    while (i < head_bytes.len and head_bytes[i] > ' ') : (i += 1) {}
    if (i <= 4 or i + 11 > head_bytes.len) return null;
    if (!std.mem.eql(u8, head_bytes[i .. i + 11], " HTTP/1.1\r\n")) return null;

    const target = head_bytes[4..i];
    const hdr = head_bytes[i + 11 .. head_bytes.len - 2];
    if (hdr.len < 8) return null;
    if (!(std.mem.eql(u8, hdr[0..5], "Host:") or std.mem.eql(u8, hdr[0..5], "host:"))) return null;
    if (!std.mem.endsWith(u8, hdr, "\r\n")) return null;

    const val = std.mem.trim(u8, hdr[5 .. hdr.len - 2], " \t");
    if (val.len == 0) return null;
    for (val) |ch| {
        if (ch <= ' ') return null;
    }

    var out: Head = .{
        .method = .GET,
        .target = target,
        .version = .http_1_1,
        .keep_alive = true,
        .expect_continue = false,
        .body_kind = .none,
        .head_len = head_bytes.len,
        .headers_len = 1,
    };
    out.headers_buf[0] = .{ .name = hdr[0..4], .value = val };
    return out;
}

const token_table: [256]bool = blk: {
    var tbl = [_]bool{false} ** 256;
    for ('a'..'z' + 1) |c| tbl[c] = true;
    for ('A'..'Z' + 1) |c| tbl[c] = true;
    for ('0'..'9' + 1) |c| tbl[c] = true;
    for ("!#$%&'*+-.^_`|~") |c| tbl[c] = true;
    break :blk tbl;
};

inline fn isTokenChar(ch: u8) bool {
    return token_table[ch];
}

fn containsTokenIgnoreCase(haystack: []const u8, token: []const u8) bool {
    var it = std.mem.splitScalar(u8, haystack, ',');
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (std.ascii.eqlIgnoreCase(trimmed, token)) return true;
    }
    return false;
}

pub const ChunkOutcome = union(enum) {
    incomplete,
    complete: struct {
        consumed: usize,
        decoded_len: usize,
        trailer_start: usize = 0,
        trailer_end: usize = 0,
    },
    reject: Reject,
};

/// Decodes a chunked request body in `src` into `dst` (which may alias or be a
/// separate buffer) up to `max_body_len`, consuming trailing headers as well.
pub fn decodeChunked(src: []const u8, dst: []u8, max_body_len: usize) ChunkOutcome {
    var pos: usize = 0;
    var out_len: usize = 0;

    while (true) {
        const line_rel = std.mem.indexOfPosLinear(u8, src[pos..], 0, "\r\n") orelse
            return .incomplete;
        const size_line = src[pos .. pos + line_rel];
        if (size_line.len == 0) return .{ .reject = .bad_request };

        // Strip optional chunk extensions (;...)
        const semi = std.mem.findScalar(u8, size_line, ';') orelse size_line.len;
        const hex_part = size_line[0..semi];
        if (hex_part.len == 0) return .{ .reject = .bad_request };
        for (hex_part) |ch| {
            if (!std.ascii.isHex(ch)) return .{ .reject = .bad_request };
        }
        const chunk_len = std.fmt.parseInt(usize, hex_part, 16) catch
            return .{ .reject = .bad_request };

        pos += line_rel + 2;

        if (chunk_len == 0) {
            const trailer_start = pos;
            // Consume optional trailers until the blank line "\r\n".
            while (true) {
                if (pos + 2 > src.len) return .incomplete;
                if (src[pos] == '\r' and src[pos + 1] == '\n') {
                    const trailer_end = pos;
                    pos += 2;
                    return .{ .complete = .{
                        .consumed = pos,
                        .decoded_len = out_len,
                        .trailer_start = trailer_start,
                        .trailer_end = trailer_end,
                    } };
                }
                const tr_rel = std.mem.indexOfPosLinear(u8, src[pos..], 0, "\r\n") orelse
                    return .incomplete;
                const tr_line = src[pos .. pos + tr_rel];
                if (std.mem.findScalar(u8, tr_line, ':') == null) {
                    return .{ .reject = .bad_request };
                }
                pos += tr_rel + 2;
            }
        }

        if (out_len + chunk_len > max_body_len or out_len + chunk_len > dst.len) {
            return .{ .reject = .payload_too_large };
        }
        if (pos + chunk_len + 2 > src.len) return .incomplete;
        if (src[pos + chunk_len] != '\r' or src[pos + chunk_len + 1] != '\n') {
            return .{ .reject = .bad_request };
        }

        std.mem.copyForwards(u8, dst[out_len .. out_len + chunk_len], src[pos .. pos + chunk_len]);
        out_len += chunk_len;
        pos += chunk_len + 2;
    }
}

test "parseHead accepts canonical plaintext and document" {
    const req1 = "GET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n";
    switch (parseHead(req1, default_max_head_len, default_max_body_len)) {
        .fast_plaintext => |p| try std.testing.expectEqual(req1.len, p.head_len),
        else => return error.UnexpectedOutcome,
    }

    const req2 = "GET /document HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
    switch (parseHead(req2, default_max_head_len, default_max_body_len)) {
        .fast_document => |p| try std.testing.expectEqual(req2.len, p.head_len),
        else => return error.UnexpectedOutcome,
    }
}

test "parseHead rejects smuggling and malformed headers" {
    // Missing Host on HTTP/1.1
    const no_host = "GET /plaintext HTTP/1.1\r\nAccept: */*\r\n\r\n";
    try std.testing.expectEqual(
        ParseOutcome{ .reject = .bad_request },
        parseHead(no_host, default_max_head_len, default_max_body_len),
    );

    // Disagreeing Content-Length
    const disagree_cl =
        "POST /submit HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\nContent-Length: 8\r\n\r\n";
    try std.testing.expectEqual(
        ParseOutcome{ .reject = .bad_request },
        parseHead(disagree_cl, default_max_head_len, default_max_body_len),
    );

    // Content-Length + Transfer-Encoding together
    const cl_and_te =
        "POST /submit HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n";
    try std.testing.expectEqual(
        ParseOutcome{ .reject = .bad_request },
        parseHead(cl_and_te, default_max_head_len, default_max_body_len),
    );

    // Obsolete line folding
    const obs_fold = "GET / HTTP/1.1\r\nHost: a\r\n X-Folded: 1\r\n\r\n";
    try std.testing.expectEqual(
        ParseOutcome{ .reject = .bad_request },
        parseHead(obs_fold, default_max_head_len, default_max_body_len),
    );

    // Unsupported method with intact framing -> 405
    const delete_req = "DELETE /item HTTP/1.1\r\nHost: a\r\n\r\n";
    try std.testing.expectEqual(
        ParseOutcome{ .reject = .method_not_allowed },
        parseHead(delete_req, default_max_head_len, default_max_body_len),
    );

    // Oversized body -> 413
    const huge_body = "POST /item HTTP/1.1\r\nHost: a\r\nContent-Length: 1048577\r\n\r\n";
    try std.testing.expectEqual(
        ParseOutcome{ .reject = .payload_too_large },
        parseHead(huge_body, default_max_head_len, default_max_body_len),
    );
}

test "decodeChunked decodes payload and consumes trailers" {
    const raw = "5\r\nHello\r\n8\r\n, World!\r\n0\r\nX-Trailer: ignore-me\r\n\r\nNEXT";
    var dst: [64]u8 = undefined;
    switch (decodeChunked(raw, &dst, 1024)) {
        .complete => |c| {
            try std.testing.expectEqualStrings("Hello, World!", dst[0..c.decoded_len]);
            try std.testing.expectEqualStrings("NEXT", raw[c.consumed..]);
        },
        else => return error.UnexpectedChunkOutcome,
    }
}
