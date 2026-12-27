const std = @import("std");

pub const Error = error{
    Truncated,
    Overflow,
    BadWire,
    BadField,
    NoSpace,
};

/// Protobuf wire types. Groups (3 and 4) and the unused types are `BadWire`.
pub const Wire = enum(u3) {
    varint = 0,
    fixed64 = 1,
    bytes = 2,
    fixed32 = 5,
};

pub const Field = struct {
    number: u29,
    wire: Wire,
    /// Set for `varint`. Zero otherwise.
    varint: u64 = 0,
    /// Little-endian payload for `fixed32` and `fixed64`. Zero otherwise.
    fixed: u64 = 0,
    /// Payload for `bytes` (string, bytes, embedded message, packed list). Empty otherwise.
    bytes: []const u8 = &.{},
};

pub const Reader = struct {
    src: []const u8,
    index: usize = 0,

    pub fn init(src: []const u8) Reader {
        return .{ .src = src };
    }

    /// The next field, or null at the end of a well-formed message.
    pub fn next(self: *Reader) Error!?Field {
        if (self.index >= self.src.len) return null;
        const tag = try readVarint(self.src, &self.index);
        const max_tag: u64 = (@as(u64, std.math.maxInt(u29)) << 3) | 7;
        if (tag > max_tag) return error.BadField;
        const wire_raw: u3 = @truncate(tag);
        const number: u29 = @intCast(tag >> 3);
        if (number == 0) return error.BadField;
        const wire: Wire = switch (wire_raw) {
            0 => .varint,
            1 => .fixed64,
            2 => .bytes,
            5 => .fixed32,
            else => return error.BadWire,
        };
        return switch (wire) {
            .varint => .{
                .number = number,
                .wire = wire,
                .varint = try readVarint(self.src, &self.index),
            },
            .fixed64 => blk: {
                if (self.src.len - self.index < 8) return error.Truncated;
                const value = std.mem.readInt(u64, self.src[self.index..][0..8], .little);
                self.index += 8;
                break :blk .{ .number = number, .wire = wire, .fixed = value };
            },
            .fixed32 => blk: {
                if (self.src.len - self.index < 4) return error.Truncated;
                const value = std.mem.readInt(u32, self.src[self.index..][0..4], .little);
                self.index += 4;
                break :blk .{ .number = number, .wire = wire, .fixed = value };
            },
            .bytes => blk: {
                const len_u = try readVarint(self.src, &self.index);
                const remain: u64 = @intCast(self.src.len - self.index);
                if (len_u > remain) return error.Truncated;
                const len: usize = @intCast(len_u);
                const start = self.index;
                self.index += len;
                break :blk .{ .number = number, .wire = wire, .bytes = self.src[start..self.index] };
            },
        };
    }
};

/// Varints inside a packed repeated field (`field.bytes`).
pub const VarintList = struct {
    src: []const u8,
    index: usize = 0,

    pub fn init(src: []const u8) VarintList {
        return .{ .src = src };
    }

    pub fn next(self: *VarintList) error{ Truncated, Overflow }!?u64 {
        if (self.index >= self.src.len) return null;
        return try readVarint(self.src, &self.index);
    }
};

pub const Fixed32List = struct {
    src: []const u8,
    index: usize = 0,

    pub fn init(src: []const u8) Fixed32List {
        return .{ .src = src };
    }

    pub fn next(self: *Fixed32List) error{Truncated}!?u32 {
        if (self.index == self.src.len) return null;
        if (self.src.len - self.index < 4) return error.Truncated;
        const value = std.mem.readInt(u32, self.src[self.index..][0..4], .little);
        self.index += 4;
        return value;
    }
};

pub const Fixed64List = struct {
    src: []const u8,
    index: usize = 0,

    pub fn init(src: []const u8) Fixed64List {
        return .{ .src = src };
    }

    pub fn next(self: *Fixed64List) error{Truncated}!?u64 {
        if (self.index == self.src.len) return null;
        if (self.src.len - self.index < 8) return error.Truncated;
        const value = std.mem.readInt(u64, self.src[self.index..][0..8], .little);
        self.index += 8;
        return value;
    }
};

pub fn asUint32(field: Field) Error!u32 {
    if (field.wire != .varint) return error.BadWire;
    return @truncate(field.varint);
}

pub fn asUint64(field: Field) Error!u64 {
    if (field.wire != .varint) return error.BadWire;
    return field.varint;
}

pub fn asInt32(field: Field) Error!i32 {
    if (field.wire != .varint) return error.BadWire;
    return @bitCast(@as(u32, @truncate(field.varint)));
}

pub fn asInt64(field: Field) Error!i64 {
    if (field.wire != .varint) return error.BadWire;
    return @bitCast(field.varint);
}

pub fn asBool(field: Field) Error!bool {
    if (field.wire != .varint) return error.BadWire;
    return field.varint != 0;
}

pub fn asSint32(field: Field) Error!i32 {
    if (field.wire != .varint) return error.BadWire;
    return zigzagDecode(i32, @truncate(field.varint));
}

pub fn asSint64(field: Field) Error!i64 {
    if (field.wire != .varint) return error.BadWire;
    return zigzagDecode(i64, field.varint);
}

pub fn asFixed32(field: Field) Error!u32 {
    if (field.wire != .fixed32) return error.BadWire;
    return @truncate(field.fixed);
}

pub fn asFixed64(field: Field) Error!u64 {
    if (field.wire != .fixed64) return error.BadWire;
    return field.fixed;
}

pub fn asSfixed32(field: Field) Error!i32 {
    return @bitCast(try asFixed32(field));
}

pub fn asSfixed64(field: Field) Error!i64 {
    return @bitCast(try asFixed64(field));
}

pub fn asFloat(field: Field) Error!f32 {
    return @bitCast(try asFixed32(field));
}

pub fn asDouble(field: Field) Error!f64 {
    return @bitCast(try asFixed64(field));
}

pub fn asBytes(field: Field) Error![]const u8 {
    if (field.wire != .bytes) return error.BadWire;
    return field.bytes;
}

pub fn writeVarint(dst: []u8, value: u64) error{NoSpace}!usize {
    var rest = value;
    var i: usize = 0;
    while (true) {
        if (i >= dst.len or i == 10) return error.NoSpace;
        const byte: u8 = @truncate(rest);
        rest >>= 7;
        if (rest == 0) {
            dst[i] = byte & 0x7f;
            return i + 1;
        }
        dst[i] = byte | 0x80;
        i += 1;
    }
}

pub fn writeTag(dst: []u8, number: u29, wire: Wire) Error!usize {
    if (number == 0) return error.BadField;
    const tag = (@as(u64, number) << 3) | @intFromEnum(wire);
    return writeVarint(dst, tag);
}

pub fn writeUint(dst: []u8, number: u29, value: u64) Error!usize {
    const n = try writeTag(dst, number, .varint);
    return n + try writeVarint(dst[n..], value);
}

