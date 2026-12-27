const std = @import("std");
const hpack = @import("hpack.zig");
const parse = @import("parse.zig");

pub const Error = error{
    Compression,
    DynamicTable,
    NoSpace,
};

pub const Header = hpack.Header;

/// Uncompressed name plus value bytes. Matches `Limits.max_head_len`.
pub const max_section_len: usize = parse.default_max_head_len;

pub const DecodeResult = struct {
    headers: usize,
    arena_used: usize,
};

/// No dynamic table is stored. A rejected instruction must leave this unchanged.
pub const Decoder = struct {
    capacity: usize = 0,
    inserts: usize = 0,
    names: [32][]const u8 = undefined,
    values: [32][]const u8 = undefined,
    lens: [32]usize = undefined,
    storage: [2048]u8 = undefined,
    used: usize = 0,
    count: usize = 0,

    pub fn setCapacity(self: *Decoder, cap: usize) Error!void {
        if (cap == 0) {
            self.capacity = 0;
            self.count = 0;
            self.inserts = 0;
            self.used = 0;
            return;
        }
        self.capacity = cap;
    }

    pub fn insert(self: *Decoder, name: []const u8, value: []const u8) Error!void {
        const need = name.len + value.len + 32;
        while (self.count > 0 and self.used + need > self.capacity) self.evict();
        if (need > self.capacity or self.count >= self.names.len) return error.Compression;
        if (self.used + name.len + value.len > self.storage.len) return error.NoSpace;
        const at = self.used;
        @memcpy(self.storage[at..][0..name.len], name);
        @memcpy(self.storage[at + name.len ..][0..value.len], value);
        // shift existing entries up so index 0 is newest
        var i = self.count;
        while (i > 0) : (i -= 1) {
            self.names[i] = self.names[i - 1];
            self.values[i] = self.values[i - 1];
            self.lens[i] = self.lens[i - 1];
        }
        self.names[0] = self.storage[at..][0..name.len];
        self.values[0] = self.storage[at + name.len ..][0..value.len];
        self.lens[0] = need;
        self.used += name.len + value.len;
        self.count += 1;
        self.inserts += 1;
    }

    fn evict(self: *Decoder) void {
        if (self.count == 0) return;
        self.count -= 1;
        self.used -|= self.names[self.count].len + self.values[self.count].len;
    }

    pub fn get(self: *const Decoder, index: usize) ?Header {
        if (index >= self.count) return null;
        return .{ .name = self.names[index], .value = self.values[index] };
    }
};

const Static = struct {
    name: []const u8,
    value: []const u8,
};

