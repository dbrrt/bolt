const std = @import("std");

pub const Error = error{ BadProto, NoSpace };

/// Writes a Zig struct with a `proto` list for each proto3 message in `src`.
pub fn writeZig(src: []const u8, dst: []u8) Error!usize {
    if (std.mem.find(u8, src, "syntax") == null or std.mem.find(u8, src, "proto3") == null) return error.BadProto;
    var n: usize = 0;
    n += try put(dst[n..], "const bolt = @import(\"bolt\");\n\n");
    var rest = src;
    while (std.mem.find(u8, rest, "message ")) |at| {
        rest = rest[at + "message ".len ..];
        const name_end = identEnd(rest);
        if (name_end == 0) return error.BadProto;
        const name = rest[0..name_end];
        const body_at = std.mem.findScalar(u8, rest, '{') orelse return error.BadProto;
        const body_end = matchingBrace(rest[body_at..]) orelse return error.BadProto;
        const body = rest[body_at + 1 .. body_at + body_end];
        n += try writeMessage(dst[n..], name, body);
        rest = rest[body_at + body_end + 1 ..];
    }
    if (n == "const bolt = @import(\"bolt\");\n\n".len) return error.BadProto;
    return n;
}

fn writeMessage(dst: []u8, name: []const u8, body: []const u8) Error!usize {
    var n: usize = 0;
    n += try put(dst[n..], "pub const ");
    n += try put(dst[n..], name);
    n += try put(dst[n..], " = struct {\n");
    var fields: [32]Field = undefined;
    const count = try parseFields(body, &fields);
    for (fields[0..count]) |field| {
        n += try put(dst[n..], "    ");
        n += try put(dst[n..], field.name);
        n += try put(dst[n..], ": ");
        n += try put(dst[n..], field.zig_type);
        n += try put(dst[n..], " = ");
        n += try put(dst[n..], field.zig_default);
        n += try put(dst[n..], ",\n");
    }
    n += try put(dst[n..], "    pub const proto = .{\n");
    for (fields[0..count]) |field| {
        n += try put(dst[n..], "        ");
        n += try put(dst[n..], field.helper);
        n += try put(dst[n..], ",\n");
    }
    n += try put(dst[n..], "    };\n};\n\n");
    return n;
}

const Field = struct {
    name: []const u8,
    zig_type: []const u8,
    zig_default: []const u8,
    helper: []const u8,
    helper_buf: [160]u8 = undefined,
    type_buf: [64]u8 = undefined,
};

fn parseFields(body: []const u8, out: []Field) Error!usize {
    var count: usize = 0;
    var rest = body;
    while (rest.len > 0) {
        rest = std.mem.trim(u8, rest, " \t\r\n");
        if (rest.len == 0) break;
        if (std.mem.startsWith(u8, rest, "message ") or std.mem.startsWith(u8, rest, "oneof ") or std.mem.startsWith(u8, rest, "map<") or std.mem.startsWith(u8, rest, "optional ") or std.mem.startsWith(u8, rest, "repeated ") or identEnd(rest) > 0) {
            if (count >= out.len) return error.NoSpace;
            const parsed = try parseOne(rest);
            out[count] = parsed.field;
            out[count].helper = out[count].helper_buf[0..parsed.field.helper.len];
            count += 1;
            rest = parsed.rest;
            continue;
        }
        const nl = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        rest = rest[nl..];
    }
    return count;
}

const Parsed = struct { field: Field, rest: []const u8 };

fn parseOne(src: []const u8) Error!Parsed {
    var rest = src;
    var repeated = false;
    var optional = false;
    if (std.mem.startsWith(u8, rest, "repeated ")) {
        repeated = true;
        rest = std.mem.trim(u8, rest["repeated ".len..], " \t");
    } else if (std.mem.startsWith(u8, rest, "optional ")) {
        optional = true;
        rest = std.mem.trim(u8, rest["optional ".len..], " \t");
    }
    if (std.mem.startsWith(u8, rest, "map<")) return error.BadProto;
    if (std.mem.startsWith(u8, rest, "oneof ")) return error.BadProto;
    const type_end = identEnd(rest);
    if (type_end == 0) return error.BadProto;
    const ty = rest[0..type_end];
    rest = std.mem.trim(u8, rest[type_end..], " \t");
    const name_end = identEnd(rest);
    if (name_end == 0) return error.BadProto;
    const name = rest[0..name_end];
    rest = std.mem.trim(u8, rest[name_end..], " \t");
    if (rest.len == 0 or rest[0] != '=') return error.BadProto;
    rest = std.mem.trim(u8, rest[1..], " \t");
    const num_end = digitEnd(rest);
    if (num_end == 0) return error.BadProto;
    const number = rest[0..num_end];
    rest = rest[num_end..];
    if (std.mem.findScalar(u8, rest, ';')) |semi| rest = rest[semi + 1 ..] else return error.BadProto;

    var field: Field = .{
        .name = name,
        .zig_type = zigType(ty, repeated, optional),
        .zig_default = zigDefault(ty, repeated, optional),
        .helper = "",
    };
    var hn: usize = 0;
    if (repeated) hn += try put(field.helper_buf[hn..], "bolt.protobuf.repeated(");
    if (optional) hn += try put(field.helper_buf[hn..], "bolt.protobuf.optional(");
    hn += try put(field.helper_buf[hn..], "bolt.protobuf.");
    hn += try put(field.helper_buf[hn..], helperName(ty));
    hn += try put(field.helper_buf[hn..], "(\"");
    hn += try put(field.helper_buf[hn..], name);
    hn += try put(field.helper_buf[hn..], "\", ");
    hn += try put(field.helper_buf[hn..], number);
    hn += try put(field.helper_buf[hn..], ")");
    if (optional) hn += try put(field.helper_buf[hn..], ")");
    if (repeated) hn += try put(field.helper_buf[hn..], ")");
    field.helper = field.helper_buf[0..hn];
    return .{ .field = field, .rest = rest };
}

