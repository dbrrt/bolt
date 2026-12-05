const std = @import("std");
const conn = @import("conn.zig");
const qpack = @import("qpack.zig");
const quic = @import("quic.zig");

pub const Error = error{
    Packet,
    Compression,
    Protocol,
    NoSpace,
    State,
};

/// One client-initiated bidirectional HTTP/3 request.
pub const RequestStream = struct {
    id: u64 = 0,
    active: bool = false,
    state: State = .idle,
    /// Bytes the peer may send on this stream. Raised when the stream is selected.
    body_window: u64 = 0,
    /// Contiguous body bytes accepted for the handler. Capped by `max_body_len`.
    body_len: usize = 0,
    /// `STOP_SENDING` or `RESET_STREAM` arrived before the handler.
    cancelled: bool = false,

    pub const State = enum {
        idle,
        waiting_headers,
        waiting_body,
        in_handler,
        responding,
        closed,
    };
};

pub const max_request_streams = 128;

pub const Requests = struct {
    slots: [max_request_streams]RequestStream = [_]RequestStream{.{}} ** max_request_streams,
    count: usize = 0,

    pub fn reset(self: *Requests) void {
        self.* = .{};
    }
};

pub const Reply = struct {
    status: u16,
    body_len: usize,
};

/// Client request: control, encoder, and decoder streams, then `GET` `path` on stream 0.
pub fn writeGet(dst: []u8, path: []const u8, authority: []const u8) Error!usize {
    return writeClientRequest(dst, "GET", path, authority, &.{});
}

fn writeClientRequest(dst: []u8, method: []const u8, path: []const u8, authority: []const u8, body: []const u8) Error!usize {
    var n: usize = 0;
    n += try writeStream(dst[n..], 2, &[_]u8{ 0x00, 0x04, 0x00 }, false);
    n += try writeStream(dst[n..], 6, &[_]u8{0x02}, false);
    n += try writeStream(dst[n..], 10, &[_]u8{0x03}, false);
    var section: [256]u8 = undefined;
    const fields = [_]qpack.Header{
        .{ .name = ":method", .value = method },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = path },
        .{ .name = ":authority", .value = authority },
    };
    const slen = qpack.encodeSection(&fields, &section) catch return error.Compression;
    var framed: [1200]u8 = undefined;
    var flen = try writeH3(framed[0..], 0x01, section[0..slen]);
    if (body.len != 0) flen += try writeH3(framed[flen..], 0x00, body);
    n += try writeStream(dst[n..], 0, framed[0..flen], true);
    return n;
}

/// Run the handler for the request inside `payload` and write the response frames.
pub fn writeReply(limits: conn.Limits, payload: []const u8, handler: conn.Handler, dst: []u8) Error!usize {
    const qconn = quic.create(std.heap.page_allocator) catch return error.NoSpace;
    defer quic.destroy(std.heap.page_allocator, qconn);
    return serve(qconn, limits, payload, handler, dst);
}