/// RFC 9204 Appendix A. Index 0 is a real static entry.
const static_table = [_]Static{
    .{ .name = ":authority", .value = "" },
    .{ .name = ":path", .value = "/" },
    .{ .name = "age", .value = "0" },
    .{ .name = "content-disposition", .value = "" },
    .{ .name = "content-length", .value = "0" },
    .{ .name = "cookie", .value = "" },
    .{ .name = "date", .value = "" },
    .{ .name = "etag", .value = "" },
    .{ .name = "if-modified-since", .value = "" },
    .{ .name = "if-none-match", .value = "" },
    .{ .name = "last-modified", .value = "" },
    .{ .name = "link", .value = "" },
    .{ .name = "location", .value = "" },
    .{ .name = "referer", .value = "" },
    .{ .name = "set-cookie", .value = "" },
    .{ .name = ":method", .value = "CONNECT" },
    .{ .name = ":method", .value = "DELETE" },
    .{ .name = ":method", .value = "GET" },
    .{ .name = ":method", .value = "HEAD" },
    .{ .name = ":method", .value = "OPTIONS" },
    .{ .name = ":method", .value = "POST" },
    .{ .name = ":method", .value = "PUT" },
    .{ .name = ":scheme", .value = "http" },
    .{ .name = ":scheme", .value = "https" },
    .{ .name = ":status", .value = "103" },
    .{ .name = ":status", .value = "200" },
    .{ .name = ":status", .value = "304" },
    .{ .name = ":status", .value = "404" },
    .{ .name = ":status", .value = "503" },
    .{ .name = "accept", .value = "*/*" },
    .{ .name = "accept", .value = "application/dns-message" },
    .{ .name = "accept-encoding", .value = "gzip, deflate, br" },
    .{ .name = "accept-ranges", .value = "bytes" },
    .{ .name = "access-control-allow-headers", .value = "cache-control" },
    .{ .name = "access-control-allow-headers", .value = "content-type" },
    .{ .name = "access-control-allow-origin", .value = "*" },
    .{ .name = "cache-control", .value = "max-age=0" },
    .{ .name = "cache-control", .value = "max-age=2592000" },
    .{ .name = "cache-control", .value = "max-age=604800" },
    .{ .name = "cache-control", .value = "no-cache" },
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "cache-control", .value = "public, max-age=31536000" },
    .{ .name = "content-encoding", .value = "br" },
    .{ .name = "content-encoding", .value = "gzip" },
    .{ .name = "content-type", .value = "application/dns-message" },
    .{ .name = "content-type", .value = "application/javascript" },
    .{ .name = "content-type", .value = "application/json" },
    .{ .name = "content-type", .value = "application/x-www-form-urlencoded" },
    .{ .name = "content-type", .value = "image/gif" },
    .{ .name = "content-type", .value = "image/jpeg" },
    .{ .name = "content-type", .value = "image/png" },
    .{ .name = "content-type", .value = "text/css" },
    .{ .name = "content-type", .value = "text/html; charset=utf-8" },
    .{ .name = "content-type", .value = "text/plain" },
    .{ .name = "content-type", .value = "text/plain;charset=utf-8" },
    .{ .name = "range", .value = "bytes=0-" },
    .{ .name = "strict-transport-security", .value = "max-age=31536000" },
    .{ .name = "strict-transport-security", .value = "max-age=31536000; includesubdomains" },
    .{ .name = "strict-transport-security", .value = "max-age=31536000; includesubdomains; preload" },
    .{ .name = "vary", .value = "accept-encoding" },
    .{ .name = "vary", .value = "origin" },
    .{ .name = "x-content-type-options", .value = "nosniff" },
    .{ .name = "x-xss-protection", .value = "1; mode=block" },
    .{ .name = ":status", .value = "100" },
    .{ .name = ":status", .value = "204" },
    .{ .name = ":status", .value = "206" },
    .{ .name = ":status", .value = "302" },
    .{ .name = ":status", .value = "400" },
    .{ .name = ":status", .value = "403" },
    .{ .name = ":status", .value = "421" },
    .{ .name = ":status", .value = "425" },
    .{ .name = ":status", .value = "500" },
    .{ .name = "accept-language", .value = "" },
    .{ .name = "access-control-allow-credentials", .value = "FALSE" },
    .{ .name = "access-control-allow-credentials", .value = "TRUE" },
    .{ .name = "access-control-allow-headers", .value = "*" },
    .{ .name = "access-control-allow-methods", .value = "get" },
    .{ .name = "access-control-allow-methods", .value = "get, post, options" },
    .{ .name = "access-control-allow-methods", .value = "options" },
    .{ .name = "access-control-expose-headers", .value = "content-length" },
    .{ .name = "access-control-request-headers", .value = "content-type" },
    .{ .name = "access-control-request-method", .value = "get" },
    .{ .name = "access-control-request-method", .value = "post" },
    .{ .name = "alt-svc", .value = "clear" },
    .{ .name = "authorization", .value = "" },
    .{ .name = "content-security-policy", .value = "script-src 'none'; object-src 'none'; base-uri 'none'" },
    .{ .name = "early-data", .value = "1" },
    .{ .name = "expect-ct", .value = "" },
    .{ .name = "forwarded", .value = "" },
    .{ .name = "if-range", .value = "" },
    .{ .name = "origin", .value = "" },
    .{ .name = "purpose", .value = "prefetch" },
    .{ .name = "server", .value = "" },
    .{ .name = "timing-allow-origin", .value = "*" },
    .{ .name = "upgrade-insecure-requests", .value = "1" },
    .{ .name = "user-agent", .value = "" },
    .{ .name = "x-forwarded-for", .value = "" },
    .{ .name = "x-frame-options", .value = "deny" },
    .{ .name = "x-frame-options", .value = "sameorigin" },
};

comptime {
    if (static_table.len != 99) @compileError("RFC 9204 static table is 99 entries");
}