pub fn writeInt32(dst: []u8, number: u29, value: i32) Error!usize {
    return writeUint(dst, number, @as(u64, @bitCast(@as(i64, value))));
}

pub fn writeInt64(dst: []u8, number: u29, value: i64) Error!usize {
    return writeUint(dst, number, @bitCast(value));
}

pub fn writeBool(dst: []u8, number: u29, value: bool) Error!usize {
    return writeUint(dst, number, @intFromBool(value));
}

pub fn writeSint32(dst: []u8, number: u29, value: i32) Error!usize {
    return writeUint(dst, number, zigzagEncode(i32, value));
}

pub fn writeSint64(dst: []u8, number: u29, value: i64) Error!usize {
    return writeUint(dst, number, zigzagEncode(i64, value));
}

pub fn writeFixed32(dst: []u8, number: u29, value: u32) Error!usize {
    const n = try writeTag(dst, number, .fixed32);
    if (dst.len - n < 4) return error.NoSpace;
    std.mem.writeInt(u32, dst[n..][0..4], value, .little);
    return n + 4;
}

pub fn writeFixed64(dst: []u8, number: u29, value: u64) Error!usize {
    const n = try writeTag(dst, number, .fixed64);
    if (dst.len - n < 8) return error.NoSpace;
    std.mem.writeInt(u64, dst[n..][0..8], value, .little);
    return n + 8;
}

pub fn writeSfixed32(dst: []u8, number: u29, value: i32) Error!usize {
    return writeFixed32(dst, number, @bitCast(value));
}

pub fn writeSfixed64(dst: []u8, number: u29, value: i64) Error!usize {
    return writeFixed64(dst, number, @bitCast(value));
}

pub fn writeFloat(dst: []u8, number: u29, value: f32) Error!usize {
    return writeFixed32(dst, number, @bitCast(value));
}

pub fn writeDouble(dst: []u8, number: u29, value: f64) Error!usize {
    return writeFixed64(dst, number, @bitCast(value));
}

pub fn writeBytes(dst: []u8, number: u29, payload: []const u8) Error!usize {
    var n = try writeTag(dst, number, .bytes);
    n += try writeVarint(dst[n..], payload.len);
    if (dst.len - n < payload.len) return error.NoSpace;
    @memcpy(dst[n..][0..payload.len], payload);
    return n + payload.len;
}

pub const Kind = enum {
    int32,
    int64,
    uint32,
    uint64,
    sint32,
    sint64,
    bool,
    fixed32,
    fixed64,
    sfixed32,
    sfixed64,
    float,
    double,
    string,
    bytes,
    message,
};

pub const Def = struct {
    name: []const u8,
    number: u29,
    kind: Kind,
    repeated: bool = false,
    optional: bool = false,
    map_key: ?Kind = null,
    oneof: bool = false,
    members: []const Def = &.{},
};

pub const MapEntry = struct {
    key_kind: Kind,
    value_kind: Kind,
};

fn fieldDef(comptime name: []const u8, comptime number: u29, comptime kind: Kind) Def {
    return .{ .name = name, .number = number, .kind = kind };
}

pub fn int32(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .int32);
}
pub fn int64(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .int64);
}
pub fn uint32(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .uint32);
}
pub fn uint64(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .uint64);
}
pub fn sint32(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .sint32);
}
pub fn sint64(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .sint64);
}
pub fn boolean(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .bool);
}
pub fn fixed32(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .fixed32);
}
pub fn fixed64(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .fixed64);
}
pub fn sfixed32(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .sfixed32);
}
pub fn sfixed64(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .sfixed64);
}
pub fn float(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .float);
}
pub fn double(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .double);
}
pub fn string(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .string);
}
pub fn bytes(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .bytes);
}
pub fn message(comptime name: []const u8, comptime number: u29) Def {
    return fieldDef(name, number, .message);
}

pub fn repeated(comptime spec: Def) Def {
    var out = spec;
    out.repeated = true;
    return out;
}

pub fn optional(comptime spec: Def) Def {
    var out = spec;
    out.optional = true;
    return out;
}

pub fn oneof(comptime name: []const u8, comptime members: []const Def) Def {
    return .{
        .name = name,
        .number = if (members.len == 0) 1 else members[0].number,
        .kind = .message,
        .oneof = true,
        .members = members,
    };
}

pub fn map(comptime name: []const u8, comptime number: u29, comptime key: Kind, comptime value: Kind) Def {
    return .{
        .name = name,
        .number = number,
        .kind = value,
        .repeated = true,
        .map_key = key,
    };
}

/// Writes `value` from its `proto` definition. Zero and empty fields are omitted.
pub fn encode(comptime T: type, value: *const T, dst: []u8) Error!usize {
    comptime checkProto(T);
    var n: usize = 0;
    inline for (T.proto) |spec| {
        n += try writeDef(T, spec, value, dst[n..]);
    }
    return n;
}

/// Fills `out` from `src`. Strings and bytes alias `src`. Unknown fields are skipped.
/// A repeated or map field must point at the caller buffer. After decode its length is the item count.
pub fn decode(comptime T: type, src: []const u8, out: *T) Error!void {
    comptime checkProto(T);
    var caps: [T.proto.len]usize = undefined;
    inline for (T.proto, 0..) |spec, i| {
        if (spec.repeated or spec.map_key != null) {
            caps[i] = @field(out, spec.name).len;
            @field(out, spec.name) = @field(out, spec.name)[0..0];
        } else {
            caps[i] = 0;
        }
        if (spec.optional) @field(out, spec.name) = null;
        if (spec.oneof) @field(out, spec.name) = .none;
    }
    var reader = Reader.init(src);
    while (try reader.next()) |item| {
        inline for (T.proto, 0..) |spec, i| {
            if (spec.oneof) {
                inline for (spec.members) |member| {
                    if (member.number == item.number) try readOneof(T, spec, member, item, out);
                }
            } else if (spec.number == item.number) {
                try readDef(T, spec, item, out, caps[i]);
            }
        }
    }
}

fn readVarint(src: []const u8, index: *usize) error{ Truncated, Overflow }!u64 {
    var result: u64 = 0;
    var shift: u6 = 0;
    for (0..10) |n| {
        if (index.* >= src.len) return error.Truncated;
        const byte = src[index.*];
        index.* += 1;
        if (n == 9) {
            if (byte > 1) return error.Overflow;
            result |= @as(u64, byte) << 63;
            return result;
        }
        result |= @as(u64, byte & 0x7f) << shift;
        if (byte & 0x80 == 0) return result;
        shift += 7;
    }
    unreachable;
}

fn zigzagEncode(comptime T: type, value: T) @Int(.unsigned, @bitSizeOf(T)) {
    const U = @Int(.unsigned, @bitSizeOf(T));
    const bits: U = @bitCast(value);
    const sign: U = @bitCast(value >> (@bitSizeOf(T) - 1));
    return (bits << 1) ^ sign;
}