/// Open the server control and QPACK streams, decode one request into `qconn.header_arena`, and run the handler once.
pub fn serve(qconn: *quic.QuicConn, limits: conn.Limits, payload: []const u8, handler: conn.Handler, dst: []u8) Error!usize {
    if (handlerBusy(qconn)) return error.State;
    if (try scanUni(payload) == .reject) {
        qconn.closed = true;
        qconn.request_done = true;
        return writeAppClose(dst, 0x103);
    }

    const req_id: u64 = 0;
    if (answered(qconn, req_id)) return 0;
    var stream_buf: [8192]u8 = undefined;
    const req_bytes = collectStream(payload, req_id, &stream_buf) catch |e| switch (e) {
        error.State => return 0,
        else => return e,
    };
    const arena_at = qconn.header_arena_used;
    var headers: [64]conn.Header = undefined;
    var body_buf: [8192]u8 = undefined;
    const view = readRequest(limits, stream_buf[0..req_bytes], &headers, qconn.header_arena[arena_at..], &body_buf) catch |e| switch (e) {
        error.Compression => {
            qconn.closed = true;
            qconn.request_done = true;
            return writeAppClose(dst, 0x200);
        },
        error.Protocol => {
            qconn.request_done = true;
            return writeStreamReset(dst, req_id, 0x10e);
        },
        else => return e,
    };
    qconn.header_arena_used = arena_at + view.arena_used;

    _ = try ensureStream(qconn, 3, true);
    _ = try ensureStream(qconn, 7, true);
    _ = try ensureStream(qconn, 11, true);
    var http = RequestStream{
        .id = req_id,
        .active = true,
        .state = .waiting_body,
        .body_window = limits.max_body_len,
    };
    const slot = try ensureStream(qconn, req_id, false);
    slot.active = true;
    slot.recv_max = http.body_window;
    http.body_len = view.body.len;
    slot.recv_off = http.body_len;

    var scratch: [2048]u8 = undefined;
    var resp = conn.Response{ .scratch = &scratch };
    http.state = .in_handler;
    if (view.method) |method| {
        const request = conn.Request{
            .method = method,
            .target = view.target,
            .version = .http_3,
            .headers = headers[0..view.header_count],
            .body = view.body,
            .keep_alive = !qconn.closed,
        };
        handler(&request, &resp);
    } else {
        resp.status = 405;
        resp.setHeader("allow", "GET, HEAD, POST") catch {};
    }
    if (resp.overflowed_headers) {
        qconn.closed = true;
        qconn.request_done = true;
        return writeAppClose(dst, 0x102);
    }

    http.state = .responding;
    var send_body: []const u8 = resp.body;
    var decoded: [8192]u8 = undefined;
    if (resp.chunked) send_body = try unchunk(resp.body, &decoded);
    const content_len = send_body.len;
    if (view.method == .HEAD) send_body = &.{};

    var section_fields: [40]qpack.Header = undefined;
    var status_buf: [8]u8 = undefined;
    const status_txt = std.fmt.bufPrint(&status_buf, "{d}", .{resp.status}) catch return error.NoSpace;
    var count: usize = 0;
    section_fields[count] = .{ .name = ":status", .value = status_txt };
    count += 1;
    var cl_buf: [16]u8 = undefined;
    const cl_txt = std.fmt.bufPrint(&cl_buf, "{d}", .{content_len}) catch return error.NoSpace;
    section_fields[count] = .{ .name = "content-length", .value = cl_txt };
    count += 1;
    for (resp.headers_buf[0..resp.headers_len]) |h| {
        if (skippedResponseHeader(h.name)) continue;
        if (count >= section_fields.len) return error.NoSpace;
        section_fields[count] = .{ .name = h.name, .value = h.value };
        count += 1;
    }
    var section: [2048]u8 = undefined;
    const slen = qpack.encodeSection(section_fields[0..count], &section) catch return error.Compression;
    var framed: [4096]u8 = undefined;
    var flen = try writeH3(framed[0..], 0x01, section[0..slen]);
    if (send_body.len != 0) flen += try writeH3(framed[flen..], 0x00, send_body);

    var n: usize = 0;
    n += try writeStream(dst[n..], 3, &[_]u8{ 0x00, 0x04, 0x00 }, true);
    n += try writeStream(dst[n..], 7, &[_]u8{0x02}, true);
    n += try writeStream(dst[n..], 11, &[_]u8{0x03}, true);
    n += try writeStream(dst[n..], req_id, framed[0..flen], true);

    http.state = .closed;
    http.active = false;
    slot.active = http.active;
    slot.send_off = flen;
    if (resp.close) qconn.closed = true;
    qconn.request_done = true;
    return n;
}

fn handlerBusy(qconn: *const quic.QuicConn) bool {
    for (qconn.streams[0..qconn.stream_count]) |s| {
        if (!s.unidirectional and s.active and s.send_off == 0) return true;
    }
    return false;
}

fn answered(qconn: *const quic.QuicConn, id: u64) bool {
    for (qconn.streams[0..qconn.stream_count]) |s| {
        if (s.id == id and s.send_off != 0) return true;
    }
    return false;
}

fn ensureStream(qconn: *quic.QuicConn, id: u64, uni: bool) Error!*quic.StreamSlot {
    var i: usize = 0;
    while (i < qconn.stream_count) : (i += 1) {
        if (qconn.streams[i].id == id) return &qconn.streams[i];
    }
    if (qconn.stream_count >= quic.max_streams) return error.NoSpace;
    qconn.streams[qconn.stream_count] = .{ .id = id, .active = uni, .unidirectional = uni };
    qconn.stream_count += 1;
    return &qconn.streams[qconn.stream_count - 1];
}

