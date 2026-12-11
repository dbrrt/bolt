const std = @import("std");

/// RFC 7541 static table size and the dynamic-table capacity this server advertises.
pub const max_table_capacity: usize = 4096;

pub const Error = error{
    Compression,
    NoSpace,
};

const Huff = struct { bits: u8, code: u32 };

/// RFC 7541 Appendix B, right-aligned codes. Index 256 (EOS) is not stored.
const huff = [_]Huff{
    .{ .bits = 13, .code = 0x1ff8 },
    .{ .bits = 23, .code = 0x7fffd8 },
    .{ .bits = 28, .code = 0xfffffe2 },
    .{ .bits = 28, .code = 0xfffffe3 },
    .{ .bits = 28, .code = 0xfffffe4 },
    .{ .bits = 28, .code = 0xfffffe5 },
    .{ .bits = 28, .code = 0xfffffe6 },
    .{ .bits = 28, .code = 0xfffffe7 },
    .{ .bits = 28, .code = 0xfffffe8 },
    .{ .bits = 24, .code = 0xffffea },
    .{ .bits = 30, .code = 0x3ffffffc },
    .{ .bits = 28, .code = 0xfffffe9 },
    .{ .bits = 28, .code = 0xfffffea },
    .{ .bits = 30, .code = 0x3ffffffd },
    .{ .bits = 28, .code = 0xfffffeb },
    .{ .bits = 28, .code = 0xfffffec },
    .{ .bits = 28, .code = 0xfffffed },
    .{ .bits = 28, .code = 0xfffffee },
    .{ .bits = 28, .code = 0xfffffef },
    .{ .bits = 28, .code = 0xffffff0 },
    .{ .bits = 28, .code = 0xffffff1 },
    .{ .bits = 28, .code = 0xffffff2 },
    .{ .bits = 30, .code = 0x3ffffffe },
    .{ .bits = 28, .code = 0xffffff3 },
    .{ .bits = 28, .code = 0xffffff4 },
    .{ .bits = 28, .code = 0xffffff5 },
    .{ .bits = 28, .code = 0xffffff6 },
    .{ .bits = 28, .code = 0xffffff7 },
    .{ .bits = 28, .code = 0xffffff8 },
    .{ .bits = 28, .code = 0xffffff9 },
    .{ .bits = 28, .code = 0xffffffa },
    .{ .bits = 28, .code = 0xffffffb },
    .{ .bits = 6, .code = 0x14 },
    .{ .bits = 10, .code = 0x3f8 },
    .{ .bits = 10, .code = 0x3f9 },
    .{ .bits = 12, .code = 0xffa },
    .{ .bits = 13, .code = 0x1ff9 },
    .{ .bits = 6, .code = 0x15 },
    .{ .bits = 8, .code = 0xf8 },
    .{ .bits = 11, .code = 0x7fa },
    .{ .bits = 10, .code = 0x3fa },
    .{ .bits = 10, .code = 0x3fb },
    .{ .bits = 8, .code = 0xf9 },
    .{ .bits = 11, .code = 0x7fb },
    .{ .bits = 8, .code = 0xfa },
    .{ .bits = 6, .code = 0x16 },
    .{ .bits = 6, .code = 0x17 },
    .{ .bits = 6, .code = 0x18 },
    .{ .bits = 5, .code = 0x0 },
    .{ .bits = 5, .code = 0x1 },
    .{ .bits = 5, .code = 0x2 },
    .{ .bits = 6, .code = 0x19 },
    .{ .bits = 6, .code = 0x1a },
    .{ .bits = 6, .code = 0x1b },
    .{ .bits = 6, .code = 0x1c },
    .{ .bits = 6, .code = 0x1d },
    .{ .bits = 6, .code = 0x1e },
    .{ .bits = 6, .code = 0x1f },
    .{ .bits = 7, .code = 0x5c },
    .{ .bits = 8, .code = 0xfb },
    .{ .bits = 15, .code = 0x7ffc },
    .{ .bits = 6, .code = 0x20 },
    .{ .bits = 12, .code = 0xffb },
    .{ .bits = 10, .code = 0x3fc },
    .{ .bits = 13, .code = 0x1ffa },
    .{ .bits = 6, .code = 0x21 },
    .{ .bits = 7, .code = 0x5d },
    .{ .bits = 7, .code = 0x5e },
    .{ .bits = 7, .code = 0x5f },
    .{ .bits = 7, .code = 0x60 },
    .{ .bits = 7, .code = 0x61 },
    .{ .bits = 7, .code = 0x62 },
    .{ .bits = 7, .code = 0x63 },
    .{ .bits = 7, .code = 0x64 },
    .{ .bits = 7, .code = 0x65 },
    .{ .bits = 7, .code = 0x66 },
    .{ .bits = 7, .code = 0x67 },
    .{ .bits = 7, .code = 0x68 },
    .{ .bits = 7, .code = 0x69 },
    .{ .bits = 7, .code = 0x6a },
    .{ .bits = 7, .code = 0x6b },
    .{ .bits = 7, .code = 0x6c },
    .{ .bits = 7, .code = 0x6d },
    .{ .bits = 7, .code = 0x6e },
    .{ .bits = 7, .code = 0x6f },
    .{ .bits = 7, .code = 0x70 },
    .{ .bits = 7, .code = 0x71 },
    .{ .bits = 7, .code = 0x72 },
    .{ .bits = 8, .code = 0xfc },
    .{ .bits = 7, .code = 0x73 },
    .{ .bits = 8, .code = 0xfd },
    .{ .bits = 13, .code = 0x1ffb },
    .{ .bits = 19, .code = 0x7fff0 },
    .{ .bits = 13, .code = 0x1ffc },
    .{ .bits = 14, .code = 0x3ffc },
    .{ .bits = 6, .code = 0x22 },
    .{ .bits = 15, .code = 0x7ffd },
    .{ .bits = 5, .code = 0x3 },
    .{ .bits = 6, .code = 0x23 },
    .{ .bits = 5, .code = 0x4 },
    .{ .bits = 6, .code = 0x24 },
    .{ .bits = 5, .code = 0x5 },
    .{ .bits = 6, .code = 0x25 },
    .{ .bits = 6, .code = 0x26 },
    .{ .bits = 6, .code = 0x27 },
    .{ .bits = 5, .code = 0x6 },
    .{ .bits = 7, .code = 0x74 },
    .{ .bits = 7, .code = 0x75 },
    .{ .bits = 6, .code = 0x28 },
    .{ .bits = 6, .code = 0x29 },
    .{ .bits = 6, .code = 0x2a },
    .{ .bits = 5, .code = 0x7 },
    .{ .bits = 6, .code = 0x2b },
    .{ .bits = 7, .code = 0x76 },
    .{ .bits = 6, .code = 0x2c },
    .{ .bits = 5, .code = 0x8 },
    .{ .bits = 5, .code = 0x9 },
    .{ .bits = 6, .code = 0x2d },
    .{ .bits = 7, .code = 0x77 },
    .{ .bits = 7, .code = 0x78 },
    .{ .bits = 7, .code = 0x79 },
    .{ .bits = 7, .code = 0x7a },
    .{ .bits = 7, .code = 0x7b },
    .{ .bits = 15, .code = 0x7ffe },
    .{ .bits = 11, .code = 0x7fc },
    .{ .bits = 14, .code = 0x3ffd },
    .{ .bits = 13, .code = 0x1ffd },
    .{ .bits = 28, .code = 0xffffffc },
    .{ .bits = 20, .code = 0xfffe6 },
    .{ .bits = 22, .code = 0x3fffd2 },
    .{ .bits = 20, .code = 0xfffe7 },
    .{ .bits = 20, .code = 0xfffe8 },
    .{ .bits = 22, .code = 0x3fffd3 },
    .{ .bits = 22, .code = 0x3fffd4 },
    .{ .bits = 22, .code = 0x3fffd5 },
    .{ .bits = 23, .code = 0x7fffd9 },
    .{ .bits = 22, .code = 0x3fffd6 },
    .{ .bits = 23, .code = 0x7fffda },
    .{ .bits = 23, .code = 0x7fffdb },
    .{ .bits = 23, .code = 0x7fffdc },
    .{ .bits = 23, .code = 0x7fffdd },
    .{ .bits = 23, .code = 0x7fffde },
    .{ .bits = 24, .code = 0xffffeb },
    .{ .bits = 23, .code = 0x7fffdf },
    .{ .bits = 24, .code = 0xffffec },
    .{ .bits = 24, .code = 0xffffed },
    .{ .bits = 22, .code = 0x3fffd7 },
    .{ .bits = 23, .code = 0x7fffe0 },
    .{ .bits = 24, .code = 0xffffee },
    .{ .bits = 23, .code = 0x7fffe1 },
    .{ .bits = 23, .code = 0x7fffe2 },
    .{ .bits = 23, .code = 0x7fffe3 },
    .{ .bits = 23, .code = 0x7fffe4 },
    .{ .bits = 21, .code = 0x1fffdc },
    .{ .bits = 22, .code = 0x3fffd8 },
    .{ .bits = 23, .code = 0x7fffe5 },
    .{ .bits = 22, .code = 0x3fffd9 },
    .{ .bits = 23, .code = 0x7fffe6 },
    .{ .bits = 23, .code = 0x7fffe7 },
    .{ .bits = 24, .code = 0xffffef },
    .{ .bits = 22, .code = 0x3fffda },
    .{ .bits = 21, .code = 0x1fffdd },
    .{ .bits = 20, .code = 0xfffe9 },
    .{ .bits = 22, .code = 0x3fffdb },
    .{ .bits = 22, .code = 0x3fffdc },
    .{ .bits = 23, .code = 0x7fffe8 },
    .{ .bits = 23, .code = 0x7fffe9 },
    .{ .bits = 21, .code = 0x1fffde },
    .{ .bits = 23, .code = 0x7fffea },
    .{ .bits = 22, .code = 0x3fffdd },
    .{ .bits = 22, .code = 0x3fffde },
    .{ .bits = 24, .code = 0xfffff0 },
    .{ .bits = 21, .code = 0x1fffdf },
    .{ .bits = 22, .code = 0x3fffdf },
    .{ .bits = 23, .code = 0x7fffeb },
    .{ .bits = 23, .code = 0x7fffec },
    .{ .bits = 21, .code = 0x1fffe0 },
    .{ .bits = 21, .code = 0x1fffe1 },
    .{ .bits = 22, .code = 0x3fffe0 },
    .{ .bits = 21, .code = 0x1fffe2 },
    .{ .bits = 23, .code = 0x7fffed },
    .{ .bits = 22, .code = 0x3fffe1 },
    .{ .bits = 23, .code = 0x7fffee },
    .{ .bits = 23, .code = 0x7fffef },
    .{ .bits = 20, .code = 0xfffea },
    .{ .bits = 22, .code = 0x3fffe2 },
    .{ .bits = 22, .code = 0x3fffe3 },
    .{ .bits = 22, .code = 0x3fffe4 },
    .{ .bits = 23, .code = 0x7ffff0 },
    .{ .bits = 22, .code = 0x3fffe5 },
    .{ .bits = 22, .code = 0x3fffe6 },
    .{ .bits = 23, .code = 0x7ffff1 },
    .{ .bits = 26, .code = 0x3ffffe0 },
    .{ .bits = 26, .code = 0x3ffffe1 },
    .{ .bits = 20, .code = 0xfffeb },
    .{ .bits = 19, .code = 0x7fff1 },
    .{ .bits = 22, .code = 0x3fffe7 },
    .{ .bits = 23, .code = 0x7ffff2 },
    .{ .bits = 22, .code = 0x3fffe8 },
    .{ .bits = 25, .code = 0x1ffffec },
    .{ .bits = 26, .code = 0x3ffffe2 },
    .{ .bits = 26, .code = 0x3ffffe3 },
    .{ .bits = 26, .code = 0x3ffffe4 },
    .{ .bits = 27, .code = 0x7ffffde },
    .{ .bits = 27, .code = 0x7ffffdf },
    .{ .bits = 26, .code = 0x3ffffe5 },
    .{ .bits = 24, .code = 0xfffff1 },
    .{ .bits = 25, .code = 0x1ffffed },
    .{ .bits = 19, .code = 0x7fff2 },
    .{ .bits = 21, .code = 0x1fffe3 },
    .{ .bits = 26, .code = 0x3ffffe6 },
    .{ .bits = 27, .code = 0x7ffffe0 },
    .{ .bits = 27, .code = 0x7ffffe1 },
    .{ .bits = 26, .code = 0x3ffffe7 },
    .{ .bits = 27, .code = 0x7ffffe2 },
    .{ .bits = 24, .code = 0xfffff2 },
    .{ .bits = 21, .code = 0x1fffe4 },
    .{ .bits = 21, .code = 0x1fffe5 },
    .{ .bits = 26, .code = 0x3ffffe8 },
    .{ .bits = 26, .code = 0x3ffffe9 },
    .{ .bits = 28, .code = 0xffffffd },
    .{ .bits = 27, .code = 0x7ffffe3 },
    .{ .bits = 27, .code = 0x7ffffe4 },
    .{ .bits = 27, .code = 0x7ffffe5 },
    .{ .bits = 20, .code = 0xfffec },
    .{ .bits = 24, .code = 0xfffff3 },
    .{ .bits = 20, .code = 0xfffed },
    .{ .bits = 21, .code = 0x1fffe6 },
    .{ .bits = 22, .code = 0x3fffe9 },
    .{ .bits = 21, .code = 0x1fffe7 },
    .{ .bits = 21, .code = 0x1fffe8 },
    .{ .bits = 23, .code = 0x7ffff3 },
    .{ .bits = 22, .code = 0x3fffea },
    .{ .bits = 22, .code = 0x3fffeb },
    .{ .bits = 25, .code = 0x1ffffee },
    .{ .bits = 25, .code = 0x1ffffef },
    .{ .bits = 24, .code = 0xfffff4 },
    .{ .bits = 24, .code = 0xfffff5 },
    .{ .bits = 26, .code = 0x3ffffea },
    .{ .bits = 23, .code = 0x7ffff4 },
    .{ .bits = 26, .code = 0x3ffffeb },
    .{ .bits = 27, .code = 0x7ffffe6 },
    .{ .bits = 26, .code = 0x3ffffec },
    .{ .bits = 26, .code = 0x3ffffed },
    .{ .bits = 27, .code = 0x7ffffe7 },
    .{ .bits = 27, .code = 0x7ffffe8 },
    .{ .bits = 27, .code = 0x7ffffe9 },
    .{ .bits = 27, .code = 0x7ffffea },
    .{ .bits = 27, .code = 0x7ffffeb },
    .{ .bits = 28, .code = 0xffffffe },
    .{ .bits = 27, .code = 0x7ffffec },
    .{ .bits = 27, .code = 0x7ffffed },
    .{ .bits = 27, .code = 0x7ffffee },
    .{ .bits = 27, .code = 0x7ffffef },
    .{ .bits = 27, .code = 0x7fffff0 },
    .{ .bits = 26, .code = 0x3ffffee },
};