fn zigzagDecode(comptime T: type, value: @Int(.unsigned, @bitSizeOf(T))) T {
    const U = @Int(.unsigned, @bitSizeOf(T));
    const shifted: U = value >> 1;
    const sign: U = 0 -% (value & 1);
    return @bitCast(shifted ^ sign);
}

fn checkProto(comptime T: type) void {
    if (!@hasDecl(T, "proto")) @compileError(@typeName(T) ++ " needs pub const proto");
    const specs = T.proto;
    inline for (specs, 0..) |spec, i| {
        if (spec.number == 0) @compileError("protobuf field number must not be 0");
        if (!@hasField(T, spec.name)) @compileError("missing protobuf field " ++ spec.name);
        inline for (specs, 0..) |earlier, j| {
            if (j < i and earlier.number == spec.number) @compileError("duplicate protobuf field number");
        }
        const FieldT = @FieldType(T, spec.name);
        if (spec.oneof) {
            if (@typeInfo(FieldT) != .@"union") @compileError(spec.name ++ " must be a union");
            if (!@hasField(FieldT, "none")) @compileError(spec.name ++ " needs a none member");
            inline for (spec.members) |member| {
                if (!@hasField(FieldT, member.name)) @compileError("missing oneof member " ++ member.name);
            }
            continue;
        }
        if (spec.map_key) |key_kind| {
            const info = @typeInfo(FieldT);
            if (info != .pointer or info.pointer.size != .slice) @compileError(spec.name ++ " must be a slice of entries");
            const Entry = info.pointer.child;
            if (!@hasField(Entry, "key") or !@hasField(Entry, "value")) @compileError(spec.name ++ " entries need key and value");
            checkKind(@FieldType(Entry, "key"), key_kind, spec.name);
            checkKind(@FieldType(Entry, "value"), spec.kind, spec.name);
            continue;
        }
        if (spec.repeated) {
            const info = @typeInfo(FieldT);
            if (info != .pointer or info.pointer.size != .slice) @compileError(spec.name ++ " must be a slice");
            checkKind(info.pointer.child, spec.kind, spec.name);
            continue;
        }
        const Inner = if (spec.optional) blk: {
            const info = @typeInfo(FieldT);
            if (info != .optional) @compileError(spec.name ++ " must be optional");
            break :blk info.optional.child;
        } else FieldT;
        checkKind(Inner, spec.kind, spec.name);
    }
}

fn checkKind(comptime FieldT: type, comptime kind: Kind, comptime name: []const u8) void {
    switch (kind) {
        .int32, .sint32, .sfixed32 => if (FieldT != i32) @compileError(name ++ " must be i32"),
        .int64, .sint64, .sfixed64 => if (FieldT != i64) @compileError(name ++ " must be i64"),
        .uint32, .fixed32 => if (FieldT != u32) @compileError(name ++ " must be u32"),
        .uint64, .fixed64 => if (FieldT != u64) @compileError(name ++ " must be u64"),
        .bool => if (FieldT != bool) @compileError(name ++ " must be bool"),
        .float => if (FieldT != f32) @compileError(name ++ " must be f32"),
        .double => if (FieldT != f64) @compileError(name ++ " must be f64"),
        .string, .bytes => if (FieldT != []const u8) @compileError(name ++ " must be []const u8"),
        .message => if (!@hasDecl(FieldT, "proto")) @compileError(name ++ " must be a message"),
    }
}

fn varintLen(value: u64) usize {
    var n: usize = 1;
    var rest = value >> 7;
    while (rest != 0) : (rest >>= 7) n += 1;
    return n;
}

fn tagLen(number: u29, wire: Wire) usize {
    return varintLen((@as(u64, number) << 3) | @intFromEnum(wire));
}

fn messageSize(comptime T: type, value: *const T) usize {
    var n: usize = 0;
    inline for (T.proto) |spec| n += defSize(T, spec, value);
    return n;
}

fn packable(kind: Kind) bool {
    return switch (kind) {
        .string, .bytes, .message => false,
        .int32, .int64, .uint32, .uint64, .sint32, .sint64, .bool, .fixed32, .fixed64, .sfixed32, .sfixed64, .float, .double => true,
    };
}

fn defSize(comptime T: type, comptime spec: Def, value: *const T) usize {
    if (spec.oneof) {
        const tag = @field(value, spec.name);
        inline for (spec.members) |member| {
            if (std.mem.eql(u8, @tagName(tag), member.name)) {
                return oneofMemberSize(member, @field(tag, member.name));
            }
        }
        return 0;
    }
    if (spec.map_key) |key_kind| {
        var n: usize = 0;
        for (@field(value, spec.name)) |entry| {
            const payload = mapKeySize(key_kind, entry.key) + mapValueSize(spec.kind, entry.value);
            n += tagLen(spec.number, .bytes) + varintLen(payload) + payload;
        }
        return n;
    }
    if (spec.repeated) {
        const items = @field(value, spec.name);
        if (items.len == 0) return 0;
        if (packable(spec.kind)) {
            var payload: usize = 0;
            for (items) |item| payload += scalarPayload(spec.kind, item);
            return tagLen(spec.number, .bytes) + varintLen(payload) + payload;
        }
        var n: usize = 0;
        for (items) |item| n += lengthItemSize(spec, item);
        return n;
    }
    if (spec.optional) {
        const item = @field(value, spec.name) orelse return 0;
        return optionalSize(spec, item);
    }
    return singularSize(T, spec, value);
}