pub fn readReply(payload: []const u8, body_out: []u8) Error!Reply {
    var stream: [4096]u8 = undefined;
    const n = try collectStream(payload, 0, &stream);
    var pos: usize = 0;
    var status: u16 = 0;
    var body_len: usize = 0;
    while (pos < n) {
        const frame = try readH3(stream[0..n], &pos);
        if (frame.type == 0x01) {
            var headers: [32]qpack.Header = undefined;
            var arena: [1024]u8 = undefined;
            const decoded = qpack.decodeSection(frame.data, &headers, &arena) catch return error.Compression;
            var i: usize = 0;
            while (i < decoded.headers) : (i += 1) {
                if (!std.mem.eql(u8, headers[i].name, ":status")) continue;
                status = std.fmt.parseInt(u16, headers[i].value, 10) catch return error.Protocol;
            }
        } else if (frame.type == 0x00) {
            if (body_len + frame.data.len > body_out.len) return error.NoSpace;
            @memcpy(body_out[body_len..][0..frame.data.len], frame.data);
            body_len += frame.data.len;
        }
    }
    if (status == 0) return error.Protocol;
    return .{ .status = status, .body_len = body_len };
}

const View = struct {
    method: ?conn.Method,
    target: []const u8,
    header_count: usize,
    body: []const u8,
    arena_used: usize,
};

fn readRequest(limits: conn.Limits, bytes: []const u8, headers: []conn.Header, arena: []u8, body_buf: []u8) Error!View {
    var pos: usize = 0;
    var qpack_block: []const u8 = &.{};
    var body_len: usize = 0;
    while (pos < bytes.len) {
        const frame = try readH3(bytes, &pos);
        if (frame.type == 0x01) {
            if (qpack_block.len != 0) return error.Protocol;
            qpack_block = frame.data;
        } else if (frame.type == 0x00) {
            if (body_len + frame.data.len > body_buf.len or body_len + frame.data.len > limits.max_body_len) return error.Protocol;
            @memcpy(body_buf[body_len..][0..frame.data.len], frame.data);
            body_len += frame.data.len;
        }
    }
    if (qpack_block.len == 0) return error.Protocol;
    var decoded_headers: [64]qpack.Header = undefined;
    const decoded = qpack.decodeSection(qpack_block, &decoded_headers, arena) catch return error.Compression;
    var method: ?conn.Method = null;
    var target: []const u8 = "";
    var saw_scheme = false;
    var saw_method = false;
    var count: usize = 0;
    var uncompressed: usize = 0;
    var content_length: ?usize = null;
    var i: usize = 0;
    while (i < decoded.headers) : (i += 1) {
        const h = decoded_headers[i];
        uncompressed += h.name.len + h.value.len;
        if (uncompressed > limits.max_head_len) return error.Protocol;
        if (h.name.len > 0 and h.name[0] == ':') {
            if (std.mem.eql(u8, h.name, ":method")) {
                saw_method = true;
                method = lookupMethod(h.value, limits.allow_extended_methods);
            } else if (std.mem.eql(u8, h.name, ":path")) {
                target = h.value;
            } else if (std.mem.eql(u8, h.name, ":scheme")) {
                if (!std.mem.eql(u8, h.value, "https")) return error.Protocol;
                saw_scheme = true;
            } else if (std.mem.eql(u8, h.name, ":authority")) {
                if (count >= headers.len) return error.Protocol;
                headers[count] = .{ .name = "host", .value = h.value };
                count += 1;
            }
            continue;
        }
        if (std.ascii.eqlIgnoreCase(h.name, "host")) continue;
        if (std.ascii.eqlIgnoreCase(h.name, "content-length")) {
            content_length = std.fmt.parseInt(usize, h.value, 10) catch return error.Protocol;
        }
        if (count >= headers.len) return error.Protocol;
        headers[count] = .{ .name = h.name, .value = h.value };
        count += 1;
    }
    if (!saw_scheme or !saw_method or target.len == 0) return error.Protocol;
    if (content_length) |want| {
        if (want != body_len) return error.Protocol;
    }
    return .{
        .method = method,
        .target = target,
        .header_count = count,
        .body = body_buf[0..body_len],
        .arena_used = decoded.arena_used,
    };
}