const static_name = [_][]const u8{
    "",
    ":authority",
    ":method",
    ":method",
    ":path",
    ":path",
    ":scheme",
    ":scheme",
    ":status",
    ":status",
    ":status",
    ":status",
    ":status",
    ":status",
    ":status",
    "accept-charset",
    "accept-encoding",
    "accept-language",
    "accept-ranges",
    "accept",
    "access-control-allow-origin",
    "age",
    "allow",
    "authorization",
    "cache-control",
    "content-disposition",
    "content-encoding",
    "content-language",
    "content-length",
    "content-location",
    "content-range",
    "content-type",
    "cookie",
    "date",
    "etag",
    "expect",
    "expires",
    "from",
    "host",
    "if-match",
    "if-modified-since",
    "if-none-match",
    "if-range",
    "if-unmodified-since",
    "last-modified",
    "link",
    "location",
    "max-forwards",
    "proxy-authenticate",
    "proxy-authorization",
    "range",
    "referer",
    "refresh",
    "retry-after",
    "server",
    "set-cookie",
    "strict-transport-security",
    "transfer-encoding",
    "user-agent",
    "vary",
    "via",
    "www-authenticate",
};

const static_value = [_][]const u8{
    "",
    "",
    "GET",
    "POST",
    "/",
    "/index.html",
    "http",
    "https",
    "200",
    "204",
    "206",
    "304",
    "400",
    "404",
    "500",
    "",
    "gzip, deflate",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
};