fn singularSize(comptime T: type, comptime spec: Def, value: *const T) usize {
    switch (spec.kind) {
        .bool => return if (@field(value, spec.name)) tagLen(spec.number, .varint) + 1 else 0,
        .int32 => {
            const item: i32 = @field(value, spec.name);
            if (item == 0) return 0;
            return tagLen(spec.number, .varint) + varintLen(@as(u64, @bitCast(@as(i64, item))));
        },
        .int64 => {
            const item: i64 = @field(value, spec.name);
            if (item == 0) return 0;
            return tagLen(spec.number, .varint) + varintLen(@bitCast(item));
        },
        .uint32 => {
            const item: u32 = @field(value, spec.name);
            if (item == 0) return 0;
            return tagLen(spec.number, .varint) + varintLen(item);
        },
        .uint64 => {
            const item: u64 = @field(value, spec.name);
            if (item == 0) return 0;
            return tagLen(spec.number, .varint) + varintLen(item);
        },
        .sint32 => {
            const item: i32 = @field(value, spec.name);
            if (item == 0) return 0;
            return tagLen(spec.number, .varint) + varintLen(zigzagEncode(i32, item));
        },
        .sint64 => {
            const item: i64 = @field(value, spec.name);
            if (item == 0) return 0;
            return tagLen(spec.number, .varint) + varintLen(zigzagEncode(i64, item));
        },
        .fixed32, .sfixed32, .float => {
            const raw: u32 = switch (spec.kind) {
                .fixed32 => @field(value, spec.name),
                .sfixed32 => @bitCast(@as(i32, @field(value, spec.name))),
                .float => @bitCast(@as(f32, @field(value, spec.name))),
                .int32, .int64, .uint32, .uint64, .sint32, .sint64, .bool, .fixed64, .sfixed64, .double, .string, .bytes, .message => unreachable,
            };
            if (raw == 0) return 0;
            return tagLen(spec.number, .fixed32) + 4;
        },
        .fixed64, .sfixed64, .double => {
            const raw: u64 = switch (spec.kind) {
                .fixed64 => @field(value, spec.name),
                .sfixed64 => @bitCast(@as(i64, @field(value, spec.name))),
                .double => @bitCast(@as(f64, @field(value, spec.name))),
                .int32, .int64, .uint32, .uint64, .sint32, .sint64, .bool, .fixed32, .sfixed32, .float, .string, .bytes, .message => unreachable,
            };
            if (raw == 0) return 0;
            return tagLen(spec.number, .fixed64) + 8;
        },
        .string, .bytes => {
            const item: []const u8 = @field(value, spec.name);
            if (item.len == 0) return 0;
            return tagLen(spec.number, .bytes) + varintLen(item.len) + item.len;
        },
        .message => {
            const Child = @FieldType(T, spec.name);
            const payload = messageSize(Child, &@field(value, spec.name));
            if (payload == 0) return 0;
            return tagLen(spec.number, .bytes) + varintLen(payload) + payload;
        },
    }
}

fn optionalSize(comptime spec: Def, item: anytype) usize {
    switch (spec.kind) {
        .bool => return tagLen(spec.number, .varint) + 1,
        .int32, .sint32 => return tagLen(spec.number, .varint) + varintLen(if (spec.kind == .sint32) zigzagEncode(i32, item) else @as(u64, @bitCast(@as(i64, item)))),
        .int64, .sint64 => return tagLen(spec.number, .varint) + varintLen(if (spec.kind == .sint64) zigzagEncode(i64, item) else @as(u64, @bitCast(item))),
        .uint32, .uint64 => return tagLen(spec.number, .varint) + varintLen(item),
        .fixed32, .sfixed32, .float => return tagLen(spec.number, .fixed32) + 4,
        .fixed64, .sfixed64, .double => return tagLen(spec.number, .fixed64) + 8,
        .string, .bytes => return tagLen(spec.number, .bytes) + varintLen(item.len) + item.len,
        .message => {
            const payload = messageSize(@TypeOf(item), &item);
            return tagLen(spec.number, .bytes) + varintLen(payload) + payload;
        },
    }
}

fn oneofMemberSize(comptime member: Def, item: anytype) usize {
    return optionalSize(member, item);
}

fn scalarPayload(comptime kind: Kind, item: anytype) usize {
    return switch (kind) {
        .bool => 1,
        .int32 => varintLen(@as(u64, @bitCast(@as(i64, item)))),
        .int64 => varintLen(@bitCast(item)),
        .uint32, .uint64 => varintLen(item),
        .sint32 => varintLen(zigzagEncode(i32, item)),
        .sint64 => varintLen(zigzagEncode(i64, item)),
        .fixed32, .sfixed32, .float => 4,
        .fixed64, .sfixed64, .double => 8,
        .string, .bytes, .message => 0,
    };
}

fn lengthItemSize(comptime spec: Def, item: anytype) usize {
    switch (spec.kind) {
        .string, .bytes => return tagLen(spec.number, .bytes) + varintLen(item.len) + item.len,
        .message => {
            const payload = messageSize(@TypeOf(item), &item);
            return tagLen(spec.number, .bytes) + varintLen(payload) + payload;
        },
        .int32, .int64, .uint32, .uint64, .sint32, .sint64, .bool, .fixed32, .fixed64, .sfixed32, .sfixed64, .float, .double => return 0,
    }
}

fn mapKeySize(comptime kind: Kind, key: anytype) usize {
    return switch (kind) {
        .string => tagLen(1, .bytes) + varintLen(key.len) + key.len,
        .int32 => tagLen(1, .varint) + varintLen(@as(u64, @bitCast(@as(i64, key)))),
        .int64, .uint32, .uint64, .sint32, .sint64, .bool, .fixed32, .fixed64, .sfixed32, .sfixed64, .float, .double, .bytes, .message => 0,
    };
}

fn mapValueSize(comptime kind: Kind, value: anytype) usize {
    return switch (kind) {
        .string, .bytes => tagLen(2, .bytes) + varintLen(value.len) + value.len,
        .int32 => tagLen(2, .varint) + varintLen(@as(u64, @bitCast(@as(i64, value)))),
        .bool => tagLen(2, .varint) + 1,
        .int64, .uint32, .uint64, .sint32, .sint64, .fixed32, .fixed64, .sfixed32, .sfixed64, .float, .double, .message => 0,
    };
}

fn writeDef(comptime T: type, comptime spec: Def, value: *const T, dst: []u8) Error!usize {
    if (defSize(T, spec, value) == 0) return 0;
    if (spec.oneof) {
        const tag = @field(value, spec.name);
        inline for (spec.members) |member| {
            if (std.mem.eql(u8, @tagName(tag), member.name)) {
                return writeScalarOrLen(member, @field(tag, member.name), dst);
            }
        }
        return 0;
    }
    if (spec.map_key) |key_kind| {
        var n: usize = 0;
        for (@field(value, spec.name)) |entry| {
            var payload: [512]u8 = undefined;
            var pn: usize = 0;
            pn += try writeMapKey(key_kind, entry.key, payload[pn..]);
            pn += try writeMapValue(spec.kind, entry.value, payload[pn..]);
            n += try writeTag(dst[n..], spec.number, .bytes);
            n += try writeVarint(dst[n..], pn);
            if (dst.len - n < pn) return error.NoSpace;
            @memcpy(dst[n..][0..pn], payload[0..pn]);
            n += pn;
        }
        return n;
    }
    if (spec.repeated) {
        const items = @field(value, spec.name);
        if (packable(spec.kind)) {
            var payload: [1024]u8 = undefined;
            var pn: usize = 0;
            for (items) |item| pn += try writePackedScalar(spec.kind, item, payload[pn..]);
            var n = try writeTag(dst, spec.number, .bytes);
            n += try writeVarint(dst[n..], pn);
            if (dst.len - n < pn) return error.NoSpace;
            @memcpy(dst[n..][0..pn], payload[0..pn]);
            return n + pn;
        }
        var n: usize = 0;
        for (items) |item| n += try writeScalarOrLen(spec, item, dst[n..]);
        return n;
    }
    if (spec.optional) {
        return writeScalarOrLen(spec, @field(value, spec.name).?, dst);
    }
    return writeSingular(T, spec, value, dst);
}