fn lookupMethod(value: []const u8, extended: bool) ?conn.Method {
    if (std.mem.eql(u8, value, "GET")) return .GET;
    if (std.mem.eql(u8, value, "HEAD")) return .HEAD;
    if (std.mem.eql(u8, value, "POST")) return .POST;
    if (!extended) return null;
    if (std.mem.eql(u8, value, "PUT")) return .PUT;
    if (std.mem.eql(u8, value, "DELETE")) return .DELETE;
    if (std.mem.eql(u8, value, "OPTIONS")) return .OPTIONS;
    if (std.mem.eql(u8, value, "PATCH")) return .PATCH;
    return null;
}

fn skippedResponseHeader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "connection") or
        std.ascii.eqlIgnoreCase(name, "transfer-encoding") or
        std.ascii.eqlIgnoreCase(name, "content-length");
}

fn unchunk(src: []const u8, dst: []u8) Error![]const u8 {
    var i: usize = 0;
    var o: usize = 0;
    while (i < src.len) {
        var size: usize = 0;
        var digits: usize = 0;
        while (i < src.len and src[i] != '\r') : (digits += 1) {
            const c = src[i];
            const d: usize = switch (c) {
                '0'...'9' => c - '0',
                'a'...'f' => c - 'a' + 10,
                'A'...'F' => c - 'A' + 10,
                else => return error.Protocol,
            };
            size = size * 16 + d;
            i += 1;
        }
        if (digits == 0 or i + 1 >= src.len or src[i] != '\r' or src[i + 1] != '\n') return error.Protocol;
        i += 2;
        if (size == 0) return dst[0..o];
        if (i + size + 2 > src.len or o + size > dst.len) return error.NoSpace;
        @memcpy(dst[o..][0..size], src[i..][0..size]);
        o += size;
        i += size;
        if (src[i] != '\r' or src[i + 1] != '\n') return error.Protocol;
        i += 2;
    }
    return error.Protocol;
}

const H3Frame = struct {
    type: u64,
    data: []const u8,
};

fn readH3(buf: []const u8, pos: *usize) Error!H3Frame {
    const ty = quic.readVarint(buf, pos) catch return error.Packet;
    const len = quic.readVarint(buf, pos) catch return error.Packet;
    if (pos.* + len > buf.len) return error.Packet;
    const n: usize = @intCast(len);
    const data = buf[pos.* .. pos.* + n];
    pos.* += n;
    return .{ .type = ty, .data = data };
}

fn putVar(dst: []u8, value: u64) Error!usize {
    return quic.writeVarint(dst, value) catch |e| switch (e) {
        error.NoSpace => return error.NoSpace,
        else => return error.Packet,
    };
}

fn writeH3(dst: []u8, ty: u64, data: []const u8) Error!usize {
    var n: usize = try putVar(dst, ty);
    n += try putVar(dst[n..], data.len);
    if (n + data.len > dst.len) return error.NoSpace;
    @memcpy(dst[n..][0..data.len], data);
    return n + data.len;
}

const UniScan = enum { ok, reject };

/// A second control stream, a second QPACK stream, or a push stream closes the connection.
fn scanUni(payload: []const u8) Error!UniScan {
    var pos: usize = 0;
    var controls: usize = 0;
    var encoders: usize = 0;
    var decoders: usize = 0;
    while (pos < payload.len) {
        if (quic.skipAuxFrame(payload, &pos) catch return error.Packet) continue;
        const b = payload[pos];
        if (b & 0xf8 != 0x08) return error.Packet;
        pos += 1;
        const sid = quic.readVarint(payload, &pos) catch return error.Packet;
        const off: u64 = if (b & 0x04 != 0) quic.readVarint(payload, &pos) catch return error.Packet else 0;
        const rest = payload.len - pos;
        const len = if (b & 0x02 != 0) quic.readVarint(payload, &pos) catch return error.Packet else rest;
        if (pos + len > payload.len) return error.Packet;
        const n: usize = @intCast(len);
        const data = payload[pos .. pos + n];
        pos += n;
        if (off != 0) continue;
        const class = sid & 3;
        if (class == 0) continue;
        if (class == 1 or class == 3) return .reject;
        if (data.len == 0) continue;
        var tp: usize = 0;
        const ty = quic.readVarint(data, &tp) catch return error.Packet;
        switch (ty) {
            0 => {
                controls += 1;
                if (controls > 1) return .reject;
            },
            1 => return .reject,
            2 => {
                encoders += 1;
                if (encoders > 1) return .reject;
            },
            3 => {
                decoders += 1;
                if (decoders > 1) return .reject;
            },
            else => {},
        }
    }
    return .ok;
}

