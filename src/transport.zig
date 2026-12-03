const std = @import("std");
const posix = std.posix;

/// RFC 9113 §3.4 HTTP/2 client connection preface (24 octets).
pub const h2_connection_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";

/// RFC 9113 §6.5.2 initial SETTINGS_MAX_FRAME_SIZE (2^14 = 16,384 octets).
pub const default_max_frame_size: u24 = 16_384;

/// RFC 9113 §6.5.2 maximum allowable SETTINGS_MAX_FRAME_SIZE (2^24 - 1 = 16,777,215 octets).
pub const max_allowable_frame_size: u24 = 16_777_215;

pub const ProtocolKind = enum {
    incomplete,
    http_1_x,
    http_2_preface,
    tls_client_hello,
};

/// Classifies the initial bytes on a connection without allocating or mutating state.
pub inline fn detectProtocolPreface(bytes: []const u8) ProtocolKind {
    if (bytes.len == 0) return .incomplete;

    // TLS record layer ContentType.handshake (0x16) + legacy_record_version (0x03, 0x01..0x04)
    if (bytes[0] == 0x16) {
        if (bytes.len < 3) return .incomplete;
        if (bytes[1] == 0x03 and bytes[2] >= 0x01 and bytes[2] <= 0x04) {
            return .tls_client_hello;
        }
    }

    // Check against RFC 9113 24-byte connection preface
    if (std.mem.startsWith(u8, h2_connection_preface, bytes)) {
        if (bytes.len < h2_connection_preface.len) return .incomplete;
        return .http_2_preface;
    }
    if (bytes.len >= h2_connection_preface.len and
        std.mem.eql(u8, bytes[0..h2_connection_preface.len], h2_connection_preface))
    {
        return .http_2_preface;
    }

    return .http_1_x;
}

/// RFC 9113 §6 HTTP/2 standard frame type registry.
pub const FrameType = enum(u8) {
    data = 0x0,
    headers = 0x1,
    priority = 0x2,
    rst_stream = 0x3,
    settings = 0x4,
    push_promise = 0x5,
    ping = 0x6,
    goaway = 0x7,
    window_update = 0x8,
    continuation = 0x9,
    _,
};

/// RFC 9113 §4.1 9-octet HTTP/2 Frame Header.
pub const FrameHeader = struct {
    length: u24,
    frame_type: FrameType,
    flags: u8,
    stream_id: u31,

    pub const encoded_len: usize = 9;

    pub inline fn decode(buf: []const u8) ?FrameHeader {
        if (buf.len < encoded_len) return null;
        const len_hi: u24 = @as(u24, buf[0]) << 16;
        const len_mid: u24 = @as(u24, buf[1]) << 8;
        const len_lo: u24 = @as(u24, buf[2]);
        const raw_stream = std.mem.readInt(u32, buf[5..9], .big);
        return .{
            .length = len_hi | len_mid | len_lo,
            .frame_type = @enumFromInt(buf[3]),
            .flags = buf[4],
            .stream_id = @truncate(raw_stream & 0x7FFF_FFFF),
        };
    }

    pub inline fn encode(self: FrameHeader, out: *[encoded_len]u8) void {
        out[0] = @intCast((self.length >> 16) & 0xFF);
        out[1] = @intCast((self.length >> 8) & 0xFF);
        out[2] = @intCast(self.length & 0xFF);
        out[3] = @intFromEnum(self.frame_type);
        out[4] = self.flags;
        std.mem.writeInt(u32, out[5..9], @as(u32, self.stream_id), .big);
    }
};

pub const IoOutcome = union(enum) {
    bytes: usize,
    would_block,
    eof,
    failed,
};

/// Zero-overhead comptime cleartext POSIX socket transport.
pub const CleartextTransport = struct {
    fd: posix.fd_t,

    pub inline fn read(self: CleartextTransport, dst: []u8) IoOutcome {
        const rc = posix.system.read(self.fd, dst.ptr, dst.len);
        return switch (posix.errno(rc)) {
            .SUCCESS => blk: {
                const n: usize = @intCast(rc);
                break :blk if (n == 0) .eof else .{ .bytes = n };
            },
            .AGAIN => .would_block,
            else => .failed,
        };
    }

    pub inline fn write(self: CleartextTransport, src: []const u8) IoOutcome {
        const rc = posix.system.write(self.fd, src.ptr, src.len);
        return switch (posix.errno(rc)) {
            .SUCCESS => .{ .bytes = @intCast(rc) },
            .AGAIN => .would_block,
            else => .failed,
        };
    }

    pub inline fn writev(self: CleartextTransport, head: []const u8, body: []const u8) IoOutcome {
        var iov = [2]posix.iovec_const{
            .{ .base = head.ptr, .len = head.len },
            .{ .base = body.ptr, .len = body.len },
        };
        const rc = posix.system.writev(self.fd, &iov, 2);
        return switch (posix.errno(rc)) {
            .SUCCESS => .{ .bytes = @intCast(rc) },
            .AGAIN => .would_block,
            else => .failed,
        };
    }
};

