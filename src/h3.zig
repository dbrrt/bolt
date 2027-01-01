const std = @import("std");
const conn = @import("conn.zig");
const qpack = @import("qpack.zig");
const quic = @import("quic.zig");
const quic_link = @import("quic_link.zig");
const response_mod = @import("response.zig");
const grpc = @import("grpc.zig");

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

/// Several GETs. Stream ids are `first_id`, `first_id + 4`, … `controls` writes the three unidirectional streams.
pub fn writeGets(dst: []u8, paths: []const []const u8, authority: []const u8, first_id: u64, controls: bool) Error!usize {
    var n: usize = 0;
    if (controls) {
        n += try writeStream(dst[n..], 2, &[_]u8{ 0x00, 0x04, 0x00 }, false);
        n += try writeStream(dst[n..], 6, &[_]u8{0x02}, false);
        n += try writeStream(dst[n..], 10, &[_]u8{0x03}, false);
    }
    for (paths, 0..) |path, i| {
        var section: [256]u8 = undefined;
        const fields = [_]qpack.Header{
            .{ .name = ":method", .value = "GET" },
            .{ .name = ":scheme", .value = "https" },
            .{ .name = ":path", .value = path },
            .{ .name = ":authority", .value = authority },
        };
        const slen = qpack.encodeSection(&fields, &section) catch return error.Compression;
        var framed: [320]u8 = undefined;
        const flen = try writeH3(framed[0..], 0x01, section[0..slen]);
        n += try writeStream(dst[n..], first_id + @as(u64, @intCast(i)) * 4, framed[0..flen], true);
    }
    return n;
}