fn writeAppClose(dst: []u8, code: u64) Error!usize {
    if (dst.len < 1) return error.NoSpace;
    dst[0] = 0x1d;
    var n: usize = 1;
    n += try putVar(dst[n..], code);
    n += try putVar(dst[n..], 0);
    return n;
}

fn writeStreamReset(dst: []u8, id: u64, code: u64) Error!usize {
    if (dst.len < 1) return error.NoSpace;
    dst[0] = 0x04;
    var n: usize = 1;
    n += try putVar(dst[n..], id);
    n += try putVar(dst[n..], code);
    n += try putVar(dst[n..], 0);
    if (n >= dst.len) return error.NoSpace;
    dst[n] = 0x05;
    n += 1;
    n += try putVar(dst[n..], id);
    n += try putVar(dst[n..], code);
    return n;
}

fn writeStream(dst: []u8, id: u64, data: []const u8, fin: bool) Error!usize {
    if (dst.len < 4) return error.NoSpace;
    dst[0] = 0x0e | @as(u8, @intFromBool(fin));
    var n: usize = 1;
    n += try putVar(dst[n..], id);
    n += try putVar(dst[n..], 0);
    n += try putVar(dst[n..], data.len);
    if (n + data.len > dst.len) return error.NoSpace;
    @memcpy(dst[n..][0..data.len], data);
    return n + data.len;
}

fn collectStream(payload: []const u8, id: u64, dst: []u8) Error!usize {
    var pos: usize = 0;
    var used: usize = 0;
    var saw = false;
    while (pos < payload.len) {
        if (quic.skipAuxFrame(payload, &pos) catch return error.Packet) continue;
        const b = payload[pos];
        if (b & 0xf8 != 0x08) return error.Packet;
        pos += 1;
        const sid = quic.readVarint(payload, &pos) catch return error.Packet;
        const off = if (b & 0x04 != 0) quic.readVarint(payload, &pos) catch return error.Packet else 0;
        const rest = payload.len - pos;
        const len = if (b & 0x02 != 0) quic.readVarint(payload, &pos) catch return error.Packet else rest;
        if (pos + len > payload.len) return error.Packet;
        const n: usize = @intCast(len);
        if (sid == id) {
            const start: usize = @intCast(off);
            if (start + n > dst.len) return error.NoSpace;
            @memcpy(dst[start..][0..n], payload[pos..][0..n]);
            used = @max(used, start + n);
            saw = true;
        }
        pos += n;
    }
    if (!saw) return error.State;
    return used;
}

test {
    var reqs: Requests = .{};
    reqs.slots[0] = .{ .id = 0, .active = true, .state = .waiting_headers };
    try std.testing.expectEqual(@as(u64, 0), reqs.slots[0].id);
    reqs.reset();
    try std.testing.expect(!reqs.slots[0].active);
}

test "one get reaches the handler as http/3" {
    var req: [512]u8 = undefined;
    const rn = try writeGet(&req, "/plaintext", "localhost");
    var resp: [1024]u8 = undefined;
    const sn = try writeReply(.{ .max_body_len = 64 }, req[0..rn], struct {
        fn handle(r: *const conn.Request, response: *conn.Response) void {
            response.body = response.formatBody("{s} {s} {s} {s}", .{
                @tagName(r.method),
                r.target,
                r.header("host") orelse "-",
                @tagName(r.version),
            });
        }
    }.handle, &resp);
    var body: [128]u8 = undefined;
    const reply = try readReply(resp[0..sn], &body);
    try std.testing.expectEqual(@as(u16, 200), reply.status);
    try std.testing.expectEqualStrings("GET /plaintext localhost http_3", body[0..reply.body_len]);
}