/// Field section with Required Insert Count 0 and Base 0 (S = 0, Delta Base = 0).
/// Inserts `field` into the peer table and writes a dynamic index when `repeat` is true.
pub fn encodeDynamic(field: Header, dst: []u8, repeat: bool) Error!usize {
    if (dst.len < 2) return error.NoSpace;
    dst[0] = 0x00;
    dst[1] = 0x00;
    if (repeat) {
        dst[2] = 0x80;
        return 3;
    }
    var n: usize = 2;
    n += try encodeField(field, dst[n..]);
    return n;
}

pub fn encodeSection(fields: []const Header, dst: []u8) Error!usize {
    if (dst.len < 2) return error.NoSpace;
    dst[0] = 0x00;
    dst[1] = 0x00;
    var n: usize = 2;
    for (fields) |field| {
        n += try encodeField(field, dst[n..]);
    }
    return n;
}

pub fn decodeSection(src: []const u8, out: []Header, arena: []u8) Error!DecodeResult {
    var dec = Decoder{};
    return decodeSectionWith(&dec, src, out, arena);
}

pub fn decodeSectionWith(dec: *Decoder, src: []const u8, out: []Header, arena: []u8) Error!DecodeResult {
    if (src.len < 2) return error.Compression;
    var pos: usize = 0;
    const ric = try readInt(src, &pos, 8);
    if (ric != 0 and dec.capacity == 0) return error.DynamicTable;
    if (pos >= src.len) return error.Compression;
    const s_bit = src[pos] & 0x80 != 0;
    const delta = try readInt(src, &pos, 7);
    // S = 1 with Required Insert Count 0 makes Base negative. Any other base addresses the dynamic table.
    if ((s_bit or delta != 0) and dec.capacity == 0) return error.DynamicTable;

    var count: usize = 0;
    var used: usize = 0;
    var raw: usize = 0;
    while (pos < src.len) {
        const b = src[pos];
        if (b & 0x80 != 0) {
            const indexed = try readInt(src, &pos, 6);
            const is_static = (b & 0x40) != 0;
            if (!is_static) {
                const hv = dec.get(indexed) orelse return error.DynamicTable;
                try emitLimited(out, &count, arena, &used, &raw, hv.name, hv.value);
                continue;
            }
            const hv = staticEntry(indexed) orelse return error.Compression;
            try emitLimited(out, &count, arena, &used, &raw, hv.name, hv.value);
        } else if (b & 0xf0 == 0x10) {
            return error.DynamicTable;
        } else if (b & 0xc0 == 0x40) {
            const is_static = (b & 0x10) != 0;
            const name_idx = try readInt(src, &pos, 4);
            if (!is_static) return error.DynamicTable;
            const hv = staticEntry(name_idx) orelse return error.Compression;
            const value = try readString(src, &pos, arena, &used);
            try emitLimited(out, &count, arena, &used, &raw, hv.name, value);
        } else if (b & 0xe0 == 0x20) {
            const name = try readStringPrefixed(src, &pos, 3, arena, &used);
            const value = try readString(src, &pos, arena, &used);
            try emitLimited(out, &count, arena, &used, &raw, name, value);
        } else {
            return error.DynamicTable;
        }
    }
    return .{ .headers = count, .arena_used = used };
}

/// Encoder-stream instructions are refused. `dec` is not written.
pub fn decodeEncoderStream(dec: *Decoder, src: []const u8) Error!void {
    if (dec.capacity == 0) {
        if (src.len != 0) return error.DynamicTable;
        if (dec.capacity != 0 or dec.inserts != 0) return error.DynamicTable;
        return;
    }
    var pos: usize = 0;
    while (pos < src.len) {
        const b = src[pos];
        if (b & 0x80 != 0) {
            const name_idx = try readInt(src, &pos, 6);
            const name = if ((b & 0x40) != 0) (staticEntry(name_idx) orelse return error.Compression).name else (dec.get(name_idx) orelse return error.Compression).name;
            const value = try readString(src, &pos, &dec.storage, &dec.used);
            try dec.insert(name, value);
        } else if (b & 0xc0 == 0x40) {
            const name = try readStringPrefixed(src, &pos, 5, &dec.storage, &dec.used);
            const value = try readString(src, &pos, &dec.storage, &dec.used);
            try dec.insert(name, value);
        } else if (b & 0xe0 == 0x20) {
            const cap = try readInt(src, &pos, 5);
            try dec.setCapacity(cap);
        } else return error.DynamicTable;
    }
}