fn writeSingular(comptime T: type, comptime spec: Def, value: *const T, dst: []u8) Error!usize {
    switch (spec.kind) {
        .bool => return writeBool(dst, spec.number, @field(value, spec.name)),
        .int32 => return writeInt32(dst, spec.number, @field(value, spec.name)),
        .int64 => return writeInt64(dst, spec.number, @field(value, spec.name)),
        .uint32, .uint64 => return writeUint(dst, spec.number, @field(value, spec.name)),
        .sint32 => return writeSint32(dst, spec.number, @field(value, spec.name)),
        .sint64 => return writeSint64(dst, spec.number, @field(value, spec.name)),
        .fixed32 => return writeFixed32(dst, spec.number, @field(value, spec.name)),
        .fixed64 => return writeFixed64(dst, spec.number, @field(value, spec.name)),
        .sfixed32 => return writeSfixed32(dst, spec.number, @field(value, spec.name)),
        .sfixed64 => return writeSfixed64(dst, spec.number, @field(value, spec.name)),
        .float => return writeFloat(dst, spec.number, @field(value, spec.name)),
        .double => return writeDouble(dst, spec.number, @field(value, spec.name)),
        .string, .bytes => return writeBytes(dst, spec.number, @field(value, spec.name)),
        .message => {
            const Child = @FieldType(T, spec.name);
            const payload = messageSize(Child, &@field(value, spec.name));
            var n = try writeTag(dst, spec.number, .bytes);
            n += try writeVarint(dst[n..], payload);
            n += try encode(Child, &@field(value, spec.name), dst[n..]);
            return n;
        },
    }
}

fn writeScalarOrLen(comptime spec: Def, item: anytype, dst: []u8) Error!usize {
    switch (spec.kind) {
        .bool => return writeBool(dst, spec.number, item),
        .int32 => return writeInt32(dst, spec.number, item),
        .int64 => return writeInt64(dst, spec.number, item),
        .uint32, .uint64 => return writeUint(dst, spec.number, item),
        .sint32 => return writeSint32(dst, spec.number, item),
        .sint64 => return writeSint64(dst, spec.number, item),
        .fixed32 => return writeFixed32(dst, spec.number, item),
        .fixed64 => return writeFixed64(dst, spec.number, item),
        .sfixed32 => return writeSfixed32(dst, spec.number, item),
        .sfixed64 => return writeSfixed64(dst, spec.number, item),
        .float => return writeFloat(dst, spec.number, item),
        .double => return writeDouble(dst, spec.number, item),
        .string, .bytes => return writeBytes(dst, spec.number, item),
        .message => {
            const payload = messageSize(@TypeOf(item), &item);
            var n = try writeTag(dst, spec.number, .bytes);
            n += try writeVarint(dst[n..], payload);
            n += try encode(@TypeOf(item), &item, dst[n..]);
            return n;
        },
    }
}

fn writePackedScalar(comptime kind: Kind, item: anytype, dst: []u8) Error!usize {
    return switch (kind) {
        .bool => writeVarint(dst, @intFromBool(item)),
        .int32 => writeVarint(dst, @as(u64, @bitCast(@as(i64, item)))),
        .int64 => writeVarint(dst, @bitCast(item)),
        .uint32, .uint64 => writeVarint(dst, item),
        .sint32 => writeVarint(dst, zigzagEncode(i32, item)),
        .sint64 => writeVarint(dst, zigzagEncode(i64, item)),
        .fixed32 => blk: {
            if (dst.len < 4) return error.NoSpace;
            std.mem.writeInt(u32, dst[0..4], item, .little);
            break :blk 4;
        },
        .fixed64 => blk: {
            if (dst.len < 8) return error.NoSpace;
            std.mem.writeInt(u64, dst[0..8], item, .little);
            break :blk 8;
        },
        .sfixed32 => writePackedScalar(.fixed32, @as(u32, @bitCast(item)), dst),
        .sfixed64 => writePackedScalar(.fixed64, @as(u64, @bitCast(item)), dst),
        .float => writePackedScalar(.fixed32, @as(u32, @bitCast(item)), dst),
        .double => writePackedScalar(.fixed64, @as(u64, @bitCast(item)), dst),
        .string, .bytes, .message => error.BadWire,
    };
}

fn writeMapKey(comptime kind: Kind, key: anytype, dst: []u8) Error!usize {
    return switch (kind) {
        .string => writeBytes(dst, 1, key),
        .int32 => writeInt32(dst, 1, key),
        .int64, .uint32, .uint64, .sint32, .sint64, .bool, .fixed32, .fixed64, .sfixed32, .sfixed64, .float, .double, .bytes, .message => error.BadWire,
    };
}

fn writeMapValue(comptime kind: Kind, value: anytype, dst: []u8) Error!usize {
    return switch (kind) {
        .string, .bytes => writeBytes(dst, 2, value),
        .int32 => writeInt32(dst, 2, value),
        .bool => writeBool(dst, 2, value),
        .int64, .uint32, .uint64, .sint32, .sint64, .fixed32, .fixed64, .sfixed32, .sfixed64, .float, .double, .message => error.BadWire,
    };
}

fn readDef(comptime T: type, comptime spec: Def, item: Field, out: *T, cap: usize) Error!void {
    if (spec.map_key) |key_kind| {
        const raw = try asBytes(item);
        var entry: @typeInfo(@FieldType(T, spec.name)).pointer.child = undefined;
        try readMapEntry(key_kind, spec.kind, raw, &entry);
        try appendItem(T, spec, out, cap, entry);
        return;
    }
    if (spec.repeated) {
        if (packable(spec.kind) and item.wire == .bytes) {
            try readPacked(T, spec, item.bytes, out, cap);
            return;
        }
        const value = try readScalarOrLen(spec, item, @typeInfo(@FieldType(T, spec.name)).pointer.child);
        try appendItem(T, spec, out, cap, value);
        return;
    }
    if (spec.optional) {
        @field(out, spec.name) = try readScalarOrLen(spec, item, @typeInfo(@FieldType(T, spec.name)).optional.child);
        return;
    }
    try readSingular(T, spec, item, out);
}

fn readOneof(comptime T: type, comptime spec: Def, comptime member: Def, item: Field, out: *T) Error!void {
    const U = @FieldType(T, spec.name);
    const value = try readScalarOrLen(member, item, @FieldType(U, member.name));
    @field(out, spec.name) = @unionInit(U, member.name, value);
}

fn appendItem(comptime T: type, comptime spec: Def, out: *T, cap: usize, value: anytype) Error!void {
    const slice = @field(out, spec.name);
    if (slice.len >= cap) return error.NoSpace;
    const ptr = @constCast(slice.ptr);
    ptr[slice.len] = value;
    @field(out, spec.name) = ptr[0 .. slice.len + 1];
}