fn expectResponseField(payload: []const u8, name: []const u8, want: ?[]const u8) !void {
    var stream: [4096]u8 = undefined;
    const n = try collectStream(payload, 0, &stream);
    var pos: usize = 0;
    while (pos < n) {
        const frame = try readH3(stream[0..n], &pos);
        if (frame.type != 0x01) continue;
        var headers: [32]qpack.Header = undefined;
        var arena: [2048]u8 = undefined;
        const decoded = qpack.decodeSection(frame.data, &headers, &arena) catch return error.Compression;
        for (headers[0..decoded.headers]) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, name)) continue;
            if (want) |text| try std.testing.expectEqualStrings(text, h.value) else try std.testing.expect(false);
            return;
        }
        if (want != null) try std.testing.expect(false);
        return;
    }
    if (want != null) return error.State;
}

fn responseHasData(payload: []const u8) !bool {
    var stream: [4096]u8 = undefined;
    const n = try collectStream(payload, 0, &stream);
    var pos: usize = 0;
    while (pos < n) {
        const frame = try readH3(stream[0..n], &pos);
        if (frame.type == 0x00 and frame.data.len != 0) return true;
    }
    return false;
}

test "one request opens control and qpack streams and stores headers on the connection" {
    const gpa = std.testing.allocator;
    const qconn = try quic.create(gpa);
    defer quic.destroy(gpa, qconn);
    var req: [512]u8 = undefined;
    const rn = try writeClientRequest(&req, "POST", "/echo", "localhost", "xyz");
    var resp: [2048]u8 = undefined;
    const sn = try serve(qconn, .{}, req[0..rn], struct {
        fn handle(r: *const conn.Request, response: *conn.Response) void {
            response.setHeader("content-type", "text/plain") catch {};
            response.setHeader("connection", "close") catch {};
            response.setHeader("transfer-encoding", "chunked") catch {};
            response.body = r.body;
        }
    }.handle, &resp);
    try std.testing.expect(qconn.header_arena_used > 0);
    try std.testing.expect(streamOpen(qconn, 3, true));
    try std.testing.expect(streamOpen(qconn, 7, true));
    try std.testing.expect(streamOpen(qconn, 11, true));
    try std.testing.expect(streamOpen(qconn, 0, false));
    const request = streamSlot(qconn, 0).?;
    try std.testing.expectEqual(@as(u64, 3), request.recv_off);
    try std.testing.expect(!qconn.closed);

    var ctrl: [16]u8 = undefined;
    const cn = try collectStream(resp[0..sn], 3, &ctrl);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x04, 0x00 }, ctrl[0..cn]);
    var body: [16]u8 = undefined;
    const reply = try readReply(resp[0..sn], &body);
    try std.testing.expectEqual(@as(u16, 200), reply.status);
    try std.testing.expectEqualStrings("xyz", body[0..reply.body_len]);
    try expectResponseField(resp[0..sn], "content-type", "text/plain");
    try expectResponseField(resp[0..sn], "connection", null);
    try expectResponseField(resp[0..sn], "transfer-encoding", null);

    const again = try serve(qconn, .{}, req[0..rn], struct {
        fn handle(_: *const conn.Request, response: *conn.Response) void {
            response.body = "second";
        }
    }.handle, &resp);
    try std.testing.expectEqual(@as(usize, 0), again);
}