fn zigType(ty: []const u8, repeated: bool, optional: bool) []const u8 {
    if (repeated) {
        if (std.mem.eql(u8, ty, "string") or std.mem.eql(u8, ty, "bytes")) return "[][]const u8";
        if (std.mem.eql(u8, ty, "int32")) return "[]i32";
        if (std.mem.eql(u8, ty, "bool")) return "[]bool";
        return "[]i32";
    }
    if (optional) {
        if (std.mem.eql(u8, ty, "string") or std.mem.eql(u8, ty, "bytes")) return "?[]const u8";
        if (std.mem.eql(u8, ty, "int32")) return "?i32";
        if (std.mem.eql(u8, ty, "bool")) return "?bool";
        return "?i32";
    }
    if (std.mem.eql(u8, ty, "string") or std.mem.eql(u8, ty, "bytes")) return "[]const u8";
    if (std.mem.eql(u8, ty, "int32") or std.mem.eql(u8, ty, "sint32") or std.mem.eql(u8, ty, "sfixed32")) return "i32";
    if (std.mem.eql(u8, ty, "int64") or std.mem.eql(u8, ty, "sint64") or std.mem.eql(u8, ty, "sfixed64")) return "i64";
    if (std.mem.eql(u8, ty, "uint32") or std.mem.eql(u8, ty, "fixed32")) return "u32";
    if (std.mem.eql(u8, ty, "uint64") or std.mem.eql(u8, ty, "fixed64")) return "u64";
    if (std.mem.eql(u8, ty, "bool")) return "bool";
    if (std.mem.eql(u8, ty, "float")) return "f32";
    if (std.mem.eql(u8, ty, "double")) return "f64";
    return ty;
}

fn zigDefault(ty: []const u8, repeated: bool, optional: bool) []const u8 {
    if (repeated) return "&.{}";
    if (optional) return "null";
    if (std.mem.eql(u8, ty, "string") or std.mem.eql(u8, ty, "bytes")) return "\"\"";
    if (std.mem.eql(u8, ty, "bool")) return "false";
    if (std.mem.eql(u8, ty, "float") or std.mem.eql(u8, ty, "double")) return "0";
    if (zigType(ty, false, false).len > 0 and zigType(ty, false, false)[0] == 'i') return "0";
    if (zigType(ty, false, false).len > 0 and zigType(ty, false, false)[0] == 'u') return "0";
    return ".{}";
}

fn helperName(ty: []const u8) []const u8 {
    if (std.mem.eql(u8, ty, "bool")) return "boolean";
    if (std.mem.eql(u8, ty, "bytes")) return "bytes";
    if (std.mem.eql(u8, ty, "string")) return "string";
    if (std.mem.eql(u8, ty, "int32")) return "int32";
    if (std.mem.eql(u8, ty, "int64")) return "int64";
    if (std.mem.eql(u8, ty, "uint32")) return "uint32";
    if (std.mem.eql(u8, ty, "uint64")) return "uint64";
    if (std.mem.eql(u8, ty, "sint32")) return "sint32";
    if (std.mem.eql(u8, ty, "sint64")) return "sint64";
    if (std.mem.eql(u8, ty, "fixed32")) return "fixed32";
    if (std.mem.eql(u8, ty, "fixed64")) return "fixed64";
    if (std.mem.eql(u8, ty, "sfixed32")) return "sfixed32";
    if (std.mem.eql(u8, ty, "sfixed64")) return "sfixed64";
    if (std.mem.eql(u8, ty, "float")) return "float";
    if (std.mem.eql(u8, ty, "double")) return "double";
    return "message";
}

fn identEnd(src: []const u8) usize {
    var n: usize = 0;
    while (n < src.len) : (n += 1) {
        const ch = src[n];
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or ch == '_' or (n > 0 and ch >= '0' and ch <= '9');
        if (!ok) break;
    }
    return n;
}

fn digitEnd(src: []const u8) usize {
    var n: usize = 0;
    while (n < src.len and src[n] >= '0' and src[n] <= '9') : (n += 1) {}
    return n;
}

fn matchingBrace(src: []const u8) ?usize {
    if (src.len == 0 or src[0] != '{') return null;
    var depth: usize = 0;
    for (src, 0..) |ch, i| {
        if (ch == '{') depth += 1;
        if (ch == '}') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn put(dst: []u8, src: []const u8) Error!usize {
    if (src.len > dst.len) return error.NoSpace;
    @memcpy(dst[0..src.len], src);
    return src.len;
}

test "hello proto writes a struct" {
    const src =
        \\syntax = "proto3";
        \\message Hello {
        \\  string name = 1;
        \\}
    ;
    var dst: [512]u8 = undefined;
    const n = try writeZig(src, &dst);
    try std.testing.expect(std.mem.find(u8, dst[0..n], "pub const Hello") != null);
    try std.testing.expect(std.mem.find(u8, dst[0..n], "bolt.protobuf.string(\"name\", 1)") != null);
}
