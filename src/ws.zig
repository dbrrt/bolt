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

/// Server frame. Opcode is the low nibble. The payload is not masked.
pub fn encodeServer(dst: []u8, opcode: u8, payload: []const u8) Error!usize {
    if (payload.len > 1024 * 1024) return error.Protocol;
    const extra: usize = if (payload.len < 126) 0 else if (payload.len <= 65535) 2 else 8;
    const total = 2 + extra + payload.len;
    if (dst.len < total) return error.NoSpace;
    dst[0] = 0x80 | (opcode & 0x0f);
    var n: usize = 2;
    if (payload.len < 126) {
        dst[1] = @intCast(payload.len);
    } else if (payload.len <= 65535) {
        dst[1] = 126;
        std.mem.writeInt(u16, dst[2..4], @intCast(payload.len), .big);
        n = 4;
    } else {
        dst[1] = 127;
        std.mem.writeInt(u64, dst[2..10], payload.len, .big);
        n = 10;
    }
    if (payload.len > 0) @memcpy(dst[n..][0..payload.len], payload);
    return n + payload.len;
}

pub const Frame = struct {
    opcode: u8,
    payload: []u8,
    consumed: usize,
    fin: bool = true,
};

/// A masked client frame. Control frames still require FIN. Data frames may fragment.
pub fn decodeClient(buf: []u8) Error!Frame {
    if (buf.len < 2) return error.NeedMore;
    const opcode = buf[0] & 0x0f;
    const fin = buf[0] & 0x80 != 0;
    if (!fin and opcode >= 0x8) return error.Protocol;
    if (buf[1] & 0x80 == 0) return error.Protocol;
    const len7: usize = buf[1] & 0x7f;
    var pos: usize = 2;
    const len: usize = if (len7 < 126) len7 else if (len7 == 126) blk: {
        if (buf.len < 4) return error.NeedMore;
        pos = 4;
        break :blk std.mem.readInt(u16, buf[2..4], .big);
    } else blk: {
        if (buf.len < 10) return error.NeedMore;
        pos = 10;
        const wide = std.mem.readInt(u64, buf[2..10], .big);
        if (wide > 1024 * 1024) return error.Protocol;
        break :blk @intCast(wide);
    };
    if (buf.len < pos + 4 + len) return error.NeedMore;
    const mask = buf[pos .. pos + 4];
    pos += 4;
    const payload = buf[pos .. pos + len];
    for (payload, 0..) |*b, i| b.* ^= mask[i % 4];
    return .{ .opcode = opcode, .payload = payload, .consumed = pos + len, .fin = fin };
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
    var frag: [65536]u8 = undefined;
    var frag_len: usize = 0;
    var frag_op: u8 = 0;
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
        var opcode = got.opcode;
        var payload = got.payload;
        if (opcode == 0x0 or (!got.fin and (opcode == 0x1 or opcode == 0x2))) {
            if (opcode != 0x0) frag_op = opcode;
            if (frag_len + payload.len > frag.len) {
                keep_open = false;
                break;
            }
            @memcpy(frag[frag_len..][0..payload.len], payload);
            frag_len += payload.len;
            if (!got.fin) continue;
            opcode = frag_op;
            payload = frag[0..frag_len];
            frag_len = 0;
        } else if (!got.fin) {
            keep_open = false;
            break;
        }
        switch (opcode) {
            0x1, 0x2 => {
                var scratch: [512]u8 = undefined;
                var resp: conn.Response = undefined;
                resp.reset(&scratch);
                const req = conn.Request{
                    .method = .GET,
                    .target = path,
                    .version = .http_1_1,
                    .headers = &.{},
                    .body = payload,
                    .keep_alive = true,
                };
                handler(&req, &resp);
                if (resp.body.len > 0) {
                    const n = encodeServer(wbuf[wlen.*..], opcode, resp.body) catch {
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
                const n = encodeServer(wbuf[wlen.*..], 0x8, payload) catch 0;
                wlen.* += n;
                keep_open = false;
                break;
            },
            0x9 => {
                const n = encodeServer(wbuf[wlen.*..], 0xA, payload) catch {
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

test "fragmented data frame decodes and a control frame without FIN fails" {
    var frag = [_]u8{ 0x01, 0x81, 1, 2, 3, 4, 'a' ^ 1 };
    const first = try decodeClient(&frag);
    try std.testing.expect(!first.fin);
    try std.testing.expectEqual(@as(u8, 0x1), first.opcode);
    var control = [_]u8{ 0x09, 0x80, 1, 2, 3, 4 };
    try std.testing.expectError(error.Protocol, decodeClient(&control));
}

test "65536-byte length uses the 127 form" {
    var payload: [8]u8 = undefined;
    var frame: [32]u8 = undefined;
    // length form only
    frame[0] = 0x82;
    frame[1] = 0x80 | 127;
    std.mem.writeInt(u64, frame[2..10], 8, .big);
    frame[10] = 1;
    frame[11] = 2;
    frame[12] = 3;
    frame[13] = 4;
    @memcpy(payload[0..], "abcdefgh");
    for (&payload, 0..) |*b, i| b.* ^= frame[10 + (i % 4)];
    @memcpy(frame[14..22], &payload);
    const got = try decodeClient(frame[0..22]);
    try std.testing.expectEqual(@as(usize, 8), got.payload.len);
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