comptime {
    if (static_name.len != 62 or static_value.len != 62) @compileError("static table must be index 0..61");
    if (huff.len != 256) @compileError("huffman table must cover 256 symbols");
}

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

const Ent = struct {
    name_off: u16,
    name_len: u16,
    value_len: u16,
    size: u16,
};

const table_entries = 128;

pub const DynamicTable = struct {
    buf: [max_table_capacity]u8 = undefined,
    /// Live bytes start at the oldest entry's offset and end here. Bytes before that belong to evicted
    /// entries and are reclaimed by `compact` once an insert needs the room.
    buf_len: usize = 0,
    /// A ring. The oldest entry sits at `head` and the newest (index 62) at `head + count - 1`.
    ents: [table_entries]Ent = undefined,
    head: usize = 0,
    count: usize = 0,
    used: usize = 0,
    capacity: usize = max_table_capacity,

    pub fn reset(self: *DynamicTable) void {
        self.buf_len = 0;
        self.head = 0;
        self.count = 0;
        self.used = 0;
        self.capacity = max_table_capacity;
    }

    pub fn setCapacity(self: *DynamicTable, cap: usize) void {
        self.capacity = cap;
        while (self.used > self.capacity) self.evictOldest();
    }

    pub fn get(self: *const DynamicTable, index: usize) ?struct { name: []const u8, value: []const u8 } {
        if (index == 0) return null;
        if (index < static_name.len) {
            return .{ .name = static_name[index], .value = static_value[index] };
        }
        const dyn = index - static_name.len;
        if (dyn >= self.count) return null;
        const ent = self.ents[(self.head + self.count - 1 - dyn) % table_entries];
        const name = self.buf[ent.name_off..][0..ent.name_len];
        const value = self.buf[ent.name_off + ent.name_len ..][0..ent.value_len];
        return .{ .name = name, .value = value };
    }

    pub fn insert(self: *DynamicTable, name: []const u8, value: []const u8) void {
        const size = name.len + value.len + 32;
        if (size > self.capacity) {
            self.head = 0;
            self.count = 0;
            self.buf_len = 0;
            self.used = 0;
            return;
        }
        while (self.used + size > self.capacity or self.count == table_entries) self.evictOldest();
        if (self.buf_len + name.len + value.len > self.buf.len) self.compact();
        const off = self.buf_len;
        @memcpy(self.buf[off..][0..name.len], name);
        @memcpy(self.buf[off + name.len ..][0..value.len], value);
        self.buf_len += name.len + value.len;
        self.ents[(self.head + self.count) % table_entries] = .{
            .name_off = @intCast(off),
            .name_len = @intCast(name.len),
            .value_len = @intCast(value.len),
            .size = @intCast(size),
        };
        self.count += 1;
        self.used += size;
    }

    /// Drop the oldest entry. Its bytes stay in `buf` until the next compaction.
    fn evictOldest(self: *DynamicTable) void {
        if (self.count == 0) return;
        self.used -= self.ents[self.head].size;
        self.head = (self.head + 1) % table_entries;
        self.count -= 1;
        if (self.count == 0) {
            self.head = 0;
            self.buf_len = 0;
        }
    }

    /// Slide the live bytes to the start of `buf`. Entries sit in insertion order, so everything
    /// before the oldest entry's offset is dead.
    fn compact(self: *DynamicTable) void {
        if (self.count == 0) {
            self.buf_len = 0;
            return;
        }
        const start: usize = self.ents[self.head].name_off;
        if (start == 0) return;
        std.mem.copyForwards(u8, self.buf[0 .. self.buf_len - start], self.buf[start..self.buf_len]);
        self.buf_len -= start;
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const e = &self.ents[(self.head + i) % table_entries];
            e.name_off -= @intCast(start);
        }
    }
};