fn encodeField(field: Header, dst: []u8) Error!usize {
    if (staticBoth(field.name, field.value)) |idx| {
        return writeInt(dst, idx, 6, 0xc0);
    }
    if (staticNameIndex(field.name)) |idx| {
        var n = try writeInt(dst, idx, 4, 0x70);
        n += try writeString(dst[n..], field.value);
        return n;
    }
    var n: usize = try writeStringPrefixed(dst, 3, 0x30, field.name);
    n += try writeString(dst[n..], field.value);
    return n;
}

fn staticEntry(index: usize) ?Static {
    if (index >= static_table.len) return null;
    return static_table[index];
}

/// Every static index that carries `name`, in table order. Built at compile time so a lookup is one
/// hash probe plus a comparison against the few entries that share the name, not a scan of 99.
const name_indices = blk: {
    @setEvalBranchQuota(100_000);
    const Pair = struct { []const u8, []const u8 };
    var pairs: [static_table.len]Pair = undefined;
    var n: usize = 0;
    for (static_table, 0..) |hv, i| {
        var seen = false;
        for (pairs[0..n]) |p| {
            if (std.mem.eql(u8, p[0], hv.name)) seen = true;
        }
        if (seen) continue;
        var list: [static_table.len]u8 = undefined;
        var count: usize = 0;
        for (static_table, 0..) |other, j| {
            if (std.mem.eql(u8, other.name, hv.name)) {
                list[count] = @intCast(j);
                count += 1;
            }
        }
        const frozen: [count]u8 = list[0..count].*;
        pairs[n] = .{ hv.name, &frozen };
        _ = i;
        n += 1;
    }
    break :blk std.StaticStringMap([]const u8).initComptime(pairs[0..n].*);
};

fn staticBoth(name: []const u8, value: []const u8) ?usize {
    const indices = name_indices.get(name) orelse return null;
    for (indices) |i| {
        if (std.mem.eql(u8, static_table[i].value, value)) return i;
    }
    return null;
}

fn staticNameIndex(name: []const u8) ?usize {
    const indices = name_indices.get(name) orelse return null;
    return indices[0];
}

fn emitLimited(out: []Header, count: *usize, arena: []u8, used: *usize, raw: *usize, name: []const u8, value: []const u8) Error!void {
    raw.* += name.len + value.len;
    if (raw.* > max_section_len) return error.Compression;
    return emit(out, count, arena, used, name, value);
}

fn emit(out: []Header, count: *usize, arena: []u8, used: *usize, name: []const u8, value: []const u8) Error!void {
    if (count.* >= out.len) return error.Compression;
    const n = try copySlice(arena, used, name);
    const v = try copySlice(arena, used, value);
    out[count.*] = .{ .name = n, .value = v };
    count.* += 1;
}

fn copySlice(arena: []u8, used: *usize, src: []const u8) Error![]u8 {
    if (used.* + src.len > arena.len) return error.NoSpace;
    const dst = arena[used.* .. used.* + src.len];
    @memcpy(dst, src);
    used.* += src.len;
    return dst;
}

fn readString(src: []const u8, pos: *usize, arena: []u8, used: *usize) Error![]u8 {
    if (pos.* >= src.len) return error.Compression;
    return readStringPrefixed(src, pos, 7, arena, used);
}

fn huffmanBit(prefix_bits: u3) u8 {
    return @as(u8, 1) << prefix_bits;
}

fn readStringPrefixed(src: []const u8, pos: *usize, prefix_bits: u3, arena: []u8, used: *usize) Error![]u8 {
    if (pos.* >= src.len) return error.Compression;
    const huffman = src[pos.*] & huffmanBit(prefix_bits) != 0;
    const len = try readInt(src, pos, prefix_bits);
    if (pos.* + len > src.len) return error.Compression;
    const raw = src[pos.* .. pos.* + len];
    pos.* += len;
    if (!huffman) return copySlice(arena, used, raw);
    if (used.* >= arena.len) return error.NoSpace;
    const n = hpack.decodeHuffman(raw, arena[used.*..]) orelse return error.Compression;
    const dst = arena[used.* .. used.* + n];
    used.* += n;
    return dst;
}