/// Deterministic in-memory transport implementing the same comptime Transport
/// interface as `CleartextTransport` for zero-socket protocol/TLS framing tests.
pub const BufferTransport = struct {
    rx: []const u8,
    rx_pos: usize = 0,
    tx: []u8,
    tx_pos: usize = 0,

    pub inline fn read(self: *BufferTransport, dst: []u8) IoOutcome {
        if (self.rx_pos >= self.rx.len) return .eof;
        const avail = self.rx.len - self.rx_pos;
        const n = @min(avail, dst.len);
        @memcpy(dst[0..n], self.rx[self.rx_pos .. self.rx_pos + n]);
        self.rx_pos += n;
        return .{ .bytes = n };
    }

    pub inline fn write(self: *BufferTransport, src: []const u8) IoOutcome {
        if (self.tx_pos + src.len > self.tx.len) return .would_block;
        @memcpy(self.tx[self.tx_pos .. self.tx_pos + src.len], src);
        self.tx_pos += src.len;
        return .{ .bytes = src.len };
    }

    pub inline fn writev(self: *BufferTransport, head: []const u8, body: []const u8) IoOutcome {
        const total = head.len + body.len;
        if (self.tx_pos + total > self.tx.len) return .would_block;
        @memcpy(self.tx[self.tx_pos .. self.tx_pos + head.len], head);
        self.tx_pos += head.len;
        @memcpy(self.tx[self.tx_pos .. self.tx_pos + body.len], body);
        self.tx_pos += body.len;
        return .{ .bytes = total };
    }

    pub fn written(self: *const BufferTransport) []const u8 {
        return self.tx[0..self.tx_pos];
    }
};

test "Transport preface classification and RFC 9113 FrameHeader round-trip" {
    try std.testing.expectEqual(ProtocolKind.incomplete, detectProtocolPreface("PRI * "));
    try std.testing.expectEqual(ProtocolKind.http_2_preface, detectProtocolPreface(h2_connection_preface));
    try std.testing.expectEqual(ProtocolKind.tls_client_hello, detectProtocolPreface(&.{ 0x16, 0x03, 0x03, 0x00, 0x05 }));
    try std.testing.expectEqual(ProtocolKind.http_1_x, detectProtocolPreface("GET /plaintext HTTP/1.1\r\n"));

    const orig: FrameHeader = .{
        .length = 16_384,
        .frame_type = .headers,
        .flags = 0x05, // END_STREAM | END_HEADERS
        .stream_id = 1,
    };
    var wire: [FrameHeader.encoded_len]u8 = undefined;
    orig.encode(&wire);

    // Set reserved high bit on wire and verify decode masks it off per RFC 9113 §4.1
    wire[5] |= 0x80;
    const decoded = FrameHeader.decode(&wire).?;
    try std.testing.expectEqual(orig.length, decoded.length);
    try std.testing.expectEqual(orig.frame_type, decoded.frame_type);
    try std.testing.expectEqual(orig.flags, decoded.flags);
    try std.testing.expectEqual(orig.stream_id, decoded.stream_id);

    var tx_buf: [64]u8 = undefined;
    var bt: BufferTransport = .{ .rx = "ping", .tx = &tx_buf };
    var rx_out: [16]u8 = undefined;
    switch (bt.read(&rx_out)) {
        .bytes => |n| try std.testing.expectEqualStrings("ping", rx_out[0..n]),
        else => return error.UnexpectedIoOutcome,
    }
    switch (bt.writev("HTTP/1.1 200 OK\r\n\r\n", "pong")) {
        .bytes => |n| try std.testing.expectEqual(@as(usize, 23), n),
        else => return error.UnexpectedIoOutcome,
    }
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\n\r\npong", bt.written());
}