fn readPacked(comptime T: type, comptime spec: Def, src: []const u8, out: *T, cap: usize) Error!void {
    const Child = @typeInfo(@FieldType(T, spec.name)).pointer.child;
    switch (spec.kind) {
        .fixed32, .sfixed32, .float => {
            var list = Fixed32List.init(src);
            while (try list.next()) |raw| {
                const value: Child = switch (spec.kind) {
                    .fixed32 => raw,
                    .sfixed32 => @bitCast(raw),
                    .float => @bitCast(raw),
                    .int32, .int64, .uint32, .uint64, .sint32, .sint64, .bool, .fixed64, .sfixed64, .double, .string, .bytes, .message => unreachable,
                };
                try appendItem(T, spec, out, cap, value);
            }
        },
        .fixed64, .sfixed64, .double => {
            var list = Fixed64List.init(src);
            while (try list.next()) |raw| {
                const value: Child = switch (spec.kind) {
                    .fixed64 => raw,
                    .sfixed64 => @bitCast(raw),
                    .double => @bitCast(raw),
                    .int32, .int64, .uint32, .uint64, .sint32, .sint64, .bool, .fixed32, .sfixed32, .float, .string, .bytes, .message => unreachable,
                };
                try appendItem(T, spec, out, cap, value);
            }
        },
        .int32, .int64, .uint32, .uint64, .sint32, .sint64, .bool => {
            var list = VarintList.init(src);
            while (try list.next()) |raw| {
                const fake: Field = .{ .number = spec.number, .wire = .varint, .varint = raw };
                const value = try readScalarOrLen(spec, fake, Child);
                try appendItem(T, spec, out, cap, value);
            }
        },
        .string, .bytes, .message => return error.BadWire,
    }
}

fn readScalarOrLen(comptime spec: Def, item: Field, comptime Child: type) Error!Child {
    return switch (spec.kind) {
        .bool => try asBool(item),
        .int32 => try asInt32(item),
        .int64 => try asInt64(item),
        .uint32 => try asUint32(item),
        .uint64 => try asUint64(item),
        .sint32 => try asSint32(item),
        .sint64 => try asSint64(item),
        .fixed32 => try asFixed32(item),
        .fixed64 => try asFixed64(item),
        .sfixed32 => try asSfixed32(item),
        .sfixed64 => try asSfixed64(item),
        .float => try asFloat(item),
        .double => try asDouble(item),
        .string, .bytes => try asBytes(item),
        .message => blk: {
            var child: Child = .{};
            try decode(Child, try asBytes(item), &child);
            break :blk child;
        },
    };
}

fn readMapEntry(comptime key_kind: Kind, comptime value_kind: Kind, src: []const u8, entry: anytype) Error!void {
    var reader = Reader.init(src);
    while (try reader.next()) |item| {
        if (item.number == 1) {
            entry.key = switch (key_kind) {
                .string => try asBytes(item),
                .int32 => try asInt32(item),
                .int64, .uint32, .uint64, .sint32, .sint64, .bool, .fixed32, .fixed64, .sfixed32, .sfixed64, .float, .double, .bytes, .message => return error.BadWire,
            };
        } else if (item.number == 2) {
            entry.value = switch (value_kind) {
                .string, .bytes => try asBytes(item),
                .int32 => try asInt32(item),
                .bool => try asBool(item),
                .int64, .uint32, .uint64, .sint32, .sint64, .fixed32, .fixed64, .sfixed32, .sfixed64, .float, .double, .message => return error.BadWire,
            };
        }
    }
}

fn readSingular(comptime T: type, comptime spec: Def, item: Field, out: *T) Error!void {
    switch (spec.kind) {
        .bool => @field(out, spec.name) = try asBool(item),
        .int32 => @field(out, spec.name) = try asInt32(item),
        .int64 => @field(out, spec.name) = try asInt64(item),
        .uint32 => @field(out, spec.name) = try asUint32(item),
        .uint64 => @field(out, spec.name) = try asUint64(item),
        .sint32 => @field(out, spec.name) = try asSint32(item),
        .sint64 => @field(out, spec.name) = try asSint64(item),
        .fixed32 => @field(out, spec.name) = try asFixed32(item),
        .fixed64 => @field(out, spec.name) = try asFixed64(item),
        .sfixed32 => @field(out, spec.name) = try asSfixed32(item),
        .sfixed64 => @field(out, spec.name) = try asSfixed64(item),
        .float => @field(out, spec.name) = try asFloat(item),
        .double => @field(out, spec.name) = try asDouble(item),
        .string, .bytes => @field(out, spec.name) = try asBytes(item),
        .message => {
            const Child = @FieldType(T, spec.name);
            try decode(Child, try asBytes(item), &@field(out, spec.name));
        },
    }
}

fn first(src: []const u8) !Field {
    var reader = Reader.init(src);
    return (try reader.next()) orelse return error.Truncated;
}

test "official int32 and string encodings" {
    const int_wire = [_]u8{ 0x08, 0x96, 0x01 };
    const int_field = try first(&int_wire);
    try std.testing.expectEqual(@as(u29, 1), int_field.number);
    try std.testing.expectEqual(@as(i32, 150), try asInt32(int_field));
    var int_buf: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try writeInt32(&int_buf, 1, 150));
    try std.testing.expectEqualSlices(u8, &int_wire, &int_buf);

    const str_wire = [_]u8{ 0x12, 0x07, 't', 'e', 's', 't', 'i', 'n', 'g' };
    const str_field = try first(&str_wire);
    try std.testing.expectEqual(@as(u29, 2), str_field.number);
    try std.testing.expectEqualStrings("testing", try asBytes(str_field));
    var str_buf: [9]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 9), try writeBytes(&str_buf, 2, "testing"));
    try std.testing.expectEqualSlices(u8, &str_wire, &str_buf);
}

test "scalars round trip" {
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    n += try writeBool(buf[n..], 1, true);
    n += try writeSint32(buf[n..], 2, -1);
    n += try writeSint64(buf[n..], 3, -2);
    n += try writeInt64(buf[n..], 4, -1);
    n += try writeFixed32(buf[n..], 5, 0x12345678);
    n += try writeFixed64(buf[n..], 6, 0x0102030405060708);
    n += try writeSfixed32(buf[n..], 7, -32);
    n += try writeFloat(buf[n..], 8, 1.0);
    n += try writeDouble(buf[n..], 9, -2.5);
    n += try writeBytes(buf[n..], 10, "");

    var reader = Reader.init(buf[0..n]);
    try std.testing.expect(try asBool((try reader.next()).?));
    try std.testing.expectEqual(@as(i32, -1), try asSint32((try reader.next()).?));
    try std.testing.expectEqual(@as(i64, -2), try asSint64((try reader.next()).?));
    try std.testing.expectEqual(@as(i64, -1), try asInt64((try reader.next()).?));
    try std.testing.expectEqual(@as(u32, 0x12345678), try asFixed32((try reader.next()).?));
    try std.testing.expectEqual(@as(u64, 0x0102030405060708), try asFixed64((try reader.next()).?));
    try std.testing.expectEqual(@as(i32, -32), try asSfixed32((try reader.next()).?));
    try std.testing.expectEqual(@as(f32, 1.0), try asFloat((try reader.next()).?));
    try std.testing.expectEqual(@as(f64, -2.5), try asDouble((try reader.next()).?));
    try std.testing.expectEqual(@as(usize, 0), (try asBytes((try reader.next()).?)).len);
    try std.testing.expect((try reader.next()) == null);
}