/// `RESET_STREAM` for `id` appended to a request payload.
pub fn writeCancel(dst: []u8, id: u64, stop_sending: bool) Error!usize {
    if (dst.len < 1) return error.NoSpace;
    dst[0] = if (stop_sending) 0x05 else 0x04;
    var n: usize = 1;
    n += try putVar(dst[n..], id);
    n += try putVar(dst[n..], 0);
    if (!stop_sending) n += try putVar(dst[n..], 0);
    return n;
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

fn writeUnary(dst: []u8, path: []const u8, content_type: []const u8, body: []const u8) Error!usize {
    var n: usize = 0;
    n += try writeStream(dst[n..], 2, &[_]u8{ 0x00, 0x04, 0x00 }, false);
    n += try writeStream(dst[n..], 6, &[_]u8{0x02}, false);
    n += try writeStream(dst[n..], 10, &[_]u8{0x03}, false);
    var section: [512]u8 = undefined;
    const fields = [_]qpack.Header{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = path },
        .{ .name = ":authority", .value = "localhost" },
        .{ .name = "content-type", .value = content_type },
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
/// Responses go to `dst`, or to `qconn.link` when it is on. Then `dst` only gets a CONNECTION_CLOSE.
pub fn serve(qconn: *quic.QuicConn, limits: conn.Limits, payload: []const u8, handler: conn.Handler, dst: []u8) Error!usize {
    if (qconn.link.gpa == null) return serveAll(qconn, limits, payload, handler, dst);
    while (true) {
        return serveAll(qconn, limits, payload, handler, dst) catch |e| {
            // A response that cannot be built costs its own stream. The rest of the packet is still served.
            const slot = openRequest(qconn) orelse return e;
            qconn.link.resetStream(slot.id, 0x102, true) catch {};
            finish(qconn, slot, 1);
            continue;
        };
    }
}

fn openRequest(qconn: *quic.QuicConn) ?*quic.StreamSlot {
    for (qconn.streams[0..qconn.stream_count]) |*s| {
        if (!s.unidirectional and s.active and s.send_off == 0) return s;
    }
    return null;
}

/// The stream has its answer, so a repeat of its request is ignored.
fn finish(qconn: *quic.QuicConn, slot: *quic.StreamSlot, sent: u64) void {
    slot.active = false;
    slot.send_off = sent;
    if (qconn.link.gpa != null) _ = qconn.link.served.add(slot.id >> 2);
}

fn serveAll(qconn: *quic.QuicConn, limits: conn.Limits, payload: []const u8, handler: conn.Handler, dst: []u8) Error!usize {
    if (handlerBusy(qconn)) return error.State;
    if (try scanUni(payload) == .reject) {
        qconn.closed = true;
        qconn.request_done = true;
        return writeAppClose(dst, 0x103);
    }

    var ids: [8]u64 = undefined;
    const nids = try listBidi(payload, &ids);
    if (nids == 0) return 0;
    var pending = false;
    for (ids[0..nids]) |id| {
        if (!answered(qconn, id)) pending = true;
    }
    if (!pending) return 0;

    const cap: u32 = @min(limits.max_concurrent_streams, 128);
    var open_bidi: u32 = 0;
    for (qconn.streams[0..qconn.stream_count]) |s| {
        if (!s.unidirectional and s.active and s.send_off == 0) open_bidi += 1;
    }
    const link = &qconn.link;
    if (link.gpa != null) open_bidi += link.openRequests();

    var n: usize = 0;
    var wrote_ctrl = false;
    for (ids[0..nids]) |req_id| {
        if (answered(qconn, req_id)) continue;
        if (frameCancels(payload, req_id)) {
            const slot = try ensureStream(qconn, req_id, false);
            slot.recv_max = 0;
            finish(qconn, slot, 1);
            continue;
        }
        if (link.gpa != null and !link.hasRoom()) {
            // The peer opened more streams than it acknowledges.
            qconn.closed = true;
            qconn.request_done = true;
            return writeAppClose(dst, 0x107);
        }
        if (open_bidi >= cap or link.held >= quic_link.max_held) {
            n += try refuse(qconn, dst[n..], req_id, 0x10b);
            const slot = try ensureStream(qconn, req_id, false);
            slot.recv_max = 0;
            finish(qconn, slot, 1);
            continue;
        }

        var stream_buf: [8192]u8 = undefined;
        const req_bytes = collectStream(payload, req_id, &stream_buf) catch |e| switch (e) {
            error.State => continue,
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
                n += try refuse(qconn, dst[n..], req_id, 0x10e);
                finish(qconn, try ensureStream(qconn, req_id, false), 1);
                continue;
            },
            else => return e,
        };
        qconn.header_arena_used = arena_at + view.arena_used;

        var http = RequestStream{
            .id = req_id,
            .active = true,
            .state = .waiting_body,
            .body_window = 0,
        };
        const slot = try ensureStream(qconn, req_id, false);
        slot.active = true;
        slot.recv_max = 0;
        http.body_window = limits.max_body_len;
        slot.recv_max = http.body_window;
        http.body_len = view.body.len;
        slot.recv_off = http.body_len;
        open_bidi += 1;

        if (isGrpcCall(limits, view.method, view.target, headers[0..view.header_count])) {
            var scratch: [2048]u8 = undefined;
            var grpc_store: [4096]u8 = undefined;
            var resp: conn.Response = undefined;
            resp.reset(&scratch);
            resp.grpc_buf = &grpc_store;
            resp.grpc_cap = limits.max_body_len;
            var status_text: []const u8 = "13";
            var message: ?[]const u8 = null;
            var grpc_body: ?[]const u8 = null;
            var unchunked: [2048]u8 = undefined;
            var skip_handler = false;
            if (grpc.findHeader(headers[0..view.header_count], "grpc-timeout")) |timeout| {
                const expired = grpc.timeoutExpired(timeout, 1) catch blk: {
                    status_text = "13";
                    skip_handler = true;
                    break :blk false;
                };
                if (expired) {
                    status_text = "4";
                    skip_handler = true;
                }
            }
            var decoded_body = view.body;
            var gunzip: [4096]u8 = undefined;
            var reframed: [4101]u8 = undefined;
            if (!skip_handler) {
                if (grpc.findHeader(headers[0..view.header_count], "grpc-encoding")) |enc| {
                    if (std.ascii.eqlIgnoreCase(enc, "gzip")) {
                        if (!limits.grpc_gzip or view.body.len < 5 or view.body[0] != 1) {
                            skip_handler = true;
                            status_text = "13";
                        } else {
                            const declared: usize = std.mem.readInt(u32, view.body[1..5], .big);
                            if (view.body.len < 5 + declared) {
                                skip_handler = true;
                                status_text = "13";
                            } else if (grpc.gzipDecompress(view.body[5..][0..declared], &gunzip)) |plain_n| {
                                grpc.writePrefix(reframed[0..5], plain_n);
                                @memcpy(reframed[5..][0..plain_n], gunzip[0..plain_n]);
                                decoded_body = reframed[0 .. 5 + plain_n];
                            } else |_| {
                                skip_handler = true;
                                status_text = "13";
                            }
                        }
                    } else if (!std.ascii.eqlIgnoreCase(enc, "identity")) {
                        skip_handler = true;
                        status_text = "13";
                    }
                }
            }
            const decoded_msg = if (skip_handler) grpc.Many{ .grpc_status = 13 } else grpc.decodeMany(decoded_body, limits.max_body_len, view.overflow);
            switch (decoded_msg) {
                .grpc_status => |code| {
                    if (!skip_handler) status_text = grpc.statusText(code);
                },
                .messages => |many| {
                    const msg = if (many.count == 0) "" else many.items[0];
                    http.state = .in_handler;
                    const request = conn.Request{
                        .method = .POST,
                        .target = view.target,
                        .version = .http_3,
                        .headers = headers[0..view.header_count],
                        .body = msg,
                        .keep_alive = !qconn.closed,
                        .grpc_messages = many.items[0..many.count],
                    };
                    handler(&request, &resp);
                    if (resp.overflowed_headers) {
                        qconn.closed = true;
                        qconn.request_done = true;
                        return writeAppClose(dst, 0x102);
                    }
                    if (resp.grpc_overflow) {
                        status_text = "8";
                    } else if (resp.grpc_stream) {
                        status_text = grpc.normalizeStatus(grpc.findHeader(resp.headers_buf[0..resp.headers_len], grpc.status_name) orelse "0");
                        message = grpc.findHeader(resp.headers_buf[0..resp.headers_len], grpc.message_name);
                    } else {
                        var plain = resp.body;
                        if (resp.chunked) plain = try unchunk(resp.body, &unchunked);
                        grpc_body = plain;
                        status_text = grpc.normalizeStatus(grpc.findHeader(resp.headers_buf[0..resp.headers_len], grpc.status_name) orelse "0");
                        message = grpc.findHeader(resp.headers_buf[0..resp.headers_len], grpc.message_name);
                    }
                },
            }
            http.state = .responding;
            if (!wrote_ctrl) {
                n += try openControls(qconn, dst[n..]);
                wrote_ctrl = true;
            }
            const streamed = resp.grpc_stream and !resp.grpc_overflow;
            const grpc_payload: ?[]const u8 = if (resp.grpc_overflow) null else if (streamed) resp.grpc_framed else grpc_body;
            n += try writeGrpcAnswer(qconn, dst[n..], req_id, &resp, grpc_payload, status_text, message, streamed);
            http.state = .closed;
            http.active = false;
            finish(qconn, slot, 1);
            if (resp.close) qconn.closed = true;
            continue;
        }

        var scratch: [2048]u8 = undefined;
        var resp: conn.Response = undefined;
        resp.reset(&scratch);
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
        var content_len: usize = resp.body.len;
        if (resp.streaming) {
            content_len = 0;
            var si: usize = 0;
            while (si < resp.stream_count) : (si += 1) content_len += resp.stream_chunks[si].len;
            send_body = "";
        } else if (resp.chunked) {
            send_body = try unchunk(resp.body, &decoded);
            content_len = send_body.len;
        }
        if (view.method == .HEAD) send_body = "";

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
        var answer: Answer = .{};
        try answer.frame(0x01, &.{section[0..slen]});
        if (resp.streaming and view.method != .HEAD) {
            for (resp.stream_chunks[0..resp.stream_count]) |chunk| {
                if (chunk.len != 0) try answer.frame(0x00, &.{chunk});
            }
        } else if (send_body.len != 0) try answer.frame(0x00, &.{send_body});

        if (!wrote_ctrl) {
            n += try openControls(qconn, dst[n..]);
            wrote_ctrl = true;
        }
        n += try answer.send(qconn, dst[n..], req_id);
        http.state = .closed;
        http.active = false;
        finish(qconn, slot, answer.len);
        if (resp.close) qconn.closed = true;
    }
    qconn.request_done = true;
    return n;
}

/// Drop finished request streams so a later batch can reuse the slot table. Header bytes from those streams go with them.
pub fn releaseAnswered(qconn: *quic.QuicConn) void {
    var i: usize = 0;
    while (i < qconn.stream_count) {
        const s = qconn.streams[i];
        if (!s.unidirectional and s.send_off != 0) {
            qconn.streams[i] = qconn.streams[qconn.stream_count - 1];
            qconn.stream_count -= 1;
            continue;
        }
        i += 1;
    }
    var live = false;
    for (qconn.streams[0..qconn.stream_count]) |s| {
        if (!s.unidirectional and s.active) live = true;
    }
    if (!live) qconn.header_arena_used = 0;
}

fn handlerBusy(qconn: *const quic.QuicConn) bool {
    for (qconn.streams[0..qconn.stream_count]) |s| {
        if (!s.unidirectional and s.active and s.send_off == 0) return true;
    }
    return false;
}

fn answered(qconn: *const quic.QuicConn, id: u64) bool {
    if (qconn.link.gpa != null and qconn.link.served.has(id >> 2)) return true;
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
    return readReplyOn(payload, 0, body_out);
}

pub fn readReplyOn(payload: []const u8, id: u64, body_out: []u8) Error!Reply {
    var stream: [4096]u8 = undefined;
    const n = try collectStream(payload, id, &stream);
    return readReplyStream(stream[0..n], body_out);
}

/// The status and body in the whole bytes of one response stream.
pub fn readReplyStream(stream: []const u8, body_out: []u8) Error!Reply {
    var pos: usize = 0;
    var status: u16 = 0;
    var body_len: usize = 0;
    while (pos < stream.len) {
        const frame = try readH3(stream, &pos);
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
    overflow: bool,
};

fn readRequest(limits: conn.Limits, bytes: []const u8, headers: []conn.Header, arena: []u8, body_buf: []u8) Error!View {
    var pos: usize = 0;
    var qpack_block: []const u8 = &.{};
    var body_len: usize = 0;
    var overflow = false;
    while (pos < bytes.len) {
        const frame = try readH3(bytes, &pos);
        if (frame.type == 0x01) {
            if (qpack_block.len != 0) return error.Protocol;
            qpack_block = frame.data;
        } else if (frame.type == 0x00) {
            const cap = if (limits.grpc) limits.max_body_len + 5 else limits.max_body_len;
            const buf_room = body_buf.len - body_len;
            const cap_room = if (body_len < cap) cap - body_len else 0;
            const room = @min(buf_room, cap_room);
            if (frame.data.len > room) {
                if (!limits.grpc) return error.Protocol;
                if (room > 0) {
                    @memcpy(body_buf[body_len..][0..room], frame.data[0..room]);
                    body_len += room;
                }
                overflow = true;
                continue;
            }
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
    const call = isGrpcCall(limits, method, target, headers[0..count]);
    if (content_length) |want| {
        if (!(call and overflow) and want != body_len) return error.Protocol;
    }
    if (!call and (overflow or body_len > limits.max_body_len)) return error.Protocol;
    return .{
        .method = method,
        .target = target,
        .header_count = count,
        .body = body_buf[0..body_len],
        .arena_used = decoded.arena_used,
        .overflow = overflow,
    };
}

fn isGrpcCall(limits: conn.Limits, method: ?conn.Method, target: []const u8, headers: []const conn.Header) bool {
    if (!limits.grpc or method == null or method.? != .POST) return false;
    if (!grpc.isCallPath(target)) return false;
    const ctype = grpc.findHeader(headers, "content-type") orelse return false;
    return grpc.isContentType(ctype);
}

fn writeGrpcAnswer(
    qconn: *quic.QuicConn,
    dst: []u8,
    id: u64,
    resp: *const conn.Response,
    payload: ?[]const u8,
    status_text: []const u8,
    message: ?[]const u8,
    preframed: bool,
) Error!usize {
    var fields: [40]qpack.Header = undefined;
    var count: usize = 0;
    fields[count] = .{ .name = ":status", .value = "200" };
    count += 1;
    fields[count] = .{ .name = "content-type", .value = grpc.response_type };
    count += 1;
    for (resp.headers_buf[0..resp.headers_len]) |h| {
        if (grpc.skipResponseHeader(h.name)) continue;
        if (count >= fields.len) return error.NoSpace;
        fields[count] = .{ .name = h.name, .value = h.value };
        count += 1;
    }
    var section: [2048]u8 = undefined;
    const slen = qpack.encodeSection(fields[0..count], &section) catch return error.Compression;
    var trailers: [2]qpack.Header = undefined;
    var tcount: usize = 1;
    trailers[0] = .{ .name = grpc.status_name, .value = status_text };
    if (message) |text| {
        trailers[1] = .{ .name = grpc.message_name, .value = text };
        tcount = 2;
    }
    var tsection: [512]u8 = undefined;
    const tlen = qpack.encodeSection(trailers[0..tcount], &tsection) catch return error.Compression;
    var answer: Answer = .{};
    try answer.frame(0x01, &.{section[0..slen]});
    var prefix: [5]u8 = undefined;
    if (payload) |bytes| {
        if (preframed) {
            if (bytes.len != 0) try answer.frame(0x00, &.{bytes});
        } else {
            grpc.writePrefix(&prefix, bytes.len);
            try answer.frame(0x00, &.{ &prefix, bytes });
        }
    }
    try answer.frame(0x01, &.{tsection[0..tlen]});
    return answer.send(qconn, dst, id);
}

/// One response as a list of slices, so a large body is copied once.
const Answer = struct {
    const max_frames = response_mod.max_stream_chunks + 2;

    parts: [2 * max_frames][]const u8 = undefined,
    count: usize = 0,
    heads: [max_frames][16]u8 = undefined,
    frames: usize = 0,
    len: usize = 0,

    fn frame(self: *Answer, ty: u64, data: []const []const u8) Error!void {
        if (self.frames == self.heads.len or self.count + 1 + data.len > self.parts.len) return error.NoSpace;
        var total: usize = 0;
        for (data) |d| total += d.len;
        const head = &self.heads[self.frames];
        self.frames += 1;
        var n = try putVar(head, ty);
        n += try putVar(head[n..], total);
        self.parts[self.count] = head[0..n];
        @memcpy(self.parts[self.count + 1 ..][0..data.len], data);
        self.count += 1 + data.len;
        self.len += n + total;
    }

    /// Queue the stream on the link, or write it as one STREAM frame.
    fn send(self: *const Answer, qconn: *quic.QuicConn, dst: []u8, id: u64) Error!usize {
        const parts = self.parts[0..self.count];
        if (qconn.link.gpa != null) {
            try qconn.link.sendStream(id, parts, true);
            return 0;
        }
        var n = try streamHead(dst, id, self.len, true);
        if (n + self.len > dst.len) return error.NoSpace;
        for (parts) |p| {
            @memcpy(dst[n..][0..p.len], p);
            n += p.len;
        }
        return n;
    }
};

/// Control and QPACK streams. They stay open for the life of the connection. RFC 9114 section 6.2.1.
fn openControls(qconn: *quic.QuicConn, dst: []u8) Error!usize {
    const Uni = struct { id: u64, bytes: []const u8 };
    const streams = [_]Uni{
        .{ .id = 3, .bytes = &.{ 0x00, 0x04, 0x00 } },
        .{ .id = 7, .bytes = &.{0x02} },
        .{ .id = 11, .bytes = &.{0x03} },
    };
    for (streams) |s| _ = try ensureStream(qconn, s.id, true);
    const link = &qconn.link;
    if (link.gpa != null) {
        if (link.controls) return 0;
        for (streams) |s| try link.sendStream(s.id, &.{s.bytes}, false);
        link.controls = true;
        return 0;
    }
    var n: usize = 0;
    for (streams) |s| n += try writeStream(dst[n..], s.id, s.bytes, false);
    return n;
}

fn refuse(qconn: *quic.QuicConn, dst: []u8, id: u64, code: u64) Error!usize {
    if (qconn.link.gpa == null) return writeStreamReset(dst, id, code);
    try qconn.link.resetStream(id, code, true);
    return 0;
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

fn streamHead(dst: []u8, id: u64, len: usize, fin: bool) Error!usize {
    if (dst.len < 4) return error.NoSpace;
    dst[0] = 0x0e | @as(u8, @intFromBool(fin));
    var n: usize = 1;
    n += try putVar(dst[n..], id);
    n += try putVar(dst[n..], 0);
    n += try putVar(dst[n..], len);
    return n;
}

fn writeStream(dst: []u8, id: u64, data: []const u8, fin: bool) Error!usize {
    const n = try streamHead(dst, id, data.len, fin);
    if (n + data.len > dst.len) return error.NoSpace;
    @memcpy(dst[n..][0..data.len], data);
    return n + data.len;
}

fn listBidi(payload: []const u8, ids: []u64) Error!usize {
    var n: usize = 0;
    var pos: usize = 0;
    while (pos < payload.len) {
        if (quic.skipAuxFrame(payload, &pos) catch return error.Packet) continue;
        const b = payload[pos];
        if (b & 0xf8 != 0x08) return error.Packet;
        pos += 1;
        const sid = quic.readVarint(payload, &pos) catch return error.Packet;
        if (b & 0x04 != 0) _ = quic.readVarint(payload, &pos) catch return error.Packet;
        const rest = payload.len - pos;
        const len = if (b & 0x02 != 0) quic.readVarint(payload, &pos) catch return error.Packet else rest;
        if (pos + len > payload.len) return error.Packet;
        pos += @intCast(len);
        if (sid & 3 != 0) continue;
        var seen = false;
        for (ids[0..n]) |have| {
            if (have == sid) seen = true;
        }
        if (seen or n >= ids.len) continue;
        ids[n] = sid;
        n += 1;
    }
    return n;
}

fn frameCancels(payload: []const u8, id: u64) bool {
    var pos: usize = 0;
    while (pos < payload.len) {
        const b = payload[pos];
        if (b == 0x04 or b == 0x05) {
            var p = pos + 1;
            const sid = quic.readVarint(payload, &p) catch return false;
            if (sid == id) return true;
        }
        if (quic.skipAuxFrame(payload, &pos) catch return false) continue;
        if (pos >= payload.len) return false;
        const ty = payload[pos];
        if (ty & 0xf8 != 0x08) return false;
        pos += 1;
        _ = quic.readVarint(payload, &pos) catch return false;
        if (ty & 0x04 != 0) _ = quic.readVarint(payload, &pos) catch return false;
        const rest = payload.len - pos;
        const len = if (ty & 0x02 != 0) quic.readVarint(payload, &pos) catch return false else rest;
        if (pos + len > payload.len) return false;
        pos += @intCast(len);
    }
    return false;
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

pub const H3Row = struct {
    workload: []const u8,
    rps: f64,
    p50_ms: f64,
    p99_ms: f64,
};

pub fn formatH3Measurement(dst: []u8, machine: []const u8, command: []const u8, rows: []const H3Row) []u8 {
    var n: usize = 0;
    const head = std.fmt.bufPrint(dst[n..], "machine: {s}\ncommand: {s}\n", .{ machine, command }) catch return dst[0..n];
    n += head.len;
    for (rows) |row| {
        const line = std.fmt.bufPrint(dst[n..], "workload: {s}\nrps: {d:.0}\np50_ms: {d:.2}\np99_ms: {d:.2}\n", .{
            row.workload, row.rps, row.p50_ms, row.p99_ms,
        }) catch break;
        n += line.len;
    }
    return dst[0..n];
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

fn frameGrpc(dst: []u8, flag: u8, declared: usize, payload: []const u8) usize {
    dst[0] = flag;
    std.mem.writeInt(u32, dst[1..5], @intCast(declared), .big);
    @memcpy(dst[5..][0..payload.len], payload);
    return 5 + payload.len;
}

fn copyTrailer(payload: []const u8, name: []const u8, dst: []u8) !?usize {
    var stream: [4096]u8 = undefined;
    const n = try collectStream(payload, 0, &stream);
    var pos: usize = 0;
    var seen: usize = 0;
    while (pos < n) {
        const frame = try readH3(stream[0..n], &pos);
        if (frame.type != 0x01) continue;
        seen += 1;
        if (seen == 1) continue;
        var headers: [8]qpack.Header = undefined;
        var arena: [512]u8 = undefined;
        const decoded = qpack.decodeSection(frame.data, &headers, &arena) catch return error.Compression;
        for (headers[0..decoded.headers]) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, name)) continue;
            if (h.value.len > dst.len) return error.NoSpace;
            @memcpy(dst[0..h.value.len], h.value);
            return h.value.len;
        }
    }
    return null;
}

test "HTTP/3 unary gRPC matches the handler bytes and trailer" {
    const Echo = struct {
        var calls: usize = 0;
        var len: usize = 0;
        var body: [32]u8 = undefined;
        var http3: bool = false;
        fn handle(req: *const conn.Request, resp: *conn.Response) void {
            calls += 1;
            len = @min(req.body.len, body.len);
            @memcpy(body[0..len], req.body[0..len]);
            http3 = req.version == .http_3;
            resp.status = 418;
            resp.body = req.body;
            resp.setHeader("x-ok", "yes") catch {};
        }
    };
    Echo.calls = 0;
    var framed: [16]u8 = undefined;
    const flen = frameGrpc(&framed, 0, 4, "ping");
    var wire: [1400]u8 = undefined;
    const rn = try writeUnary(&wire, "/Echo/Once", "application/grpc", framed[0..flen]);
    var out: [4096]u8 = undefined;
    const limits: conn.Limits = .{ .grpc = true, .max_body_len = 32 };
    const sn = try writeReply(limits, wire[0..rn], Echo.handle, &out);
    try std.testing.expectEqual(@as(usize, 1), Echo.calls);
    try std.testing.expect(Echo.http3);
    try std.testing.expectEqualStrings("ping", Echo.body[0..Echo.len]);
    var body: [32]u8 = undefined;
    const reply = try readReply(out[0..sn], &body);
    try std.testing.expectEqual(@as(u16, 200), reply.status);
    try std.testing.expectEqualStrings(framed[0..flen], body[0..reply.body_len]);
    try expectResponseField(out[0..sn], "content-type", "application/grpc");
    try expectResponseField(out[0..sn], "grpc-status", null);
    try expectResponseField(out[0..sn], "x-ok", "yes");
    var trailer: [8]u8 = undefined;
    const tn = (try copyTrailer(out[0..sn], "grpc-status", &trailer)).?;
    try std.testing.expectEqualStrings("0", trailer[0..tn]);
    try std.testing.expect(try copyTrailer(out[0..sn], "grpc-message", &trailer) == null);

    const Status = struct {
        var calls: usize = 0;
        fn handle(req: *const conn.Request, resp: *conn.Response) void {
            calls += 1;
            resp.body = req.body;
            resp.setHeader("grpc-status", "12") catch {};
            resp.setHeader("grpc-message", "nope") catch {};
        }
    };
    Status.calls = 0;
    const sn2 = try writeReply(limits, wire[0..rn], Status.handle, &out);
    try std.testing.expectEqual(@as(usize, 1), Status.calls);
    const t2 = (try copyTrailer(out[0..sn2], "grpc-status", &trailer)).?;
    try std.testing.expectEqualStrings("12", trailer[0..t2]);
    const tm = (try copyTrailer(out[0..sn2], "grpc-message", &trailer)).?;
    try std.testing.expectEqualStrings("nope", trailer[0..tm]);

    var empty: [8]u8 = undefined;
    const en = frameGrpc(&empty, 0, 0, "");
    const ern = try writeUnary(&wire, "/Echo/Once", "application/grpc+proto", empty[0..en]);
    const Empty = struct {
        var len: usize = 99;
        fn handle(req: *const conn.Request, resp: *conn.Response) void {
            len = req.body.len;
            resp.body = req.body;
        }
    };
    const esn = try writeReply(limits, wire[0..ern], Empty.handle, &out);
    try std.testing.expectEqual(@as(usize, 0), Empty.len);
    const ereply = try readReply(out[0..esn], &body);
    try std.testing.expectEqualStrings(empty[0..en], body[0..ereply.body_len]);

    var get_req: [512]u8 = undefined;
    const grn = try writeGet(&get_req, "/plaintext", "localhost");
    const Plain = struct {
        fn handle(_: *const conn.Request, resp: *conn.Response) void {
            resp.body = "Hello, World!";
        }
    };
    const gsn = try writeReply(limits, get_req[0..grn], Plain.handle, &out);
    const greply = try readReply(out[0..gsn], &body);
    try std.testing.expectEqualStrings("Hello, World!", body[0..greply.body_len]);
    try std.testing.expect(try copyTrailer(out[0..gsn], "grpc-status", &trailer) == null);

    const Off = struct {
        var len: usize = 0;
        fn handle(req: *const conn.Request, resp: *conn.Response) void {
            len = req.body.len;
            resp.body = "plain";
        }
    };
    const rn_off = try writeUnary(&wire, "/Echo/Once", "application/grpc", framed[0..flen]);
    const osn = try writeReply(.{ .max_body_len = 32 }, wire[0..rn_off], Off.handle, &out);
    try std.testing.expectEqual(@as(usize, 9), Off.len);
    const oreply = try readReply(out[0..osn], &body);
    try std.testing.expectEqualStrings("plain", body[0..oreply.body_len]);
    try std.testing.expect(try copyTrailer(out[0..osn], "grpc-status", &trailer) == null);
}

test "HTTP/3 gRPC refusals skip the handler" {
    const Count = struct {
        var calls: usize = 0;
        fn handle(req: *const conn.Request, resp: *conn.Response) void {
            calls += 1;
            resp.body = req.body;
        }
    };
    const limits: conn.Limits = .{ .grpc = true, .max_body_len = 4 };
    var out: [4096]u8 = undefined;
    var wire: [1400]u8 = undefined;
    var framed: [32]u8 = undefined;
    var trailer: [8]u8 = undefined;

    Count.calls = 0;
    var n = frameGrpc(&framed, 1, 1, "a");
    var rn = try writeUnary(&wire, "/Echo/Once", "application/grpc", framed[0..n]);
    var sn = try writeReply(limits, wire[0..rn], Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 0), Count.calls);
    var tn = (try copyTrailer(out[0..sn], "grpc-status", &trailer)).?;
    try std.testing.expectEqualStrings("13", trailer[0..tn]);

    n = frameGrpc(&framed, 0, 1, "a");
    const second = frameGrpc(framed[n..], 0, 1, "b");
    rn = try writeUnary(&wire, "/Echo/Once", "application/grpc", framed[0 .. n + second]);
    sn = try writeReply(.{ .grpc = true, .max_body_len = 32 }, wire[0..rn], Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 1), Count.calls);
    tn = (try copyTrailer(out[0..sn], "grpc-status", &trailer)).?;
    try std.testing.expectEqualStrings("0", trailer[0..tn]);

    Count.calls = 0;
    n = frameGrpc(&framed, 0, 4, "a");
    rn = try writeUnary(&wire, "/Echo/Once", "application/grpc", framed[0..n]);
    sn = try writeReply(limits, wire[0..rn], Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 0), Count.calls);
    tn = (try copyTrailer(out[0..sn], "grpc-status", &trailer)).?;
    try std.testing.expectEqualStrings("13", trailer[0..tn]);

    n = frameGrpc(&framed, 0, 5, "abcde");
    rn = try writeUnary(&wire, "/Echo/Once", "application/grpc", framed[0..n]);
    sn = try writeReply(limits, wire[0..rn], Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 0), Count.calls);
    tn = (try copyTrailer(out[0..sn], "grpc-status", &trailer)).?;
    try std.testing.expectEqualStrings("8", trailer[0..tn]);

    n = frameGrpc(&framed, 0, 4, "abcd");
    rn = try writeUnary(&wire, "/Echo/Once", "application/grpc", framed[0..n]);
    sn = try writeReply(limits, wire[0..rn], Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 1), Count.calls);
    var body: [16]u8 = undefined;
    const exact = try readReply(out[0..sn], &body);
    try std.testing.expectEqualStrings("abcd", body[5..exact.body_len]);

    const Raw = struct {
        var len: usize = 0;
        fn handle(req: *const conn.Request, resp: *conn.Response) void {
            len = req.body.len;
            resp.body = "plain";
        }
    };
    const wide: conn.Limits = .{ .grpc = true, .max_body_len = 32 };
    n = frameGrpc(&framed, 0, 4, "abcd");
    rn = try writeUnary(&wire, "/nope", "application/grpc", framed[0..n]);
    sn = try writeReply(wide, wire[0..rn], Raw.handle, &out);
    try std.testing.expectEqual(@as(usize, 9), Raw.len);
    try std.testing.expect(try copyTrailer(out[0..sn], "grpc-status", &trailer) == null);

    rn = try writeUnary(&wire, "/Echo/Once", "text/plain", "hi");
    sn = try writeReply(wide, wire[0..rn], Raw.handle, &out);
    try std.testing.expectEqual(@as(usize, 2), Raw.len);
    try std.testing.expect(try copyTrailer(out[0..sn], "grpc-status", &trailer) == null);

    Count.calls = 0;
    n = frameGrpc(&framed, 1, 1, "a");
    rn = try writeUnary(&wire, "/Echo/Once", "application/grpc", framed[0..n]);
    _ = try writeReply(limits, wire[0..rn], Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 0), Count.calls);
    n = frameGrpc(&framed, 0, 4, "abcd");
    rn = try writeUnary(&wire, "/Echo/Once", "application/grpc", framed[0..n]);
    sn = try writeReply(limits, wire[0..rn], Count.handle, &out);
    try std.testing.expectEqual(@as(usize, 1), Count.calls);
}