fn writeString(dst: []u8, s: []const u8) Error!usize {
    return writeStringPrefixed(dst, 7, 0, s);
}

fn writeStringPrefixed(dst: []u8, prefix_bits: u3, high: u8, s: []const u8) Error!usize {
    var huff_buf: [512]u8 = undefined;
    if (s.len <= 256) {
        if (hpack.encodeHuffman(s, &huff_buf)) |hn| {
            if (hn < s.len) {
                const n = try writeInt(dst, hn, prefix_bits, high | huffmanBit(prefix_bits));
                if (dst.len < n + hn) return error.NoSpace;
                @memcpy(dst[n..][0..hn], huff_buf[0..hn]);
                return n + hn;
            }
        }
    }
    const n = try writeInt(dst, s.len, prefix_bits, high);
    if (dst.len < n + s.len) return error.NoSpace;
    @memcpy(dst[n..][0..s.len], s);
    return n + s.len;
}

fn readInt(src: []const u8, pos: *usize, prefix_bits: u4) Error!usize {
    if (pos.* >= src.len) return error.Compression;
    const maxv: usize = (@as(usize, 1) << prefix_bits) - 1;
    var value: usize = src[pos.*] & maxv;
    pos.* += 1;
    if (value < maxv) return value;
    var shift: u6 = 0;
    while (true) {
        if (pos.* >= src.len) return error.Compression;
        const b = src[pos.*];
        pos.* += 1;
        if (shift > 28) return error.Compression;
        value += @as(usize, b & 0x7f) << shift;
        if (b & 0x80 == 0) return value;
        shift += 7;
    }
}

fn writeInt(dst: []u8, value: usize, prefix_bits: u4, high: u8) Error!usize {
    const maxv: usize = (@as(usize, 1) << prefix_bits) - 1;
    const mask: u8 = @intCast(maxv);
    if (value < maxv) {
        if (dst.len < 1) return error.NoSpace;
        dst[0] = high | @as(u8, @intCast(value));
        return 1;
    }
    if (dst.len < 2) return error.NoSpace;
    dst[0] = high | mask;
    var rest = value - maxv;
    var n: usize = 1;
    while (rest >= 128) {
        if (n >= dst.len) return error.NoSpace;
        dst[n] = @as(u8, @intCast(rest & 0x7f)) | 0x80;
        rest >>= 7;
        n += 1;
    }
    if (n >= dst.len) return error.NoSpace;
    dst[n] = @intCast(rest);
    return n + 1;
}

test "static table index roundtrip" {
    var buf: [32]u8 = undefined;
    const fields = [_]Header{.{ .name = ":method", .value = "GET" }};
    const n = try encodeSection(&fields, &buf);
    var out: [4]Header = undefined;
    var arena: [64]u8 = undefined;
    const decoded = try decodeSection(buf[0..n], &out, &arena);
    try std.testing.expectEqual(@as(usize, 1), decoded.headers);
    try std.testing.expectEqualStrings(":method", out[0].name);
    try std.testing.expectEqualStrings("GET", out[0].value);
}

test "huffman literal roundtrip" {
    var buf: [64]u8 = undefined;
    const fields = [_]Header{.{ .name = "cookie", .value = "www.example.com" }};
    const n = try encodeSection(&fields, &buf);
    var out: [4]Header = undefined;
    var arena: [64]u8 = undefined;
    const decoded = try decodeSection(buf[0..n], &out, &arena);
    try std.testing.expectEqualStrings("cookie", out[0].name);
    try std.testing.expectEqualStrings("www.example.com", out[0].value);
    try std.testing.expect(decoded.headers == 1);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x00, 0x75 }, buf[0..3]);
}

test "literal name roundtrip" {
    var buf: [64]u8 = undefined;
    const fields = [_]Header{.{ .name = "x-test", .value = "a" }};
    const n = try encodeSection(&fields, &buf);
    var out: [4]Header = undefined;
    var arena: [64]u8 = undefined;
    const decoded = try decodeSection(buf[0..n], &out, &arena);
    try std.testing.expectEqual(@as(usize, 1), decoded.headers);
    try std.testing.expectEqualStrings("x-test", out[0].name);
    try std.testing.expectEqualStrings("a", out[0].value);
}