test "packed repeated and nested message" {
    var packed_raw: [8]u8 = undefined;
    var pn: usize = 0;
    pn += try writeVarint(packed_raw[pn..], 1);
    pn += try writeVarint(packed_raw[pn..], 2);
    pn += try writeVarint(packed_raw[pn..], 150);

    var inner: [8]u8 = undefined;
    const inner_n = try writeBytes(&inner, 1, "bolt");

    var buf: [32]u8 = undefined;
    var n: usize = 0;
    n += try writeBytes(buf[n..], 4, packed_raw[0..pn]);
    n += try writeBytes(buf[n..], 5, inner[0..inner_n]);

    var reader = Reader.init(buf[0..n]);
    const packed_field = (try reader.next()).?;
    var list = VarintList.init(try asBytes(packed_field));
    try std.testing.expectEqual(@as(u64, 1), (try list.next()).?);
    try std.testing.expectEqual(@as(u64, 2), (try list.next()).?);
    try std.testing.expectEqual(@as(u64, 150), (try list.next()).?);
    try std.testing.expect((try list.next()) == null);

    var nested = Reader.init(try asBytes((try reader.next()).?));
    try std.testing.expectEqualStrings("bolt", try asBytes((try nested.next()).?));
    try std.testing.expect((try reader.next()) == null);
}

test "unknown field is skipped and bad input fails" {
    const wire = [_]u8{ 0x18, 0x01, 0x0a, 0x04, 'b', 'o', 'l', 't' };
    var reader = Reader.init(&wire);
    const skipped = (try reader.next()).?;
    try std.testing.expectEqual(@as(u29, 3), skipped.number);
    try std.testing.expectEqualStrings("bolt", try asBytes((try reader.next()).?));

    try std.testing.expectError(error.Truncated, first(&[_]u8{0x80}));
    try std.testing.expectError(error.BadField, first(&[_]u8{0x00}));
    try std.testing.expectError(error.BadWire, first(&[_]u8{0x0b}));
    try std.testing.expectError(error.Overflow, first(&[_]u8{ 0x08, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x02 }));
    try std.testing.expectError(error.Truncated, first(&[_]u8{ 0x0a, 0x02, 'x' }));
    try std.testing.expectError(error.BadWire, asBytes(try first(&[_]u8{ 0x08, 0x01 })));

    var tiny: [1]u8 = undefined;
    try std.testing.expectError(error.NoSpace, writeBytes(&tiny, 1, "ab"));
    try std.testing.expectError(error.BadField, writeUint(tiny[0..], 0, 1));

    const odd = [_]u8{ 1, 2, 3 };
    var words = Fixed32List.init(&odd);
    try std.testing.expectError(error.Truncated, words.next());
    var longs = Fixed64List.init(&odd);
    try std.testing.expectError(error.Truncated, longs.next());

    var packed_fixed: [8]u8 = undefined;
    std.mem.writeInt(u32, packed_fixed[0..4], 7, .little);
    std.mem.writeInt(u32, packed_fixed[4..8], 8, .little);
    var fixed_list = Fixed32List.init(&packed_fixed);
    try std.testing.expectEqual(@as(u32, 7), (try fixed_list.next()).?);
    try std.testing.expectEqual(@as(u32, 8), (try fixed_list.next()).?);
    try std.testing.expect((try fixed_list.next()) == null);
}

const HelloMsg = struct {
    name: []const u8 = "",
    id: i32 = 0,
    pub const proto = .{
        string("name", 1),
        int32("id", 2),
    };
};

const InnerMsg = struct {
    name: []const u8 = "",
    pub const proto = .{
        string("name", 1),
    };
};

const OuterMsg = struct {
    inner: InnerMsg = .{},
    pub const proto = .{
        message("inner", 1),
    };
};

test "proto definition generates encode and decode" {
    var hello: HelloMsg = .{ .name = "bolt" };
    var buf: [16]u8 = undefined;
    const n = try encode(HelloMsg, &hello, &buf);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x0a, 0x04, 'b', 'o', 'l', 't' }, buf[0..n]);

    var back: HelloMsg = .{};
    try decode(HelloMsg, buf[0..n], &back);
    try std.testing.expectEqualStrings("bolt", back.name);
    try std.testing.expectEqual(@as(i32, 0), back.id);

    var both: HelloMsg = .{ .name = "testing", .id = 150 };
    var wide: [16]u8 = undefined;
    const wn = try encode(HelloMsg, &both, &wide);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x0a, 0x07, 't', 'e', 's', 't', 'i', 'n', 'g', 0x10, 0x96, 0x01 }, wide[0..wn]);

    var nested: OuterMsg = .{ .inner = .{ .name = "bolt" } };
    var nest_buf: [16]u8 = undefined;
    const nn = try encode(OuterMsg, &nested, &nest_buf);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x0a, 0x06, 0x0a, 0x04, 'b', 'o', 'l', 't' }, nest_buf[0..nn]);
    nest_buf[nn] = 0x10;
    nest_buf[nn + 1] = 0x01;
    var nest_back: OuterMsg = .{};
    try decode(OuterMsg, nest_buf[0 .. nn + 2], &nest_back);
    try std.testing.expectEqualStrings("bolt", nest_back.inner.name);
}

test "packed and unpacked repeated int32" {
    const Msg = struct {
        ids: []i32 = &.{},
        pub const proto = .{repeated(int32("ids", 1))};
    };
    var store: [4]i32 = undefined;
    var msg: Msg = .{ .ids = &store };
    var packed_src: [8]u8 = undefined;
    var pn: usize = 0;
    packed_src[pn] = 0x0a;
    pn += 1;
    packed_src[pn] = 4;
    pn += 1;
    pn += try writeVarint(packed_src[pn..], 1);
    pn += try writeVarint(packed_src[pn..], 2);
    pn += try writeVarint(packed_src[pn..], 150);
    try decode(Msg, packed_src[0..pn], &msg);
    try std.testing.expectEqual(@as(usize, 3), msg.ids.len);
    try std.testing.expectEqual(@as(i32, 150), msg.ids[2]);

    var unpacked: [12]u8 = undefined;
    var un: usize = 0;
    un += try writeInt32(unpacked[un..], 1, 1);
    un += try writeInt32(unpacked[un..], 1, 2);
    un += try writeInt32(unpacked[un..], 1, 150);
    msg.ids = &store;
    try decode(Msg, unpacked[0..un], &msg);
    try std.testing.expectEqual(@as(usize, 3), msg.ids.len);

    var out: [16]u8 = undefined;
    const n = try encode(Msg, &msg, &out);
    var back_store: [4]i32 = undefined;
    var back: Msg = .{ .ids = &back_store };
    try decode(Msg, out[0..n], &back);
    try std.testing.expectEqualSlices(i32, msg.ids, back.ids);

    var tiny: [1]i32 = undefined;
    var small: Msg = .{ .ids = &tiny };
    try std.testing.expectError(error.NoSpace, decode(Msg, packed_src[0..pn], &small));
}

