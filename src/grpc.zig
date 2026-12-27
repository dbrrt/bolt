const std = @import("std");
const parse = @import("parse.zig");

pub const response_type = "application/grpc";
pub const status_name = "grpc-status";
pub const message_name = "grpc-message";

pub const Decoded = union(enum) {
    message: []const u8,
    grpc_status: u8,
};

/// `application/grpc` or `application/grpc+proto`, compared without regard to case.
pub fn isContentType(value: []const u8) bool {
    return std.ascii.eqlIgnoreCase(value, "application/grpc") or
        std.ascii.eqlIgnoreCase(value, "application/grpc+proto");
}

/// `/Service/Method`: two non-empty segments, no query, no third segment.
pub fn isCallPath(target: []const u8) bool {
    if (std.mem.findScalar(u8, target, '?') != null) return false;
    if (target.len < 4 or target[0] != '/') return false;
    const slash = std.mem.findScalarPos(u8, target, 1, '/') orelse return false;
    if (slash == 1 or slash + 1 >= target.len) return false;
    if (std.mem.findScalarPos(u8, target, slash + 1, '/') != null) return false;
    return true;
}

/// HTTP/2 requires a `te` token of `trailers`. HTTP/3 does not call this.
pub fn requestsTrailers(value: []const u8) bool {
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |part| {
        const token = std.mem.trim(u8, part, " \t");
        if (std.ascii.eqlIgnoreCase(token, "trailers")) return true;
    }
    return false;
}

pub fn findHeader(headers: []const parse.Header, name: []const u8) ?[]const u8 {
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    }
    return null;
}

/// Headers the gRPC response block must not repeat. Trailers carry the status names.
pub fn skipResponseHeader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "connection") or
        std.ascii.eqlIgnoreCase(name, "transfer-encoding") or
        std.ascii.eqlIgnoreCase(name, "keep-alive") or
        std.ascii.eqlIgnoreCase(name, "content-length") or
        std.ascii.eqlIgnoreCase(name, "content-type") or
        std.ascii.eqlIgnoreCase(name, status_name) or
        std.ascii.eqlIgnoreCase(name, message_name);
}

pub fn statusText(code: u8) []const u8 {
    return if (code == 8) "8" else if (code == 4) "4" else "13";
}

/// Codes 0 through 16 stay. Anything else becomes 13.
pub fn normalizeStatus(text: []const u8) []const u8 {
    const code = std.fmt.parseInt(u8, text, 10) catch return "13";
    if (code > 16) return "13";
    return switch (code) {
        0 => "0",
        1 => "1",
        2 => "2",
        3 => "3",
        4 => "4",
        5 => "5",
        6 => "6",
        7 => "7",
        8 => "8",
        9 => "9",
        10 => "10",
        11 => "11",
        12 => "12",
        13 => "13",
        14 => "14",
        15 => "15",
        16 => "16",
        else => "13",
    };
}

/// gRPC timeout: 1 to 8 digits and a unit `H`, `M`, `S`, `m`, `u`, or `n`.
pub fn parseTimeoutNs(text: []const u8) error{BadTimeout}!u64 {
    if (text.len < 2 or text.len > 9) return error.BadTimeout;
    const unit = text[text.len - 1];
    const digits = text[0 .. text.len - 1];
    if (digits.len == 0 or digits.len > 8) return error.BadTimeout;
    var value: u64 = 0;
    for (digits) |ch| {
        if (ch < '0' or ch > '9') return error.BadTimeout;
        value = value * 10 + (ch - '0');
    }
    const mul: u64 = switch (unit) {
        'H' => 3_600_000_000_000,
        'M' => 60_000_000_000,
        'S' => 1_000_000_000,
        'm' => 1_000_000,
        'u' => 1_000,
        'n' => 1,
        else => return error.BadTimeout,
    };
    return value *| mul;
}

pub fn timeoutExpired(text: []const u8, elapsed_ns: u64) error{BadTimeout}!bool {
    const limit = try parseTimeoutNs(text);
    return elapsed_ns >= limit;
}

pub const max_messages = 32;

pub const Many = union(enum) {
    messages: struct {
        items: [max_messages][]const u8,
        count: usize,
    },
    grpc_status: u8,
};

/// Zero or more uncompressed messages. A compressed flag is 13. More than 32 messages is 8.
pub fn decodeMany(body: []const u8, max_payload: usize, short_read: bool) Many {
    var items: [max_messages][]const u8 = undefined;
    var count: usize = 0;
    var off: usize = 0;
    var total: usize = 0;
    if (body.len == 0) return .{ .grpc_status = 13 };
    while (off < body.len) {
        if (body.len - off < 5) return .{ .grpc_status = 13 };
        if (body[off] != 0) return .{ .grpc_status = 13 };
        const declared: usize = std.mem.readInt(u32, body[off + 1 ..][0..4], .big);
        if (declared > max_payload or total + declared > max_payload) return .{ .grpc_status = 8 };
        if (short_read or body.len - off - 5 < declared) return .{ .grpc_status = 13 };
        if (count >= max_messages) return .{ .grpc_status = 8 };
        items[count] = body[off + 5 ..][0..declared];
        count += 1;
        total += declared;
        off += 5 + declared;
    }
    return .{ .messages = .{ .items = items, .count = count } };
}

/// One uncompressed prefix. `short_read` means the stored bytes stopped at the cap.
/// A declared length past `max_payload` is status 8. Any other framing failure is 13.
pub fn decode(body: []const u8, max_payload: usize, short_read: bool) Decoded {
    if (body.len < 5 or body[0] != 0) return .{ .grpc_status = 13 };
    const declared: usize = std.mem.readInt(u32, body[1..5], .big);
    if (declared > max_payload) return .{ .grpc_status = 8 };
    if (short_read or body.len - 5 != declared) return .{ .grpc_status = 13 };
    return .{ .message = body[5 .. 5 + declared] };
}