test "HEAD omits DATA, chunked bytes are decoded, and close ends the connection" {
    const gpa = std.testing.allocator;
    const qconn = try quic.create(gpa);
    defer quic.destroy(gpa, qconn);
    var req: [512]u8 = undefined;
    const head_n = try writeClientRequest(&req, "HEAD", "/plaintext", "localhost", &.{});
    var resp: [2048]u8 = undefined;
    const head_sn = try serve(qconn, .{}, req[0..head_n], struct {
        fn handle(_: *const conn.Request, response: *conn.Response) void {
            response.body = "Hello, World!";
        }
    }.handle, &resp);
    try expectResponseField(resp[0..head_sn], "content-length", "13");
    try std.testing.expect(!try responseHasData(resp[0..head_sn]));
    try std.testing.expect(!qconn.closed);

    const get_n = try writeClientRequest(&req, "GET", "/parts", "localhost", &.{});
    const other = try quic.create(gpa);
    defer quic.destroy(gpa, other);
    const sn = try serve(other, .{}, req[0..get_n], struct {
        fn handle(_: *const conn.Request, response: *conn.Response) void {
            response.setChunkedChunks(&.{ "ab", "cd" }) catch {};
            response.close = true;
        }
    }.handle, &resp);
    var body: [16]u8 = undefined;
    const reply = try readReply(resp[0..sn], &body);
    try std.testing.expectEqualStrings("abcd", body[0..reply.body_len]);
    try expectResponseField(resp[0..sn], "content-length", "4");
    try expectResponseField(resp[0..sn], "transfer-encoding", null);
    try std.testing.expect(other.closed);
}

test "disallowed methods get 405 and the connection stays up" {
    const gpa = std.testing.allocator;
    const qconn = try quic.create(gpa);
    defer quic.destroy(gpa, qconn);
    var req: [512]u8 = undefined;
    const put_n = try writeClientRequest(&req, "PUT", "/x", "localhost", &.{});
    var resp: [2048]u8 = undefined;
    const Denied = struct {
        var calls: usize = 0;
        fn handle(_: *const conn.Request, response: *conn.Response) void {
            calls += 1;
            response.body = "no";
        }
    };
    Denied.calls = 0;
    const denied_n = try serve(qconn, .{}, req[0..put_n], Denied.handle, &resp);
    try std.testing.expectEqual(@as(usize, 0), Denied.calls);
    var body: [8]u8 = undefined;
    const denied = try readReply(resp[0..denied_n], &body);
    try std.testing.expectEqual(@as(u16, 405), denied.status);
    try expectResponseField(resp[0..denied_n], "allow", "GET, HEAD, POST");
    try std.testing.expect(!qconn.closed);

    const allowed = try quic.create(gpa);
    defer quic.destroy(gpa, allowed);
    const Gate = struct {
        var method: conn.Method = .GET;
        fn handle(r: *const conn.Request, response: *conn.Response) void {
            method = r.method;
            response.body = "put";
        }
    };
    const sn = try serve(allowed, .{ .allow_extended_methods = true }, req[0..put_n], Gate.handle, &resp);
    const ok = try readReply(resp[0..sn], &body);
    try std.testing.expectEqual(@as(u16, 200), ok.status);
    try std.testing.expectEqual(conn.Method.PUT, Gate.method);
    try std.testing.expect(!allowed.closed);
}

test "a handler cannot reenter serve on the same connection" {
    const gpa = std.testing.allocator;
    const qconn = try quic.create(gpa);
    defer quic.destroy(gpa, qconn);
    var req: [512]u8 = undefined;
    const rn = try writeGet(&req, "/plaintext", "localhost");
    const Nested = struct {
        var current: *quic.QuicConn = undefined;
        var bytes: []const u8 = &.{};
        var calls: usize = 0;
        var saw_state: bool = false;
        fn handle(_: *const conn.Request, response: *conn.Response) void {
            calls += 1;
            var buf: [256]u8 = undefined;
            _ = serve(current, .{}, bytes, handle, &buf) catch |e| {
                saw_state = e == error.State;
                return;
            };
            response.body = "ok";
        }
    };
    Nested.current = qconn;
    Nested.bytes = req[0..rn];
    Nested.calls = 0;
    Nested.saw_state = false;
    var resp: [2048]u8 = undefined;
    _ = try serve(qconn, .{}, req[0..rn], Nested.handle, &resp);
    try std.testing.expectEqual(@as(usize, 1), Nested.calls);
    try std.testing.expect(Nested.saw_state);
}

fn streamOpen(qconn: *const quic.QuicConn, id: u64, uni: bool) bool {
    const slot = streamSlot(qconn, id) orelse return false;
    return slot.unidirectional == uni;
}

fn streamSlot(qconn: *const quic.QuicConn, id: u64) ?*const quic.StreamSlot {
    var i: usize = 0;
    while (i < qconn.stream_count) : (i += 1) {
        if (qconn.streams[i].id == id) return &qconn.streams[i];
    }
    return null;
}