pub const DecodeResult = struct {
    headers: usize,
    arena_used: usize,
};

/// Decode one header block. Name and value bytes are copied into `arena`.
/// Dynamic-table updates apply only after a successful full decode would commit;
/// on `error.Compression` the caller must `table.reset` behavior by not reusing
/// a partially updated table. This function commits inserts as it goes, which
/// matches RFC 7541 (a compression error is a connection error, so the table dies
/// with the connection).
pub fn decode(
    table: *DynamicTable,
    src: []const u8,
    out: []Header,
    arena: []u8,
) Error!DecodeResult {
    var pos: usize = 0;
    var count: usize = 0;
    var used: usize = 0;
    var allow_size = true;
    while (pos < src.len) {
        const b = src[pos];
        if (b & 0x80 != 0) {
            allow_size = false;
            const idx = try readInt(src, &pos, 7);
            if (idx == 0) return error.Compression;
            const hv = table.get(idx) orelse return error.Compression;
            try emit(out, &count, arena, &used, hv.name, hv.value);
        } else if (b & 0xe0 == 0x20) {
            if (!allow_size) return error.Compression;
            const sz = try readInt(src, &pos, 5);
            if (sz > max_table_capacity) return error.Compression;
            table.setCapacity(sz);
        } else {
            allow_size = false;
            const incremental = b & 0xc0 == 0x40;
            const prefix: u3 = if (incremental) 6 else 4;
            const name_idx = try readInt(src, &pos, prefix);
            var name: []const u8 = undefined;
            if (name_idx == 0) {
                name = try readString(src, &pos, arena, &used);
            } else {
                const hv = table.get(name_idx) orelse return error.Compression;
                name = try copySlice(arena, &used, hv.name);
            }
            const value = try readString(src, &pos, arena, &used);
            try emit(out, &count, arena, &used, name, value);
            if (incremental) table.insert(name, value);
        }
    }
    return .{ .headers = count, .arena_used = used };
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
    const huffman = src[pos.*] & 0x80 != 0;
    const len = try readInt(src, pos, 7);
    if (pos.* + len > src.len) return error.Compression;
    const raw = src[pos.* .. pos.* + len];
    pos.* += len;
    if (!huffman) return copySlice(arena, used, raw);
    if (used.* >= arena.len) return error.NoSpace;
    const n = decodeHuffman(raw, arena[used.*..]) orelse return error.Compression;
    const dst = arena[used.* .. used.* + n];
    used.* += n;
    return dst;
}