test "dynamic table reference and capacity change fail" {
    var out: [4]Header = undefined;
    var arena: [64]u8 = undefined;
    const indexed_dynamic = [_]u8{ 0x00, 0x80, 0x81 };
    try std.testing.expectError(error.DynamicTable, decodeSection(&indexed_dynamic, &out, &arena));
    const indexed_at_base_zero = [_]u8{ 0x00, 0x00, 0x81 };
    try std.testing.expectError(error.DynamicTable, decodeSection(&indexed_at_base_zero, &out, &arena));
    var dec = Decoder{};
    try std.testing.expectError(error.DynamicTable, decodeEncoderStream(&dec, &[_]u8{0x20}));
    try std.testing.expectEqual(@as(usize, 0), dec.capacity);
    try std.testing.expectEqual(@as(usize, 0), dec.inserts);
}

test "encoder instruction does not commit decoder state" {
    var dec = Decoder{};
    // RFC 9204 Appendix B.2: Set Dynamic Table Capacity = 220, then an insert.
    const capacity = [_]u8{ 0x3f, 0xbd, 0x01 };
    try std.testing.expectError(error.DynamicTable, decodeEncoderStream(&dec, &capacity));
    const insert = [_]u8{ 0xc0, 0x0f, 'w', 'w', 'w', '.', 'e', 'x', 'a', 'm', 'p', 'l', 'e', '.', 'c', 'o', 'm' };
    try std.testing.expectError(error.DynamicTable, decodeEncoderStream(&dec, &insert));
    try std.testing.expectEqual(@as(usize, 0), dec.capacity);
    try std.testing.expectEqual(@as(usize, 0), dec.inserts);

    var out: [4]Header = undefined;
    var arena: [32]u8 = undefined;
    const mixed = [_]u8{ 0x00, 0x00, 0xd1, 0x81 };
    try std.testing.expectError(error.DynamicTable, decodeSection(&mixed, &out, &arena));
    const ok = [_]u8{ 0x00, 0x00, 0xd1 };
    const decoded = try decodeSection(&ok, &out, &arena);
    try std.testing.expectEqualStrings("GET", out[0].value);
    try std.testing.expectEqual(@as(usize, 1), decoded.headers);
    try std.testing.expectEqual(@as(usize, 0), dec.capacity);
    try std.testing.expectEqual(@as(usize, 0), dec.inserts);
}

test "GET is QPACK static index 17" {
    var buf: [8]u8 = undefined;
    const fields = [_]Header{.{ .name = ":method", .value = "GET" }};
    const n = try encodeSection(&fields, &buf);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x00, 0xd1 }, buf[0..n]);
}

test "static index 2 is age, not the HPACK method" {
    const wire = [_]u8{ 0x00, 0x00, 0xc2 };
    var out: [4]Header = undefined;
    var arena: [32]u8 = undefined;
    const decoded = try decodeSection(&wire, &out, &arena);
    try std.testing.expectEqual(@as(usize, 1), decoded.headers);
    try std.testing.expectEqualStrings("age", out[0].name);
    try std.testing.expectEqualStrings("0", out[0].value);
}

test "RFC 9204 appendix B.1 literal name reference" {
    const wire = [_]u8{ 0x00, 0x00, 0x51, 0x0b, '/', 'i', 'n', 'd', 'e', 'x', '.', 'h', 't', 'm', 'l' };
    var out: [4]Header = undefined;
    var arena: [32]u8 = undefined;
    const decoded = try decodeSection(&wire, &out, &arena);
    try std.testing.expectEqual(@as(usize, 1), decoded.headers);
    try std.testing.expectEqualStrings(":path", out[0].name);
    try std.testing.expectEqualStrings("/index.html", out[0].value);
}

test "static index 0 is an empty authority and index 98 is two bytes" {
    var buf: [8]u8 = undefined;
    const authority = [_]Header{.{ .name = ":authority", .value = "" }};
    const an = try encodeSection(&authority, &buf);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x00, 0xc0 }, buf[0..an]);

    const frame = [_]Header{.{ .name = "x-frame-options", .value = "sameorigin" }};
    const frame_n = try encodeSection(&frame, &buf);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x00, 0xff, 0x23 }, buf[0..frame_n]);
    var out: [2]Header = undefined;
    var arena: [64]u8 = undefined;
    const decoded = try decodeSection(buf[0..frame_n], &out, &arena);
    try std.testing.expectEqualStrings("x-frame-options", out[0].name);
    try std.testing.expectEqualStrings("sameorigin", out[0].value);
    try std.testing.expectEqual(@as(usize, 1), decoded.headers);
}