pub fn writePrefix(dst: *[5]u8, payload_len: usize) void {
    dst[0] = 0;
    std.mem.writeInt(u32, dst[1..5], @intCast(payload_len), .big);
}

pub fn nowNs() u64 {
    var ts: std.posix.timespec = undefined;
    if (std.posix.errno(std.posix.system.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) return 0;
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

/// Gzip stored-block encode. Valid gzip, no C library.
pub fn gzipCompress(src: []const u8, dst: []u8) error{NoSpace}!usize {
    if (dst.len < 18 + src.len + 5) return error.NoSpace;
    const header = [_]u8{ 0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03 };
    @memcpy(dst[0..10], &header);
    var n: usize = 10;
    var off: usize = 0;
    while (true) {
        const chunk = @min(src.len - off, 65535);
        const last = off + chunk == src.len;
        if (n + 5 + chunk + 8 > dst.len) return error.NoSpace;
        dst[n] = if (last) 0x01 else 0x00;
        n += 1;
        std.mem.writeInt(u16, dst[n..][0..2], @intCast(chunk), .little);
        std.mem.writeInt(u16, dst[n + 2 ..][0..2], @intCast(~@as(u16, @intCast(chunk))), .little);
        n += 4;
        if (chunk > 0) @memcpy(dst[n..][0..chunk], src[off..][0..chunk]);
        n += chunk;
        off += chunk;
        if (last) break;
    }
    const crc = std.hash.Crc32.hash(src);
    std.mem.writeInt(u32, dst[n..][0..4], crc, .little);
    std.mem.writeInt(u32, dst[n + 4 ..][0..4], @intCast(src.len), .little);
    return n + 8;
}

pub fn gzipDecompress(src: []const u8, dst: []u8) error{ BadGzip, NoSpace }!usize {
    const flate = std.compress.flate;
    var reader: std.Io.Reader = .fixed(src);
    var window: [flate.max_window_len]u8 = undefined;
    var decompress: flate.Decompress = .init(&reader, .gzip, &window);
    var writer: std.Io.Writer = .fixed(dst);
    _ = decompress.reader.streamRemaining(&writer) catch return error.BadGzip;
    return writer.end;
}

test "content type, path, and trailers" {
    try std.testing.expect(isContentType("application/grpc"));
    try std.testing.expect(isContentType("application/grpc+proto"));
    try std.testing.expect(isContentType("APPLICATION/GRPC"));
    try std.testing.expect(!isContentType("application/grpc+json"));
    try std.testing.expect(!isContentType("application/grpc-web"));
    try std.testing.expect(isCallPath("/Echo/Once"));
    try std.testing.expect(!isCallPath("/Echo"));
    try std.testing.expect(!isCallPath("/Echo/Once/More"));
    try std.testing.expect(!isCallPath("/Echo/Once?x=1"));
    try std.testing.expect(!isCallPath("/Echo/"));
    try std.testing.expect(!isCallPath("//Once"));
    try std.testing.expect(!isCallPath("Echo/Once"));
    try std.testing.expect(requestsTrailers("trailers"));
    try std.testing.expect(requestsTrailers("trailers, deflate"));
    try std.testing.expect(!requestsTrailers("deflate"));
}

test "one prefix, a zero-length message, and the refusal statuses" {
    var raw: [16]u8 = undefined;
    writePrefix(raw[0..5], 4);
    @memcpy(raw[5..9], "ping");
    switch (decode(raw[0..9], 8, false)) {
        .message => |m| try std.testing.expectEqualStrings("ping", m),
        .grpc_status => try std.testing.expect(false),
    }
    writePrefix(raw[0..5], 0);
    switch (decode(raw[0..5], 8, false)) {
        .message => |m| try std.testing.expectEqual(@as(usize, 0), m.len),
        .grpc_status => try std.testing.expect(false),
    }
    switch (decode(raw[0..4], 8, false)) {
        .grpc_status => |s| try std.testing.expectEqual(@as(u8, 13), s),
        .message => try std.testing.expect(false),
    }
    raw[0] = 1;
    writePrefix(raw[0..5], 1);
    raw[0] = 1;
    raw[5] = 'a';
    switch (decode(raw[0..6], 8, false)) {
        .grpc_status => |s| try std.testing.expectEqual(@as(u8, 13), s),
        .message => try std.testing.expect(false),
    }
    writePrefix(raw[0..5], 1);
    @memcpy(raw[5..7], "ab");
    switch (decode(raw[0..7], 8, false)) {
        .grpc_status => |s| try std.testing.expectEqual(@as(u8, 13), s),
        .message => try std.testing.expect(false),
    }
    writePrefix(raw[0..5], 4);
    raw[5] = 'a';
    switch (decode(raw[0..6], 8, false)) {
        .grpc_status => |s| try std.testing.expectEqual(@as(u8, 13), s),
        .message => try std.testing.expect(false),
    }
    writePrefix(raw[0..5], 9);
    switch (decode(raw[0..5], 8, true)) {
        .grpc_status => |s| try std.testing.expectEqual(@as(u8, 8), s),
        .message => try std.testing.expect(false),
    }
    writePrefix(raw[0..5], 4);
    @memcpy(raw[5..9], "ping");
    switch (decode(raw[0..9], 4, false)) {
        .message => |m| try std.testing.expectEqual(@as(usize, 4), m.len),
        .grpc_status => try std.testing.expect(false),
    }
    switch (decode(raw[0..9], 4, true)) {
        .grpc_status => |s| try std.testing.expectEqual(@as(u8, 13), s),
        .message => try std.testing.expect(false),
    }
}