fn readInt(src: []const u8, pos: *usize, prefix_bits: u3) Error!usize {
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

pub fn encodeHuffman(src: []const u8, dst: []u8) ?usize {
    // Codes are at most 30 bits, so 32 pending bits plus one code never overflow the accumulator.
    // Output goes four bytes at a time instead of one byte per loop turn.
    var acc: u64 = 0;
    var bits: usize = 0;
    var pos: usize = 0;
    for (src) |sym| {
        const e = huff[sym];
        acc = (acc << @as(u6, @intCast(e.bits))) | e.code;
        bits += e.bits;
        if (bits >= 32) {
            if (pos + 4 > dst.len) return null;
            bits -= 32;
            std.mem.writeInt(u32, dst[pos..][0..4], @truncate(acc >> @as(u6, @intCast(bits))), .big);
            pos += 4;
            acc &= (@as(u64, 1) << @as(u6, @intCast(bits))) - 1;
        }
    }
    while (bits >= 8) {
        bits -= 8;
        if (pos >= dst.len) return null;
        dst[pos] = @intCast((acc >> @as(u6, @intCast(bits))) & 0xff);
        pos += 1;
    }
    acc &= (@as(u64, 1) << @as(u6, @intCast(bits))) - 1;
    if (bits > 0) {
        if (pos >= dst.len) return null;
        const shift: u6 = @intCast(8 - bits);
        dst[pos] = @intCast((acc << shift) | ((@as(u64, 1) << shift) - 1));
        pos += 1;
    }
    return pos;
}

pub fn staticEntry(index: usize) ?struct { name: []const u8, value: []const u8 } {
    if (index == 0 or index >= static_name.len) return null;
    return .{ .name = static_name[index], .value = static_value[index] };
}

const HuffFast = struct {
    /// Indexed by the next 8 bits. Low byte is the symbol, high byte the code length. 0 means the code is longer than 8 bits.
    short: [256]u16,
    first_code: [31]u32,
    count: [31]u16,
    offset: [31]u16,
    syms: [256]u8,
};

const huff_fast: HuffFast = blk: {
    @setEvalBranchQuota(400_000);
    var t: HuffFast = undefined;
    var idx: usize = 0;
    var l: usize = 0;
    while (l <= 30) : (l += 1) {
        t.offset[l] = @intCast(idx);
        t.count[l] = 0;
        t.first_code[l] = 0;
        var prev: ?u32 = null;
        for (huff, 0..) |e, sym| {
            if (e.bits != l) continue;
            if (prev) |p| {
                if (e.code != p + 1) @compileError("Huffman code is not canonical");
            } else t.first_code[l] = e.code;
            prev = e.code;
            t.syms[idx] = @intCast(sym);
            idx += 1;
            t.count[l] += 1;
        }
    }
    for (&t.short) |*s| s.* = 0;
    for (huff, 0..) |e, sym| {
        if (e.bits > 8) continue;
        const shift = 8 - e.bits;
        const base = e.code << shift;
        var k: usize = 0;
        while (k < (1 << shift)) : (k += 1) t.short[base + k] = (@as(u16, e.bits) << 8) | @as(u16, @intCast(sym));
    }
    break :blk t;
};

pub fn decodeHuffman(src: []const u8, dst: []u8) ?usize {
    var acc: u64 = 0;
    var nbits: usize = 0;
    var i: usize = 0;
    var out: usize = 0;
    while (true) {
        while (nbits <= 48 and i < src.len) {
            acc = (acc << 8) | src[i];
            i += 1;
            nbits += 8;
        }
        if (nbits == 0) return out;
        const top: u8 = if (nbits >= 8)
            @truncate(acc >> @intCast(nbits - 8))
        else
            @truncate((acc << @intCast(8 - nbits)) | ((@as(u64, 1) << @intCast(8 - nbits)) - 1));
        const e = huff_fast.short[top];
        var len: usize = e >> 8;
        var sym: u8 = @truncate(e);
        if (len == 0) {
            var l: usize = 9;
            const limit = @min(nbits, 30);
            while (l <= limit) : (l += 1) {
                const code: u32 = @truncate(acc >> @intCast(nbits - l));
                const rel = code -% huff_fast.first_code[l];
                if (rel < huff_fast.count[l]) {
                    sym = huff_fast.syms[huff_fast.offset[l] + rel];
                    len = l;
                    break;
                }
            }
            if (len == 0) break;
        } else if (len > nbits) break;
        if (out >= dst.len) return null;
        dst[out] = sym;
        out += 1;
        nbits -= len;
        acc &= (@as(u64, 1) << @intCast(nbits)) - 1;
    }
    // What is left must be padding: fewer than 8 bits, all ones.
    if (i < src.len or nbits >= 8) return null;
    if (acc != (@as(u64, 1) << @intCast(nbits)) - 1) return null;
    return out;
}

pub fn writeIndexed(dst: []u8, index: usize) usize {
    return writeInt(dst, index, 7, 0x80);
}

pub fn writeLiteral(dst: []u8, name_index: ?usize, name: []const u8, value: []const u8) usize {
    var n: usize = 0;
    if (name_index) |idx| {
        n += writeInt(dst[n..], idx, 4, 0);
    } else {
        dst[n] = 0;
        n += 1;
        n += writeRawString(dst[n..], name);
    }
    n += writeRawString(dst[n..], value);
    return n;
}

pub fn writeStatus(dst: []u8, status: u16) usize {
    const idx: ?usize = switch (status) {
        200 => 8,
        204 => 9,
        206 => 10,
        304 => 11,
        400 => 12,
        404 => 13,
        500 => 14,
        else => null,
    };
    if (idx) |i| return writeIndexed(dst, i);
    var tmp: [8]u8 = undefined;
    const text = std.fmt.bufPrint(&tmp, "{d}", .{status}) catch unreachable;
    var n = writeInt(dst, 8, 4, 0);
    n += writeRawString(dst[n..], text);
    return n;
}

fn writeRawString(dst: []u8, s: []const u8) usize {
    const n = writeInt(dst, s.len, 7, 0);
    @memcpy(dst[n..][0..s.len], s);
    return n + s.len;
}

fn writeInt(dst: []u8, value: usize, prefix_bits: u3, high: u8) usize {
    const maxv: usize = (@as(usize, 1) << prefix_bits) - 1;
    if (value < maxv) {
        dst[0] = high | @as(u8, @intCast(value));
        return 1;
    }
    dst[0] = high | @as(u8, @intCast(maxv));
    var rest = value - maxv;
    var n: usize = 1;
    while (rest >= 128) {
        dst[n] = @intCast((rest & 0x7f) | 0x80);
        n += 1;
        rest >>= 7;
    }
    dst[n] = @intCast(rest);
    return n + 1;
}

/// Indexed name for a few response fields. Null means the name is written raw.
pub fn staticNameIndex(name: []const u8) ?usize {
    if (std.mem.eql(u8, name, "content-type")) return 31;
    if (std.mem.eql(u8, name, "content-length")) return 28;
    if (std.mem.eql(u8, name, "location")) return 46;
    if (std.mem.eql(u8, name, "server")) return 54;
    if (std.mem.eql(u8, name, "date")) return 33;
    if (std.mem.eql(u8, name, "allow")) return 22;
    return null;
}

test "HPACK static index, literal, and Huffman request example" {
    var table = DynamicTable{};
    var headers: [8]Header = undefined;
    var arena: [256]u8 = undefined;

    const indexed = [_]u8{0x82};
    const one = try decode(&table, &indexed, &headers, &arena);
    try std.testing.expectEqual(@as(usize, 1), one.headers);
    try std.testing.expectEqualStrings(":method", headers[0].name);
    try std.testing.expectEqualStrings("GET", headers[0].value);

    table.reset();
    const literal = [_]u8{
        0x40, 0x0a, 'c', 'u', 's', 't', 'o', 'm', '-', 'k', 'e', 'y',
        0x0d, 'c',  'u', 's', 't', 'o', 'm', '-', 'h', 'e', 'a', 'd',
        'e',  'r',
    };
    const two = try decode(&table, &literal, &headers, &arena);
    try std.testing.expectEqualStrings("custom-key", headers[0].name);
    try std.testing.expectEqualStrings("custom-header", headers[0].value);
    try std.testing.expectEqual(@as(usize, 1), table.count);
    _ = two;

    table.reset();
    const req = [_]u8{
        0x82, 0x86, 0x84, 0x41, 0x8c, 0xf1, 0xe3, 0xc2, 0xe5, 0xf2,
        0x3a, 0x6b, 0xa0, 0xab, 0x90, 0xf4, 0xff,
    };
    const got = try decode(&table, &req, &headers, &arena);
    try std.testing.expectEqual(@as(usize, 4), got.headers);
    try std.testing.expectEqualStrings("GET", headers[0].value);
    try std.testing.expectEqualStrings("http", headers[1].value);
    try std.testing.expectEqualStrings("/", headers[2].value);
    try std.testing.expectEqualStrings(":authority", headers[3].name);
    try std.testing.expectEqualStrings("www.example.com", headers[3].value);

    var round: [64]u8 = undefined;
    const n = encodeHuffman("www.example.com", &round).?;
    try std.testing.expectEqualSlices(u8, req[5..17], round[0..n]);
}

test "HPACK dynamic table evicts the oldest entry at 4096 bytes" {
    var table = DynamicTable{};
    var name: [100]u8 = undefined;
    @memset(&name, 'n');
    var value: [100]u8 = undefined;
    @memset(&value, 'v');
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        name[0] = @intCast('a' + (i % 26));
        value[0] = @intCast('A' + (i % 26));
        table.insert(&name, &value);
    }
    try std.testing.expect(table.used <= max_table_capacity);
    try std.testing.expect(table.count < 40);
    const newest = table.get(62) orelse return error.Missing;
    try std.testing.expectEqual(@as(u8, 'A' + (39 % 26)), newest.value[0]);
    const missing = table.get(62 + table.count);
    try std.testing.expect(missing == null);
}

