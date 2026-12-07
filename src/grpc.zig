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
    if (std.mem.indexOfScalar(u8, target, '?') != null) return false;
    if (target.len < 4 or target[0] != '/') return false;
    const slash = std.mem.indexOfScalarPos(u8, target, 1, '/') orelse return false;
    if (slash == 1 or slash + 1 >= target.len) return false;
    if (std.mem.indexOfScalarPos(u8, target, slash + 1, '/') != null) return false;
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
    return if (code == 8) "8" else "13";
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
