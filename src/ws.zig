const std = @import("std");
const conn = @import("conn.zig");

pub const guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const Error = error{ NeedMore, Protocol, NoSpace };

/// RFC 6455 opening handshake. `dst` must hold 28 bytes. Empty and over-long keys are refused.
pub fn acceptValue(key: []const u8, dst: []u8) ?[]const u8 {
    if (dst.len < 28 or key.len == 0 or key.len > 128) return null;
    var sum: [20]u8 = undefined;
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(key);
    hasher.update(guid);
    hasher.final(&sum);
    const out = std.base64.standard.Encoder.encode(dst[0..28], &sum);
    return out;
}

/// One client frame, unmasked in place. `payload` aliases `buf`.
pub const Frame = struct {
    opcode: u8,
    payload: []u8,
    consumed: usize,
};

/// Server frame. Opcode is the low nibble. The payload is not masked.
pub fn encodeServer(dst: []u8, opcode: u8, payload: []const u8) Error!usize {
    if (payload.len > 65535) return error.Protocol;
    const extra: usize = if (payload.len < 126) 0 else 2;
    const total = 2 + extra + payload.len;
    if (dst.len < total) return error.NoSpace;
    dst[0] = 0x80 | (opcode & 0x0f);
    var n: usize = 2;
    if (payload.len < 126) {
        dst[1] = @intCast(payload.len);
    } else {
        dst[1] = 126;
        std.mem.writeInt(u16, dst[2..4], @intCast(payload.len), .big);
        n = 4;
    }
    if (payload.len > 0) @memcpy(dst[n..][0..payload.len], payload);
    return n + payload.len;
}

/// A masked client frame. FIN is required. Fragmented messages are refused.
pub fn decodeClient(buf: []u8) Error!Frame {
    if (buf.len < 2) return error.NeedMore;
    const opcode = buf[0] & 0x0f;
    if (buf[0] & 0x80 == 0) return error.Protocol;
    if (buf[1] & 0x80 == 0) return error.Protocol;
    const len7: usize = buf[1] & 0x7f;
    var pos: usize = 2;
    const len: usize = if (len7 < 126) len7 else if (len7 == 126) blk: {
        if (buf.len < 4) return error.NeedMore;
        pos = 4;
        break :blk std.mem.readInt(u16, buf[2..4], .big);
    } else return error.Protocol;
    if (buf.len < pos + 4 + len) return error.NeedMore;
    const mask = buf[pos .. pos + 4];
    pos += 4;
    const payload = buf[pos .. pos + len];
    for (payload, 0..) |*b, i| b.* ^= mask[i % 4];
    return .{ .opcode = opcode, .payload = payload, .consumed = pos + len };
}

/// Reads complete client frames from `rbuf` and answers each one.
/// Text and binary bodies become `req.body`. Ping is a pong. Close ends the connection.
/// A partial frame stays in `rbuf`.
pub fn pump(
    rbuf: []u8,
    rlen: *usize,
    wbuf: []u8,
    wlen: *usize,
    path: []const u8,
    handler: conn.Handler,
) struct { keep_open: bool } {
    var cursor: usize = 0;
    var keep_open = true;
    while (cursor < rlen.*) {
        const got = decodeClient(rbuf[cursor..rlen.*]) catch |e| switch (e) {
            error.NeedMore => break,
            else => {
                keep_open = false;
                cursor = rlen.*;
                break;
            },
        };
        cursor += got.consumed;
        switch (got.opcode) {
            0x1, 0x2 => {
                var scratch: [512]u8 = undefined;
                var resp: conn.Response = undefined;
                resp.reset(&scratch);
                const req = conn.Request{
                    .method = .GET,
                    .target = path,
                    .version = .http_1_1,
                    .headers = &.{},
                    .body = got.payload,
                    .keep_alive = true,
                };
                handler(&req, &resp);
                if (resp.body.len > 0) {
                    const n = encodeServer(wbuf[wlen.*..], got.opcode, resp.body) catch {
                        keep_open = false;
                        break;
                    };
                    wlen.* += n;
                }
                if (resp.close) {
                    keep_open = false;
                    break;
                }
            },
            0x8 => {
                const n = encodeServer(wbuf[wlen.*..], 0x8, got.payload) catch 0;
                wlen.* += n;
                keep_open = false;
                break;
            },
            0x9 => {
                const n = encodeServer(wbuf[wlen.*..], 0xA, got.payload) catch {
                    keep_open = false;
                    break;
                };
                wlen.* += n;
            },
            0xA => {},
            else => {
                keep_open = false;
                break;
            },
        }
    }
    if (cursor > 0) {
        const remain = rlen.* - cursor;
        if (remain > 0) std.mem.copyForwards(u8, rbuf[0..remain], rbuf[cursor..rlen.*]);
        rlen.* = remain;
    }
    return .{ .keep_open = keep_open };
}

fn maskFrame(dst: []u8, opcode: u8, payload: []const u8, mask: [4]u8) usize {
    dst[0] = 0x80 | opcode;
    var n: usize = 2;
    if (payload.len < 126) {
        dst[1] = 0x80 | @as(u8, @intCast(payload.len));
    } else {
        dst[1] = 0x80 | 126;
        std.mem.writeInt(u16, dst[2..4], @intCast(payload.len), .big);
        n = 4;
    }
    @memcpy(dst[n..][0..4], &mask);
    n += 4;
    for (payload, 0..) |b, i| dst[n + i] = b ^ mask[i % 4];
    return n + payload.len;
}

test "rfc 6455 accept value" {
    var dst: [28]u8 = undefined;
    const got = acceptValue("dGhlIHNhbXBsZSBub25jZQ==", &dst).?;
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", got);
    try std.testing.expect(acceptValue("", &dst) == null);
}

test "masked text frame round trip and a pong" {
    var raw: [64]u8 = undefined;
    const n = maskFrame(&raw, 0x1, "hi", .{ 1, 2, 3, 4 });
    var rbuf: [64]u8 = undefined;
    @memcpy(rbuf[0..n], raw[0..n]);
    var rlen: usize = n;
    var wbuf: [64]u8 = undefined;
    var wlen: usize = 0;
    const Echo = struct {
        fn handle(req: *const conn.Request, resp: *conn.Response) void {
            resp.body = req.body;
        }
    };
    const step = pump(&rbuf, &rlen, &wbuf, &wlen, "/ws", Echo.handle);
    try std.testing.expect(step.keep_open);
    try std.testing.expectEqual(@as(usize, 0), rlen);
    try std.testing.expectEqual(@as(u8, 0x81), wbuf[0]);
    try std.testing.expectEqualStrings("hi", wbuf[2..4]);
    const frame = try decodeClient(&raw);
    try std.testing.expectEqualStrings("hi", frame.payload);

    var ping: [32]u8 = undefined;
    const pn = maskFrame(&ping, 0x9, "z", .{ 9, 9, 9, 9 });
    @memcpy(rbuf[0..pn], ping[0..pn]);
    rlen = pn;
    wlen = 0;
    const pong = pump(&rbuf, &rlen, &wbuf, &wlen, "/ws", Echo.handle);
    try std.testing.expect(pong.keep_open);
    try std.testing.expectEqual(@as(u8, 0x8A), wbuf[0]);
    try std.testing.expectEqual(@as(u8, 1), wbuf[1]);
    try std.testing.expectEqual(@as(u8, 'z'), wbuf[2]);
}