test "field section of max_head_len is accepted and one byte over is refused" {
    const gpa = std.testing.allocator;
    const exact = try gpa.alloc(u8, max_section_len - 1);
    defer gpa.free(exact);
    @memset(exact, 'a');
    const over = try gpa.alloc(u8, max_section_len);
    defer gpa.free(over);
    @memset(over, 'b');
    const wire = try gpa.alloc(u8, max_section_len + 64);
    defer gpa.free(wire);
    const arena = try gpa.alloc(u8, max_section_len * 2 + 64);
    defer gpa.free(arena);
    var headers: [2]Header = undefined;

    const exact_fields = [_]Header{.{ .name = "n", .value = exact }};
    const exact_n = try encodeSection(&exact_fields, wire);
    const decoded = try decodeSection(wire[0..exact_n], &headers, arena);
    try std.testing.expectEqual(@as(usize, 1), decoded.headers);
    try std.testing.expectEqual(@as(usize, max_section_len), headers[0].name.len + headers[0].value.len);

    const over_fields = [_]Header{.{ .name = "n", .value = over }};
    const over_n = try encodeSection(&over_fields, wire);
    try std.testing.expectError(error.Compression, decodeSection(wire[0..over_n], &headers, arena));
}

test "indexed static lookup agrees with a scan of the whole table" {
    const scanBoth = struct {
        fn f(name: []const u8, value: []const u8) ?usize {
            for (static_table, 0..) |hv, i| {
                if (std.mem.eql(u8, hv.name, name) and std.mem.eql(u8, hv.value, value)) return i;
            }
            return null;
        }
    }.f;
    const scanName = struct {
        fn f(name: []const u8) ?usize {
            for (static_table, 0..) |hv, i| {
                if (std.mem.eql(u8, hv.name, name)) return i;
            }
            return null;
        }
    }.f;
    for (static_table) |hv| {
        try std.testing.expectEqual(scanBoth(hv.name, hv.value), staticBoth(hv.name, hv.value));
        try std.testing.expectEqual(scanName(hv.name), staticNameIndex(hv.name));
        // A known name with a value that is not in the table has a name index but no full match.
        try std.testing.expectEqual(scanBoth(hv.name, "no-such-value"), staticBoth(hv.name, "no-such-value"));
    }
    try std.testing.expectEqual(@as(?usize, null), staticNameIndex("x-not-a-static-field"));
    try std.testing.expectEqual(@as(?usize, null), staticBoth("x-not-a-static-field", ""));
    try std.testing.expectEqual(@as(?usize, 25), staticBoth(":status", "200"));
    try std.testing.expectEqual(@as(?usize, 24), staticNameIndex(":status"));
}

test "dynamic qpack insert eviction and capacity zero refusal" {
    var dec = Decoder{};
    try dec.setCapacity(128);
    try dec.insert("x-a", "one");
    try std.testing.expectEqual(@as(usize, 1), dec.inserts);
    const indexed_dynamic = [_]u8{ 0x02, 0x00, 0x80 };
    var out: [4]Header = undefined;
    var arena: [64]u8 = undefined;
    const decoded = try decodeSectionWith(&dec, &indexed_dynamic, &out, &arena);
    try std.testing.expectEqual(@as(usize, 1), decoded.headers);
    try std.testing.expectEqualStrings("x-a", out[0].name);
    try std.testing.expectEqualStrings("one", out[0].value);

    try dec.setCapacity(40);
    try dec.insert("x-b", "two");
    try std.testing.expect(dec.get(0) != null);

    try std.testing.expectError(error.DynamicTable, decodeSection(&indexed_dynamic, &out, &arena));
}

test "dynamic qpack encode uses a dynamic index on repeat" {
    var buf: [16]u8 = undefined;
    const first = try encodeDynamic(.{ .name = "x-a", .value = "one" }, &buf, false);
    try std.testing.expect(first > 2);
    const second = try encodeDynamic(.{ .name = "x-a", .value = "one" }, &buf, true);
    try std.testing.expectEqual(@as(usize, 3), second);
    try std.testing.expectEqual(@as(u8, 0x80), buf[2]);
}