test "HPACK rejects an index that does not exist" {
    var table = DynamicTable{};
    var headers: [4]Header = undefined;
    var arena: [64]u8 = undefined;
    const bad = [_]u8{ 0xff, 0x00 };
    try std.testing.expectError(error.Compression, decode(&table, &bad, &headers, &arena));
}

fn decodeHuffmanBitwise(src: []const u8, dst: []u8) ?usize {
    var acc: u32 = 0;
    var acc_bits: usize = 0;
    var out: usize = 0;
    var bi: usize = 0;
    const total = src.len * 8;
    while (bi < total) {
        const bit: u32 = @intCast((src[bi / 8] >> @intCast(7 - (bi % 8))) & 1);
        bi += 1;
        acc = (acc << 1) | bit;
        acc_bits += 1;
        if (acc_bits > 30) return null;
        var matched = false;
        for (huff, 0..) |e, sym| {
            if (e.bits == acc_bits and e.code == acc) {
                if (out >= dst.len) return null;
                dst[out] = @intCast(sym);
                out += 1;
                acc = 0;
                acc_bits = 0;
                matched = true;
                break;
            }
        }
        if (!matched and acc_bits >= 30) return null;
    }
    if (acc_bits >= 8) return null;
    if (acc_bits > 0) {
        const mask = (@as(u32, 1) << @intCast(acc_bits)) - 1;
        if (acc != mask) return null;
    }
    return out;
}