test "repeated strings and nested messages skip an unknown field" {
    const Inner = struct {
        name: []const u8 = "",
        pub const proto = .{string("name", 1)};
    };
    const Msg = struct {
        names: [][]const u8 = &.{},
        items: []Inner = &.{},
        pub const proto = .{
            repeated(string("names", 1)),
            repeated(message("items", 2)),
        };
    };
    var wire: [64]u8 = undefined;
    var n: usize = 0;
    n += try writeBytes(wire[n..], 1, "a");
    n += try writeUint(wire[n..], 9, 1);
    n += try writeBytes(wire[n..], 1, "b");
    var inner_buf: [8]u8 = undefined;
    const inner_n = try writeBytes(&inner_buf, 1, "bolt");
    n += try writeBytes(wire[n..], 2, inner_buf[0..inner_n]);

    var names: [4][]const u8 = undefined;
    var items: [2]Inner = undefined;
    var msg: Msg = .{ .names = &names, .items = &items };
    try decode(Msg, wire[0..n], &msg);
    try std.testing.expectEqual(@as(usize, 2), msg.names.len);
    try std.testing.expectEqualStrings("a", msg.names[0]);
    try std.testing.expectEqualStrings("b", msg.names[1]);
    try std.testing.expectEqual(@as(usize, 1), msg.items.len);
    try std.testing.expectEqualStrings("bolt", msg.items[0].name);

    var out: [64]u8 = undefined;
    const written = try encode(Msg, &msg, &out);
    var names2: [4][]const u8 = undefined;
    var items2: [2]Inner = undefined;
    var back: Msg = .{ .names = &names2, .items = &items2 };
    try decode(Msg, out[0..written], &back);
    try std.testing.expectEqualStrings("bolt", back.items[0].name);
}

test "optional integer and string keep presence" {
    const Msg = struct {
        id: ?i32 = null,
        name: ?[]const u8 = null,
        pub const proto = .{
            optional(int32("id", 1)),
            optional(string("name", 2)),
        };
    };
    var empty: Msg = .{};
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try encode(Msg, &empty, &buf));

    var zero: Msg = .{ .id = 0 };
    const n = try encode(Msg, &zero, &buf);
    try std.testing.expect(n > 0);
    var back: Msg = .{};
    try decode(Msg, buf[0..n], &back);
    try std.testing.expectEqual(@as(?i32, 0), back.id);
    try std.testing.expect(back.name == null);

    var named: Msg = .{ .name = "bolt" };
    const sn = try encode(Msg, &named, &buf);
    var named_back: Msg = .{};
    try decode(Msg, buf[0..sn], &named_back);
    try std.testing.expectEqualStrings("bolt", named_back.name.?);
}

test "oneof keeps one member" {
    const Msg = struct {
        choice: union(enum) { none, name: []const u8, id: i32 } = .none,
        pub const proto = .{
            oneof("choice", &.{
                string("name", 1),
                int32("id", 2),
            }),
        };
    };
    var none: Msg = .{};
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try encode(Msg, &none, &buf));

    var named: Msg = .{ .choice = .{ .name = "bolt" } };
    const n = try encode(Msg, &named, &buf);
    var back: Msg = .{};
    try decode(Msg, buf[0..n], &back);
    try std.testing.expectEqualStrings("bolt", back.choice.name);

    var both: [8]u8 = undefined;
    var bn: usize = 0;
    bn += try writeBytes(both[bn..], 1, "bolt");
    bn += try writeInt32(both[bn..], 2, 7);
    try decode(Msg, both[0..bn], &back);
    try std.testing.expectEqual(@as(i32, 7), back.choice.id);
}

test "map string and int32 keys" {
    const StrEntry = struct { key: []const u8 = "", value: i32 = 0 };
    const IntEntry = struct { key: i32 = 0, value: []const u8 = "" };
    const Msg = struct {
        labels: []StrEntry = &.{},
        ids: []IntEntry = &.{},
        pub const proto = .{
            map("labels", 1, .string, .int32),
            map("ids", 2, .int32, .string),
        };
    };
    var labels = [_]StrEntry{ .{ .key = "a", .value = 1 }, .{ .key = "b", .value = 2 } };
    var ids = [_]IntEntry{.{ .key = 3, .value = "c" }};
    const msg: Msg = .{ .labels = &labels, .ids = &ids };
    var buf: [64]u8 = undefined;
    const n = try encode(Msg, &msg, &buf);

    var label_store: [4]StrEntry = undefined;
    var id_store: [4]IntEntry = undefined;
    var back: Msg = .{ .labels = &label_store, .ids = &id_store };
    try decode(Msg, buf[0..n], &back);
    try std.testing.expectEqual(@as(usize, 2), back.labels.len);
    try std.testing.expectEqualStrings("a", back.labels[0].key);
    try std.testing.expectEqual(@as(i32, 2), back.labels[1].value);
    try std.testing.expectEqual(@as(i32, 3), back.ids[0].key);
    try std.testing.expectEqualStrings("c", back.ids[0].value);

    var tiny: [1]StrEntry = undefined;
    var small: Msg = .{ .labels = &tiny, .ids = &id_store };
    var two: [64]u8 = undefined;
    var tn: usize = 0;
    const only_labels: Msg = .{ .labels = &labels };
    tn = try encode(Msg, &only_labels, &two);
    try std.testing.expectError(error.NoSpace, decode(Msg, two[0..tn], &small));
}

test "generated hello struct round-trips name" {
    const gen = @import("proto_gen.zig");
    const src =
        \\syntax = "proto3";
        \\message Hello {
        \\  string name = 1;
        \\}
    ;
    var zig_src: [512]u8 = undefined;
    const zn = try gen.writeZig(src, &zig_src);
    try std.testing.expect(std.mem.find(u8, zig_src[0..zn], "bolt.protobuf.string(\"name\", 1)") != null);

    const Hello = struct {
        name: []const u8 = "",
        pub const proto = .{string("name", 1)};
    };
    const hello: Hello = .{ .name = "bolt" };
    var buf: [16]u8 = undefined;
    const n = try encode(Hello, &hello, &buf);
    var back: Hello = .{};
    try decode(Hello, buf[0..n], &back);
    try std.testing.expectEqualStrings("bolt", back.name);
}