test "table Huffman decoder agrees with the bit-at-a-time decoder" {
    var prng = std.Random.DefaultPrng.init(0x1234);
    const r = prng.random();
    var round: usize = 0;
    while (round < 20000) : (round += 1) {
        var plain: [48]u8 = undefined;
        const n = r.uintLessThan(usize, plain.len + 1);
        for (plain[0..n]) |*c| c.* = if (r.boolean()) r.int(u8) else r.intRangeAtMost(u8, 0x20, 0x7e);
        var enc: [256]u8 = undefined;
        const en = encodeHuffman(plain[0..n], &enc).?;
        var a: [64]u8 = undefined;
        var b: [64]u8 = undefined;
        const an = decodeHuffman(enc[0..en], &a).?;
        const bn = decodeHuffmanBitwise(enc[0..en], &b).?;
        try std.testing.expectEqualSlices(u8, plain[0..n], a[0..an]);
        try std.testing.expectEqualSlices(u8, b[0..bn], a[0..an]);
        // arbitrary bytes: both must accept or reject together, and agree when they accept
        var junk: [24]u8 = undefined;
        const jn = r.uintLessThan(usize, junk.len + 1);
        r.bytes(junk[0..jn]);
        const ja = decodeHuffman(junk[0..jn], &a);
        const jb = decodeHuffmanBitwise(junk[0..jn], &b);
        try std.testing.expectEqual(jb == null, ja == null);
        if (ja) |len_a| try std.testing.expectEqualSlices(u8, b[0..jb.?], a[0..len_a]);
    }
}

test "Huffman encoder fits an exactly sized buffer and refuses one byte less" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    var round: usize = 0;
    while (round < 5000) : (round += 1) {
        var plain: [64]u8 = undefined;
        const n = r.uintLessThan(usize, plain.len + 1);
        for (plain[0..n]) |*c| c.* = r.int(u8);
        var big: [512]u8 = undefined;
        const need = encodeHuffman(plain[0..n], &big).?;
        var exact: [512]u8 = undefined;
        try std.testing.expectEqual(@as(?usize, need), encodeHuffman(plain[0..n], exact[0..need]));
        try std.testing.expectEqualSlices(u8, big[0..need], exact[0..need]);
        if (need > 0) try std.testing.expectEqual(@as(?usize, null), encodeHuffman(plain[0..n], exact[0 .. need - 1]));
    }
}

test "dynamic table matches a plain model through random inserts, lookups and capacity changes" {
    const Model = struct {
        const Item = struct { name: [40]u8, nlen: usize, value: [80]u8, vlen: usize };
        items: [128]Item = undefined,
        count: usize = 0,
        capacity: usize = max_table_capacity,

        fn used(self: *const @This()) usize {
            var u: usize = 0;
            for (self.items[0..self.count]) |it| u += it.nlen + it.vlen + 32;
            return u;
        }
        fn evict(self: *@This()) void {
            std.mem.copyForwards(Item, self.items[0 .. self.count - 1], self.items[1..self.count]);
            self.count -= 1;
        }
        fn setCapacity(self: *@This(), cap: usize) void {
            self.capacity = cap;
            while (self.count > 0 and self.used() > cap) self.evict();
        }
        fn insert(self: *@This(), name: []const u8, value: []const u8) void {
            const size = name.len + value.len + 32;
            if (size > self.capacity) {
                self.count = 0;
                return;
            }
            while (self.count > 0 and (self.used() + size > self.capacity or self.count == 128)) self.evict();
            var it: Item = undefined;
            it.nlen = name.len;
            it.vlen = value.len;
            @memcpy(it.name[0..name.len], name);
            @memcpy(it.value[0..value.len], value);
            self.items[self.count] = it;
            self.count += 1;
        }
    };
    var prng = std.Random.DefaultPrng.init(0xd7a);
    const r = prng.random();
    var table: DynamicTable = .{};
    var model: Model = .{};
    var step: usize = 0;
    while (step < 200_000) : (step += 1) {
        switch (r.uintLessThan(u8, 20)) {
            0 => {
                const cap = r.uintLessThan(usize, max_table_capacity + 1);
                table.setCapacity(cap);
                model.setCapacity(cap);
            },
            1 => {
                table.setCapacity(max_table_capacity);
                model.setCapacity(max_table_capacity);
            },
            else => {
                var name: [40]u8 = undefined;
                var value: [80]u8 = undefined;
                const nl = 1 + r.uintLessThan(usize, name.len);
                const vl = r.uintLessThan(usize, if (r.boolean()) 12 else value.len + 1);
                for (name[0..nl]) |*c| c.* = 'a' + r.uintLessThan(u8, 26);
                for (value[0..vl]) |*c| c.* = r.int(u8);
                table.insert(name[0..nl], value[0..vl]);
                model.insert(name[0..nl], value[0..vl]);
            },
        }
        try std.testing.expectEqual(model.count, table.count);
        try std.testing.expectEqual(model.used(), table.used);
        try std.testing.expect(table.buf_len <= table.buf.len);
        var i: usize = 0;
        while (i < model.count) : (i += 1) {
            const want = model.items[model.count - 1 - i];
            const got = table.get(static_name.len + i).?;
            try std.testing.expectEqualSlices(u8, want.name[0..want.nlen], got.name);
            try std.testing.expectEqualSlices(u8, want.value[0..want.vlen], got.value);
        }
        try std.testing.expectEqual(@as(?usize, null), if (table.get(static_name.len + model.count)) |_| @as(?usize, 0) else null);
    }
}
