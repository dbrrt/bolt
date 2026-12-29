const std = @import("std");
const quic_tls = @import("quic_tls.zig");

const HkdfSha256 = std.crypto.kdf.hkdf.HkdfSha256;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Aes128Gcm = std.crypto.aead.aes_gcm.Aes128Gcm;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;

pub const Error = error{ Crypto, NoSpace, Protocol };

/// ALPN result. `h2` is HTTP/2. Anything else on the wire is HTTP/1.1.
pub const Alpn = enum { http1, h2 };

pub const Push = struct {
    written: usize = 0,
    plain_len: usize = 0,
    ready: bool = false,
    alpn: Alpn = .http1,
};

/// Largest plaintext in one record, and largest record on the wire. RFC 8446, sections 5.1 and 5.2.
pub const max_plain = 16384;
const max_fragment = max_plain + 256;
pub const max_record = 5 + max_fragment;

const Stage = enum { hello, flight, open };

/// TLS 1.3 on TCP. X25519, AES-128-GCM or ChaCha20-Poly1305, one certificate.
/// No resumption, no early data, no client certificates. ALPN `h2` selects HTTP/2.
pub const Session = struct {
    server: bool = false,
    identity: ?*const quic_tls.Identity = null,
    suite: quic_tls.Suite = .aes_128_gcm,
    alpn: Alpn = .http1,
    /// Server: the client offered ALPN, so the answer carries it.
    alpn_offered: bool = false,
    stage: Stage = .hello,
    x_secret: [32]u8 = [_]u8{0} ** 32,
    x_public: [32]u8 = [_]u8{0} ** 32,
    peer_x: [32]u8 = [_]u8{0} ** 32,
    shared: [32]u8 = [_]u8{0} ** 32,
    random: [32]u8 = [_]u8{0} ** 32,
    sid: [32]u8 = [_]u8{0} ** 32,
    sid_len: u8 = 0,
    transcript: Sha256 = Sha256.init(.{}),
    client_hs: [32]u8 = [_]u8{0} ** 32,
    server_hs: [32]u8 = [_]u8{0} ** 32,
    client_app: [32]u8 = [_]u8{0} ** 32,
    server_app: [32]u8 = [_]u8{0} ** 32,
    read_key: [32]u8 = [_]u8{0} ** 32,
    read_iv: [12]u8 = [_]u8{0} ** 12,
    write_key: [32]u8 = [_]u8{0} ** 32,
    write_iv: [12]u8 = [_]u8{0} ** 12,
    read_seq: u64 = 0,
    write_seq: u64 = 0,
    read_app: bool = false,
    write_app: bool = false,
    hs_keys: bool = false,
    /// Start of a record whose end has not arrived. A record that does not fit in `rec` is kept in
    /// `big`, which is allocated for the first one.
    rec: [4608]u8 = undefined,
    big: []u8 = &.{},
    rec_len: usize = 0,
    hs_acc: [3072]u8 = undefined,
    hs_len: usize = 0,
    hs_read: usize = 0,
    /// Client offers AES-128-GCM. Turn this off to force ChaCha20-Poly1305.
    offer_aes: bool = true,
    offer_chacha: bool = true,
    ready: bool = false,
    cert_pub: [65]u8 = [_]u8{0} ** 65,
    /// When set, the server certificate DER must match these bytes.
    expect_der: []const u8 = "",
    /// Session ticket offered on the next handshake. Empty means a full handshake.
    ticket: []const u8 = "",
    ticket_buf: [256]u8 = undefined,
    ticket_len: usize = 0,
    ticket_nonce: [32]u8 = [_]u8{0} ** 32,
    resumed: bool = false,
    /// Optional SNI host sent by the client. Empty omits the extension.
    sni: []const u8 = "",
    key_updates: u8 = 0,

    pub fn initServer(identity: *const quic_tls.Identity, seed: [32]u8, random_bytes: [32]u8) Error!Session {
        const kp = std.crypto.dh.X25519.KeyPair.generateDeterministic(seed) catch return error.Crypto;
        return .{
            .server = true,
            .identity = identity,
            .x_secret = kp.secret_key,
            .x_public = kp.public_key,
            .random = random_bytes,
        };
    }

    pub fn initClient(seed: [32]u8, random_bytes: [32]u8, alpn: Alpn) Error!Session {
        const kp = std.crypto.dh.X25519.KeyPair.generateDeterministic(seed) catch return error.Crypto;
        return .{
            .server = false,
            .alpn = alpn,
            .x_secret = kp.secret_key,
            .x_public = kp.public_key,
            .random = random_bytes,
            .sid = random_bytes,
            .sid_len = 32,
        };
    }

    pub fn deinit(self: *Session) void {
        if (self.big.len > 0) std.heap.page_allocator.free(self.big);
        self.big = &.{};
        self.rec_len = 0;
    }

    pub fn clientHello(self: *Session, out: []u8) Error!usize {
        if (self.server) return error.Crypto;
        var msg: [512]u8 = undefined;
        var b = Cursor.init(&msg);
        const at = try b.startMsg(1);
        try b.putU16(0x0303);
        try b.bytes(&self.random);
        try b.putU8(self.sid_len);
        try b.bytes(self.sid[0..self.sid_len]);
        const suites: usize = @as(usize, @intFromBool(self.offer_aes)) + @as(usize, @intFromBool(self.offer_chacha));
        if (suites == 0) return error.Crypto;
        try b.putU16(@intCast(suites * 2));
        if (self.offer_aes) try b.putU16(0x1301);
        if (self.offer_chacha) try b.putU16(0x1303);
        try b.putU8(1);
        try b.putU8(0);
        const ext_at = b.n;
        try b.putU16(0);
        try putExt(&b, 0x002b, &[_]u8{ 0x02, 0x03, 0x04 });
        try putExt(&b, 0x000a, &[_]u8{ 0x00, 0x02, 0x00, 0x1d });
        try putExt(&b, 0x000d, &[_]u8{ 0x00, 0x02, 0x04, 0x03 });
        var share: [38]u8 = undefined;
        std.mem.writeInt(u16, share[0..2], 36, .big);
        std.mem.writeInt(u16, share[2..4], 0x001d, .big);
        std.mem.writeInt(u16, share[4..6], 32, .big);
        @memcpy(share[6..38], &self.x_public);
        try putExt(&b, 0x0033, &share);
        if (self.alpn == .h2) {
            try putExt(&b, 0x0010, &[_]u8{ 0x00, 0x03, 0x02, 'h', '2' });
        } else {
            try putExt(&b, 0x0010, &[_]u8{ 0x00, 0x09, 0x08, 'h', 't', 't', 'p', '/', '1', '.', '1' });
        }
        if (self.sni.len > 0 and self.sni.len <= 253) {
            var sni_ext: [260]u8 = undefined;
            const list_len: u16 = @intCast(3 + self.sni.len);
            std.mem.writeInt(u16, sni_ext[0..2], list_len, .big);
            sni_ext[2] = 0;
            std.mem.writeInt(u16, sni_ext[3..5], @intCast(self.sni.len), .big);
            @memcpy(sni_ext[5..][0..self.sni.len], self.sni);
            try putExt(&b, 0x0000, sni_ext[0 .. 5 + self.sni.len]);
        }
        b.patch16(ext_at);
        try b.endMsg(at);
        self.append(b.written());
        return writePlainRecord(out, 22, b.written());
    }

    /// Feed handshake or application records. Handshake output lands in `out`.
    /// Decrypted application data lands in `plain`.
    pub fn push(self: *Session, input: []const u8, out: []u8, plain: []u8) Error!Push {
        var got: Push = .{};
        var rest = input;
        while (rest.len > 0) {
            if (self.rec_len == 0) {
                if (try recordLen(rest)) |total| {
                    if (rest.len >= total) {
                        try self.onRecord(rest[0..total], out, plain, &got);
                        rest = rest[total..];
                        continue;
                    }
                }
            }
            // A record in pieces: its header first, then as much as the header declares.
            const total = try recordLen(self.hold()[0..self.rec_len]) orelse 5;
            if (total > self.hold().len) try self.growHold();
            const take = @min(total - self.rec_len, rest.len);
            @memcpy(self.hold()[self.rec_len..][0..take], rest[0..take]);
            self.rec_len += take;
            rest = rest[take..];
            const whole = try recordLen(self.hold()[0..self.rec_len]) orelse continue;
            if (self.rec_len < whole) continue;
            self.rec_len = 0;
            try self.onRecord(self.hold()[0..whole], out, plain, &got);
        }
        got.ready = self.ready;
        got.alpn = self.alpn;
        return got;
    }

    fn hold(self: *Session) []u8 {
        return if (self.big.len > 0) self.big else &self.rec;
    }

    fn growHold(self: *Session) Error!void {
        const big = std.heap.page_allocator.alloc(u8, max_record) catch return error.NoSpace;
        @memcpy(big[0..self.rec_len], self.rec[0..self.rec_len]);
        self.big = big;
    }

    fn onRecord(self: *Session, rec: []const u8, out: []u8, plain: []u8, got: *Push) Error!void {
        const frag = rec[5..];
        switch (rec[0]) {
            20 => return,
            22 => return self.handshakePlain(frag, out, &got.written),
            23 => {},
            else => return error.Protocol,
        }
        const room = plain[got.plain_len..];
        if (frag.len > room.len + 16) return self.onLargeRecord(frag, out, room, got);
        const n = try self.openRecord(frag, room);
        const body = try stripInner(room[0..n]);
        try self.onInner(body, out, got);
        if (body.ty == 23) got.plain_len += body.data.len;
    }

    /// For a caller whose `plain` is smaller than the padded record.
    fn onLargeRecord(self: *Session, frag: []const u8, out: []u8, room: []u8, got: *Push) Error!void {
        var inner: [max_fragment]u8 = undefined;
        const n = try self.openRecord(frag, &inner);
        const body = try stripInner(inner[0..n]);
        try self.onInner(body, out, got);
        if (body.ty != 23) return;
        if (body.data.len > room.len) return error.NoSpace;
        @memcpy(room[0..body.data.len], body.data);
        got.plain_len += body.data.len;
    }

    fn onInner(self: *Session, body: Inner, out: []u8, got: *Push) Error!void {
        if (body.data.len > max_plain) return error.Protocol;
        switch (body.ty) {
            22 => try self.handshakePlain(body.data, out, &got.written),
            23 => {},
            else => return error.Protocol,
        }
    }

    /// Encrypt application data. The handshake must be finished.
    pub fn seal(self: *Session, data: []const u8, out: []u8) Error!usize {
        if (!self.ready or !self.write_app) return error.Crypto;
        return self.writeApp(out, 23, data);
    }

    fn handshakePlain(self: *Session, frag: []const u8, out: []u8, written: *usize) Error!void {
        if (self.hs_len + frag.len > self.hs_acc.len) return error.Protocol;
        @memcpy(self.hs_acc[self.hs_len..][0..frag.len], frag);
        self.hs_len += frag.len;
        while (self.hs_read + 4 <= self.hs_len) {
            const len: usize = readU24(self.hs_acc[self.hs_read + 1 ..][0..3]);
            if (self.hs_read + 4 + len > self.hs_len) break;
            const msg = self.hs_acc[self.hs_read .. self.hs_read + 4 + len];
            var copy: [2048]u8 = undefined;
            if (msg.len > copy.len) return error.Protocol;
            @memcpy(copy[0..msg.len], msg);
            self.hs_read += msg.len;
            try self.onMsg(copy[0..msg.len], out, written);
        }
    }

    fn onMsg(self: *Session, msg: []const u8, out: []u8, written: *usize) Error!void {
        switch (msg[0]) {
            1 => try self.onClientHello(msg, out, written),
            2 => try self.onServerHello(msg),
            8 => try self.onExtensions(msg),
            11 => try self.onCertificate(msg),
            15 => try self.onCertVerify(msg),
            20 => try self.onFinished(msg, out, written),
            24 => try self.onKeyUpdate(msg),
            else => return error.Crypto,
        }
    }

    fn onClientHello(self: *Session, msg: []const u8, out: []u8, written: *usize) Error!void {
        if (!self.server or self.stage != .hello) return error.Crypto;
        const body = msg[4..];
        var p: usize = 0;
        if (body.len < 35) return error.Crypto;
        p += 34;
        const sid_len = body[p];
        p += 1;
        if (sid_len > 32 or p + sid_len > body.len) return error.Crypto;
        self.sid_len = sid_len;
        @memcpy(self.sid[0..sid_len], body[p .. p + sid_len]);
        p += sid_len;
        if (p + 2 > body.len) return error.Crypto;
        const cs_len = readU16(body[p..][0..2]);
        p += 2;
        if (p + cs_len + 1 > body.len) return error.Crypto;
        var have_aes = false;
        var have_chacha = false;
        var i: usize = 0;
        while (i + 1 < cs_len) : (i += 2) {
            const cs = readU16(body[p + i ..][0..2]);
            if (cs == 0x1301) have_aes = true;
            if (cs == 0x1303) have_chacha = true;
        }
        if (!have_aes and !have_chacha) return error.Crypto;
        self.suite = if (have_aes) .aes_128_gcm else .chacha20_poly1305;
        p += cs_len;
        const comp_len = body[p];
        p += 1 + comp_len;
        if (p + 2 > body.len) return error.Crypto;
        const ext_len = readU16(body[p..][0..2]);
        p += 2;
        if (p + ext_len != body.len) return error.Crypto;
        const exts = body[p .. p + ext_len];
        const versions = findExt(exts, 0x002b) orelse return error.Crypto;
        if (!versionsHas13(versions)) return error.Crypto;
        const share = findExt(exts, 0x0033) orelse return error.Crypto;
        try takeShare(self, share, true);
        const sigs = findExt(exts, 0x000d) orelse return error.Crypto;
        if (!sigsHaveP256(sigs)) return error.Crypto;
        if (findExt(exts, 0x0000)) |sni| {
            if (!validSni(sni)) return error.Crypto;
        }
        if (findExt(exts, 0x0010)) |alpn| {
            self.alpn = chooseAlpn(alpn) orelse return error.Crypto;
            self.alpn_offered = true;
        } else self.alpn = .http1;
        self.append(msg);
        self.shared = std.crypto.dh.X25519.scalarmult(self.x_secret, self.peer_x) catch return error.Crypto;
        const n = try self.writeServerFlight(out[written.*..]);
        written.* += n;
        self.stage = .flight;
    }

    fn writeServerFlight(self: *Session, out: []u8) Error!usize {
        var pos: usize = 0;
        var sh: [128]u8 = undefined;
        var b = Cursor.init(&sh);
        const at = try b.startMsg(2);
        try b.putU16(0x0303);
        try b.bytes(&self.random);
        try b.putU8(self.sid_len);
        try b.bytes(self.sid[0..self.sid_len]);
        try b.putU16(if (self.suite == .aes_128_gcm) 0x1301 else 0x1303);
        try b.putU8(0);
        const ext_at = b.n;
        try b.putU16(0);
        try putExt(&b, 0x002b, &[_]u8{ 0x03, 0x04 });
        var share: [36]u8 = undefined;
        std.mem.writeInt(u16, share[0..2], 0x001d, .big);
        std.mem.writeInt(u16, share[2..4], 32, .big);
        @memcpy(share[4..36], &self.x_public);
        try putExt(&b, 0x0033, &share);
        b.patch16(ext_at);
        try b.endMsg(at);
        self.append(b.written());
        pos += try writePlainRecord(out[pos..], 22, b.written());
        pos += try writePlainRecord(out[pos..], 20, &[_]u8{0x01});
        const th = transcriptHash(&self.transcript);
        const hs = handshakeSecret(self.shared);
        self.client_hs = expandLabelCtx(hs, "c hs traffic", th);
        self.server_hs = expandLabelCtx(hs, "s hs traffic", th);
        self.hs_keys = true;
        self.installWrite(self.server_hs, false);
        self.installRead(self.client_hs, false);

        const id = self.identity orelse return error.Crypto;
        var flight: [2560]u8 = undefined;
        var f = Cursor.init(&flight);
        {
            const eat = try f.startMsg(8);
            const alpn_at = f.n;
            try f.putU16(0);
            if (!self.alpn_offered) {
                // An extension the client did not send must not be answered.
            } else if (self.alpn == .h2) {
                try putExt(&f, 0x0010, &[_]u8{ 0x00, 0x03, 0x02, 'h', '2' });
            } else {
                try putExt(&f, 0x0010, &[_]u8{ 0x00, 0x09, 0x08, 'h', 't', 't', 'p', '/', '1', '.', '1' });
            }
            f.patch16(alpn_at);
            try f.endMsg(eat);
        }
        self.append(f.written());
        const ee_end = f.n;
        {
            const cat = try f.startMsg(11);
            try f.putU8(0);
            const list_at = f.n;
            try f.putU24(0);
            try f.putU24(@intCast(id.cert_len));
            try f.bytes(id.cert());
            try f.putU16(0);
            const list_len: u24 = @intCast(f.n - list_at - 3);
            std.mem.writeInt(u24, f.d[list_at..][0..3], list_len, .big);
            try f.endMsg(cat);
        }
        self.append(f.d[ee_end..f.n]);
        const cert_end = f.n;
        const th_cv = transcriptHash(&self.transcript);
        var signed_buf: [160]u8 = undefined;
        const signed = certVerifyMessage(&signed_buf, th_cv);
        const sig = id.key_pair.sign(signed, null) catch return error.Crypto;
        var der_buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
        const der = sig.toDer(&der_buf);
        {
            const vat = try f.startMsg(15);
            try f.putU16(0x0403);
            try f.putU16(@intCast(der.len));
            try f.bytes(der);
            try f.endMsg(vat);
        }
        self.append(f.d[cert_end..f.n]);
        const cv_end = f.n;
        const verify = finishedMac(self.server_hs, &self.transcript);
        {
            const fat = try f.startMsg(20);
            try f.bytes(&verify);
            try f.endMsg(fat);
        }
        self.append(f.d[cv_end..f.n]);
        pos += try self.writeApp(out[pos..], 22, f.written());
        self.deriveApp();
        self.installWrite(self.server_app, true);
        return pos;
    }

    fn onServerHello(self: *Session, msg: []const u8) Error!void {
        if (self.server or self.stage != .hello) return error.Crypto;
        const body = msg[4..];
        var p: usize = 34;
        if (body.len < 40) return error.Crypto;
        const sid_len = body[p];
        p += 1;
        if (p + sid_len > body.len) return error.Crypto;
        if (sid_len != self.sid_len or !std.mem.eql(u8, body[p .. p + sid_len], self.sid[0..sid_len])) return error.Crypto;
        p += sid_len;
        if (p + 3 > body.len) return error.Crypto;
        const cs = readU16(body[p..][0..2]);
        p += 2;
        self.suite = switch (cs) {
            0x1301 => .aes_128_gcm,
            0x1303 => .chacha20_poly1305,
            else => return error.Crypto,
        };
        p += 1;
        if (p + 2 > body.len) return error.Crypto;
        const ext_len = readU16(body[p..][0..2]);
        p += 2;
        if (p + ext_len != body.len) return error.Crypto;
        const share = findExt(body[p .. p + ext_len], 0x0033) orelse return error.Crypto;
        try takeShare(self, share, false);
        self.append(msg);
        self.shared = std.crypto.dh.X25519.scalarmult(self.x_secret, self.peer_x) catch return error.Crypto;
        const th = transcriptHash(&self.transcript);
        const hs = handshakeSecret(self.shared);
        self.client_hs = expandLabelCtx(hs, "c hs traffic", th);
        self.server_hs = expandLabelCtx(hs, "s hs traffic", th);
        self.hs_keys = true;
        self.installRead(self.server_hs, false);
        self.installWrite(self.client_hs, false);
        self.stage = .flight;
    }

    fn onExtensions(self: *Session, msg: []const u8) Error!void {
        if (self.server) return error.Crypto;
        self.append(msg);
        const body = msg[4..];
        if (body.len < 2) return error.Crypto;
        const ext_len = readU16(body[0..2]);
        if (ext_len + 2 != body.len) return error.Crypto;
        if (findExt(body[2..], 0x0010)) |alpn| {
            self.alpn = chooseAlpn(alpn) orelse return error.Crypto;
        }
    }

    fn onCertificate(self: *Session, msg: []const u8) Error!void {
        if (self.server) return error.Crypto;
        self.append(msg);
        const body = msg[4..];
        if (body.len < 8) return error.Crypto;
        const ctx_len = body[0];
        var p: usize = 1 + ctx_len + 3;
        if (p + 3 > body.len) return error.Crypto;
        const cert_len = readU24(body[p..][0..3]);
        p += 3;
        if (p + cert_len > body.len) return error.Crypto;
        const der = body[p .. p + cert_len];
        if (self.expect_der.len > 0 and !std.mem.eql(u8, der, self.expect_der)) return error.Crypto;
        const parsed = (std.crypto.Certificate{ .buffer = der, .index = 0 }).parse() catch return error.Crypto;
        const pk = parsed.pubKey();
        if (pk.len != 65) return error.Crypto;
        @memcpy(&self.cert_pub, pk);
        const sig = Ecdsa.Signature.fromDer(parsed.signature()) catch return error.Crypto;
        const public_key = Ecdsa.PublicKey.fromSec1(&self.cert_pub) catch return error.Crypto;
        sig.verify(parsed.message(), public_key) catch return error.Crypto;
    }

    fn onCertVerify(self: *Session, msg: []const u8) Error!void {
        if (self.server) return error.Crypto;
        const body = msg[4..];
        if (body.len < 4) return error.Crypto;
        if (readU16(body[0..2]) != 0x0403) return error.Crypto;
        const sig_len = readU16(body[2..4]);
        if (4 + sig_len != body.len) return error.Crypto;
        var signed_buf: [160]u8 = undefined;
        const signed = certVerifyMessage(&signed_buf, transcriptHash(&self.transcript));
        const sig = Ecdsa.Signature.fromDer(body[4 .. 4 + sig_len]) catch return error.Crypto;
        const public_key = Ecdsa.PublicKey.fromSec1(&self.cert_pub) catch return error.Crypto;
        sig.verify(signed, public_key) catch return error.Crypto;
        self.append(msg);
    }

    fn onFinished(self: *Session, msg: []const u8, out: []u8, written: *usize) Error!void {
        const body = msg[4..];
        if (body.len != 32) return error.Crypto;
        if (self.server) {
            const expect = finishedMac(self.client_hs, &self.transcript);
            if (!std.crypto.timing_safe.eql([32]u8, expect, body[0..32].*)) return error.Crypto;
            self.append(msg);
            self.installRead(self.client_app, true);
            self.ready = true;
            self.stage = .open;
            return;
        }
        const expect = finishedMac(self.server_hs, &self.transcript);
        if (!std.crypto.timing_safe.eql([32]u8, expect, body[0..32].*)) return error.Crypto;
        self.append(msg);
        self.deriveApp();
        const verify = finishedMac(self.client_hs, &self.transcript);
        var fin: [40]u8 = undefined;
        var b = Cursor.init(&fin);
        const at = try b.startMsg(20);
        try b.bytes(&verify);
        try b.endMsg(at);
        self.append(b.written());
        written.* += try self.writeApp(out[written.*..], 22, b.written());
        self.installWrite(self.client_app, true);
        self.installRead(self.server_app, true);
        self.ready = true;
        self.stage = .open;
    }

    fn deriveApp(self: *Session) void {
        const zeros = [_]u8{0} ** 32;
        var empty: [32]u8 = undefined;
        Sha256.hash(&.{}, &empty, .{});
        const derived = expandLabelCtx(handshakeSecret(self.shared), "derived", empty);
        const master = HkdfSha256.extract(&derived, &zeros);
        const th = transcriptHash(&self.transcript);
        self.client_app = expandLabelCtx(master, "c ap traffic", th);
        self.server_app = expandLabelCtx(master, "s ap traffic", th);
    }

    pub fn sendKeyUpdate(self: *Session, out: []u8) Error!usize {
        if (!self.ready) return error.Crypto;
        const msg = [_]u8{ 24, 0, 0, 1, 0 };
        const n = try self.writeApp(out, 22, &msg);
        self.client_app = updateSecret(self.client_app);
        self.server_app = updateSecret(self.server_app);
        if (self.server) self.installWrite(self.server_app, true) else self.installWrite(self.client_app, true);
        self.key_updates += 1;
        return n;
    }

    fn onKeyUpdate(self: *Session, msg: []const u8) Error!void {
        if (msg.len < 5) return error.Crypto;
        if (self.server) {
            self.client_app = updateSecret(self.client_app);
            self.installRead(self.client_app, true);
        } else {
            self.server_app = updateSecret(self.server_app);
            self.installRead(self.server_app, true);
        }
        self.key_updates += 1;
    }

    fn installRead(self: *Session, secret: [32]u8, app: bool) void {
        const keys = trafficKeys(secret, self.suite);
        self.read_key = keys.key;
        self.read_iv = keys.iv;
        self.read_seq = 0;
        self.read_app = app;
    }

    fn installWrite(self: *Session, secret: [32]u8, app: bool) void {
        const keys = trafficKeys(secret, self.suite);
        self.write_key = keys.key;
        self.write_iv = keys.iv;
        self.write_seq = 0;
        self.write_app = app;
    }

    fn openRecord(self: *Session, frag: []const u8, out: []u8) Error!usize {
        if (frag.len < 16) return error.Crypto;
        const cipher_len = frag.len - 16;
        if (cipher_len > out.len) return error.NoSpace;
        var aad: [5]u8 = undefined;
        aad[0] = 23;
        std.mem.writeInt(u16, aad[1..3], 0x0303, .big);
        std.mem.writeInt(u16, aad[3..5], @intCast(frag.len), .big);
        const nonce = xorNonce(self.read_iv, self.read_seq);
        const tag: [16]u8 = frag[cipher_len..][0..16].*;
        decrypt(self.suite, out[0..cipher_len], frag[0..cipher_len], tag, &aad, nonce, self.read_key) catch return error.Crypto;
        self.read_seq += 1;
        return cipher_len;
    }

    fn writeApp(self: *Session, out: []u8, inner_ty: u8, data: []const u8) Error!usize {
        const plain_len = data.len + 1;
        if (5 + plain_len + 16 > out.len) return error.NoSpace;
        if (data.len > max_plain) return error.Protocol;
        const text = out[5 .. 5 + plain_len];
        @memcpy(text[0..data.len], data);
        text[data.len] = inner_ty;
        out[0] = 23;
        std.mem.writeInt(u16, out[1..3], 0x0303, .big);
        std.mem.writeInt(u16, out[3..5], @intCast(plain_len + 16), .big);
        const nonce = xorNonce(self.write_iv, self.write_seq);
        var tag: [16]u8 = undefined;
        encrypt(self.suite, text, &tag, text, out[0..5], nonce, self.write_key);
        @memcpy(out[5 + plain_len ..][0..16], &tag);
        self.write_seq += 1;
        return 5 + plain_len + 16;
    }

    fn append(self: *Session, msg: []const u8) void {
        self.transcript.update(msg);
    }
};

fn encrypt(suite: quic_tls.Suite, cipher: []u8, tag: *[16]u8, plain: []const u8, aad: []const u8, nonce: [12]u8, key: [32]u8) void {
    switch (suite) {
        .aes_128_gcm => {
            var k: [16]u8 = undefined;
            @memcpy(&k, key[0..16]);
            Aes128Gcm.encrypt(cipher, tag, plain, aad, nonce, k);
        },
        .chacha20_poly1305 => {
            std.crypto.aead.chacha_poly.ChaCha20Poly1305.encrypt(cipher, tag, plain, aad, nonce, key);
        },
    }
}

fn decrypt(suite: quic_tls.Suite, plain: []u8, cipher: []const u8, tag: [16]u8, aad: []const u8, nonce: [12]u8, key: [32]u8) !void {
    switch (suite) {
        .aes_128_gcm => {
            var k: [16]u8 = undefined;
            @memcpy(&k, key[0..16]);
            try Aes128Gcm.decrypt(plain, cipher, tag, aad, nonce, k);
        },
        .chacha20_poly1305 => {
            try std.crypto.aead.chacha_poly.ChaCha20Poly1305.decrypt(plain, cipher, tag, aad, nonce, key);
        },
    }
}

/// Length of the record that starts at `bytes`, or `null` when its header is not complete.
fn recordLen(bytes: []const u8) Error!?usize {
    if (bytes.len < 5) return null;
    const len = std.mem.readInt(u16, bytes[3..5], .big);
    const cap: usize = if (bytes[0] == 23) max_fragment else max_plain;
    if (len > cap) return error.Protocol;
    return 5 + @as(usize, len);
}

const Inner = struct { ty: u8, data: []u8 };

fn stripInner(plain: []u8) Error!Inner {
    var n = plain.len;
    while (n > 0 and plain[n - 1] == 0) n -= 1;
    if (n == 0) return error.Crypto;
    return .{ .ty = plain[n - 1], .data = plain[0 .. n - 1] };
}

fn xorNonce(iv: [12]u8, seq: u64) [12]u8 {
    var n = iv;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        n[4 + i] ^= @truncate(seq >> @intCast(8 * (7 - i)));
    }
    return n;
}

fn writePlainRecord(out: []u8, ty: u8, data: []const u8) Error!usize {
    if (out.len < 5 + data.len) return error.NoSpace;
    out[0] = ty;
    std.mem.writeInt(u16, out[1..3], 0x0303, .big);
    std.mem.writeInt(u16, out[3..5], @intCast(data.len), .big);
    @memcpy(out[5..][0..data.len], data);
    return 5 + data.len;
}

fn trafficKeys(secret: [32]u8, suite: quic_tls.Suite) struct { key: [32]u8, iv: [12]u8 } {
    var key = [_]u8{0} ** 32;
    switch (suite) {
        .aes_128_gcm => key[0..16].* = std.crypto.tls.hkdfExpandLabel(HkdfSha256, secret, "key", "", 16),
        .chacha20_poly1305 => key = std.crypto.tls.hkdfExpandLabel(HkdfSha256, secret, "key", "", 32),
    }
    return .{
        .key = key,
        .iv = std.crypto.tls.hkdfExpandLabel(HkdfSha256, secret, "iv", "", 12),
    };
}

fn handshakeSecret(shared: [32]u8) [32]u8 {
    const zeros = [_]u8{0} ** 32;
    const early = HkdfSha256.extract(&zeros, &zeros);
    var empty: [32]u8 = undefined;
    Sha256.hash(&.{}, &empty, .{});
    const derived = expandLabelCtx(early, "derived", empty);
    return HkdfSha256.extract(&derived, &shared);
}

fn expandLabelCtx(secret: [32]u8, label: []const u8, ctx: [32]u8) [32]u8 {
    return std.crypto.tls.hkdfExpandLabel(HkdfSha256, secret, label, &ctx, 32);
}

fn updateSecret(secret: [32]u8) [32]u8 {
    return std.crypto.tls.hkdfExpandLabel(HkdfSha256, secret, "traffic upd", "", 32);
}

fn transcriptHash(running: *const Sha256) [32]u8 {
    var copy = running.*;
    var out: [32]u8 = undefined;
    copy.final(&out);
    return out;
}

fn finishedMac(traffic: [32]u8, running: *const Sha256) [32]u8 {
    const key = std.crypto.tls.hkdfExpandLabel(HkdfSha256, traffic, "finished", "", 32);
    const th = transcriptHash(running);
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, &th, &key);
    return mac;
}

fn certVerifyMessage(buf: []u8, transcript_hash: [32]u8) []const u8 {
    const ctx = "TLS 1.3, server CertificateVerify";
    @memset(buf[0..64], 0x20);
    @memcpy(buf[64..][0..ctx.len], ctx);
    buf[64 + ctx.len] = 0;
    @memcpy(buf[64 + ctx.len + 1 ..][0..32], &transcript_hash);
    return buf[0 .. 64 + ctx.len + 1 + 32];
}

fn takeShare(self: *Session, data: []const u8, list: bool) Error!void {
    var p: usize = if (list) 2 else 0;
    if (data.len < p + 4) return error.Crypto;
    while (p + 4 <= data.len) {
        const group = readU16(data[p..][0..2]);
        const klen = readU16(data[p + 2 ..][0..2]);
        p += 4;
        if (p + klen > data.len) return error.Crypto;
        if (group == 0x001d and klen == 32) {
            @memcpy(&self.peer_x, data[p..][0..32]);
            return;
        }
        p += klen;
        if (!list) break;
    }
    return error.Crypto;
}

fn versionsHas13(data: []const u8) bool {
    if (data.len < 3) return false;
    const n = data[0];
    if (n + 1 != data.len) return false;
    var p: usize = 1;
    while (p + 1 < data.len) : (p += 2) {
        if (readU16(data[p..][0..2]) == 0x0304) return true;
    }
    return false;
}

fn sigsHaveP256(data: []const u8) bool {
    if (data.len < 2) return false;
    const n = readU16(data[0..2]);
    if (n + 2 != data.len) return false;
    var p: usize = 2;
    while (p + 1 < data.len) : (p += 2) {
        if (readU16(data[p..][0..2]) == 0x0403) return true;
    }
    return false;
}

fn chooseAlpn(data: []const u8) ?Alpn {
    if (data.len < 2) return null;
    const list_len = readU16(data[0..2]);
    if (list_len + 2 != data.len) return null;
    var p: usize = 2;
    var h2 = false;
    while (p < data.len) {
        const n = data[p];
        p += 1;
        if (p + n > data.len) return null;
        if (n == 2 and std.mem.eql(u8, data[p .. p + n], "h2")) h2 = true;
        p += n;
    }
    return if (h2) .h2 else .http1;
}

fn readU16(b: *const [2]u8) u16 {
    return std.mem.readInt(u16, b, .big);
}

fn readU24(b: *const [3]u8) usize {
    return std.mem.readInt(u24, b, .big);
}

const Cursor = struct {
    d: []u8,
    n: usize = 0,

    fn init(d: []u8) Cursor {
        return .{ .d = d };
    }

    fn written(self: *const Cursor) []const u8 {
        return self.d[0..self.n];
    }

    fn bytes(self: *Cursor, v: []const u8) Error!void {
        if (self.n + v.len > self.d.len) return error.NoSpace;
        @memcpy(self.d[self.n..][0..v.len], v);
        self.n += v.len;
    }

    fn putU8(self: *Cursor, v: u8) Error!void {
        if (self.n + 1 > self.d.len) return error.NoSpace;
        self.d[self.n] = v;
        self.n += 1;
    }

    fn putU16(self: *Cursor, v: u16) Error!void {
        if (self.n + 2 > self.d.len) return error.NoSpace;
        std.mem.writeInt(u16, self.d[self.n..][0..2], v, .big);
        self.n += 2;
    }

    fn putU24(self: *Cursor, v: u24) Error!void {
        if (self.n + 3 > self.d.len) return error.NoSpace;
        std.mem.writeInt(u24, self.d[self.n..][0..3], v, .big);
        self.n += 3;
    }

    fn startMsg(self: *Cursor, ty: u8) Error!usize {
        try self.putU8(ty);
        const at = self.n;
        try self.putU24(0);
        return at;
    }

    fn endMsg(self: *Cursor, at: usize) Error!void {
        const len: u24 = @intCast(self.n - at - 3);
        std.mem.writeInt(u24, self.d[at..][0..3], len, .big);
    }

    fn patch16(self: *Cursor, at: usize) void {
        const len: u16 = @intCast(self.n - at - 2);
        std.mem.writeInt(u16, self.d[at..][0..2], len, .big);
    }
};

fn putExt(b: *Cursor, kind: u16, data: []const u8) Error!void {
    try b.putU16(kind);
    try b.putU16(@intCast(data.len));
    try b.bytes(data);
}

fn validSni(ext: []const u8) bool {
    if (ext.len < 5) return false;
    const list_len = readU16(ext[0..2]);
    if (list_len + 2 != ext.len) return false;
    if (ext[2] != 0) return false;
    const name_len = readU16(ext[3..5]);
    if (5 + name_len != ext.len or name_len == 0 or name_len > 253) return false;
    const name = ext[5..];
    if (name[0] == '.' or name[name.len - 1] == '.' or name[0] == '-') return false;
    for (name) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '.' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

fn findExt(exts: []const u8, kind: u16) ?[]const u8 {
    var p: usize = 0;
    while (p + 4 <= exts.len) {
        const id = readU16(exts[p..][0..2]);
        const len = readU16(exts[p + 2 ..][0..2]);
        p += 4;
        if (p + len > exts.len) return null;
        if (id == kind) return exts[p .. p + len];
        p += len;
    }
    return null;
}

fn roundtrip(alpn: Alpn, offer_chacha_only: bool) !void {
    const id = try quic_tls.loadIdentity(@import("h3_fixture.zig").cert_pem, @import("h3_fixture.zig").key_pem);
    var server = try Session.initServer(&id, [_]u8{0x11} ** 32, [_]u8{0x21} ** 32);
    var client = try Session.initClient([_]u8{0x31} ** 32, [_]u8{0x41} ** 32, alpn);
    if (offer_chacha_only) {
        client.offer_aes = false;
        client.offer_chacha = true;
    }
    var a: [4096]u8 = undefined;
    var b: [4096]u8 = undefined;
    var plain: [256]u8 = undefined;
    const hello_n = try client.clientHello(&a);
    const split = hello_n / 2;
    const early = try server.push(a[0..split], &b, &plain);
    try std.testing.expectEqual(@as(usize, 0), early.written);
    try std.testing.expect(!early.ready);
    const flight = try server.push(a[split..hello_n], &b, &plain);
    try std.testing.expect(flight.written > 40);
    try std.testing.expectEqual(alpn, flight.alpn);
    const back = try client.push(b[0..flight.written], &a, &plain);
    try std.testing.expect(back.ready);
    try std.testing.expect(back.written > 0);
    try std.testing.expectEqual(alpn, back.alpn);
    const done = try server.push(a[0..back.written], &b, &plain);
    try std.testing.expect(done.ready);
    const req = "GET /plaintext HTTP/1.1\r\nHost: a\r\n\r\n";
    const sn = try client.seal(req, &a);
    const got = try server.push(a[0..sn], &b, &plain);
    try std.testing.expectEqualStrings(req, plain[0..got.plain_len]);
    const rn = try server.seal("ok", &b);
    const opened = try client.push(b[0..rn], &a, &plain);
    try std.testing.expectEqualStrings("ok", plain[0..opened.plain_len]);
    if (offer_chacha_only) try std.testing.expectEqual(quic_tls.Suite.chacha20_poly1305, server.suite);
}

test "tls 1.3 selects h2 or http/1.1 and carries application data" {
    try roundtrip(.h2, false);
    try roundtrip(.http1, false);
    try roundtrip(.http1, true);
}

test "tls SNI completes and a malformed name fails" {
    const id = try quic_tls.loadIdentity(@import("h3_fixture.zig").cert_pem, @import("h3_fixture.zig").key_pem);
    var server = try Session.initServer(&id, [_]u8{0x11} ** 32, [_]u8{0x21} ** 32);
    var client = try Session.initClient([_]u8{0x31} ** 32, [_]u8{0x41} ** 32, .http1);
    client.sni = "localhost";
    var a: [4096]u8 = undefined;
    var b: [4096]u8 = undefined;
    var plain: [256]u8 = undefined;
    const hello_n = try client.clientHello(&a);
    const flight = try server.push(a[0..hello_n], &b, &plain);
    try std.testing.expect(flight.written > 40);

    var bad_server = try Session.initServer(&id, [_]u8{0x12} ** 32, [_]u8{0x22} ** 32);
    var bad_client = try Session.initClient([_]u8{0x32} ** 32, [_]u8{0x42} ** 32, .http1);
    bad_client.sni = "bad host";
    const bad_n = try bad_client.clientHello(&a);
    try std.testing.expectError(error.Crypto, bad_server.push(a[0..bad_n], &b, &plain));
}

test "tls key update lets later application data decrypt" {
    const id = try quic_tls.loadIdentity(@import("h3_fixture.zig").cert_pem, @import("h3_fixture.zig").key_pem);
    var server = try Session.initServer(&id, [_]u8{0x11} ** 32, [_]u8{0x21} ** 32);
    var client = try Session.initClient([_]u8{0x31} ** 32, [_]u8{0x41} ** 32, .http1);
    var a: [4096]u8 = undefined;
    var b: [4096]u8 = undefined;
    var plain: [256]u8 = undefined;
    const hello_n = try client.clientHello(&a);
    const flight = try server.push(a[0..hello_n], &b, &plain);
    const back = try client.push(b[0..flight.written], &a, &plain);
    _ = try server.push(a[0..back.written], &b, &plain);
    try std.testing.expect(client.ready and server.ready);
    const un = try client.sendKeyUpdate(&a);
    _ = try server.push(a[0..un], &b, &plain);
    const sn = try client.seal("ping", &a);
    const got = try server.push(a[0..sn], &b, &plain);
    try std.testing.expectEqualStrings("ping", plain[0..got.plain_len]);
}

/// A client and a server session that have finished the handshake.
fn finishedPair(id: *const quic_tls.Identity, server: *Session, client: *Session) !void {
    server.* = try Session.initServer(id, [_]u8{0x11} ** 32, [_]u8{0x21} ** 32);
    client.* = try Session.initClient([_]u8{0x31} ** 32, [_]u8{0x41} ** 32, .http1);
    var a: [4096]u8 = undefined;
    var b: [4096]u8 = undefined;
    var plain: [256]u8 = undefined;
    const hello_n = try client.clientHello(&a);
    const flight = try server.push(a[0..hello_n], &b, &plain);
    const back = try client.push(b[0..flight.written], &a, &plain);
    _ = try server.push(a[0..back.written], &b, &plain);
    try std.testing.expect(client.ready and server.ready);
}

test "every record of both flights carries version 0x0303" {
    const id = try quic_tls.loadIdentity(@import("h3_fixture.zig").cert_pem, @import("h3_fixture.zig").key_pem);
    var server = try Session.initServer(&id, [_]u8{0x11} ** 32, [_]u8{0x21} ** 32);
    var client = try Session.initClient([_]u8{0x31} ** 32, [_]u8{0x41} ** 32, .http1);
    var a: [4096]u8 = undefined;
    var b: [4096]u8 = undefined;
    var plain: [256]u8 = undefined;
    const hello_n = try client.clientHello(&a);
    const flight = try server.push(a[0..hello_n], &b, &plain);
    for ([_][]const u8{ a[0..hello_n], b[0..flight.written] }) |bytes| {
        var at: usize = 0;
        while (at < bytes.len) {
            try std.testing.expectEqualSlices(u8, &.{ 0x03, 0x03 }, bytes[at + 1 ..][0..2]);
            at += (try recordLen(bytes[at..])).?;
        }
        try std.testing.expectEqual(bytes.len, at);
    }
}

test "the largest legal record is read whole or in pieces, and one byte more fails" {
    const id = try quic_tls.loadIdentity(@import("h3_fixture.zig").cert_pem, @import("h3_fixture.zig").key_pem);
    const gpa = std.testing.allocator;
    const sent = try gpa.alloc(u8, max_plain);
    defer gpa.free(sent);
    for (sent, 0..) |*byte, i| byte.* = @truncate(i *% 31);
    const wire = try gpa.alloc(u8, max_record);
    defer gpa.free(wire);
    const plain = try gpa.alloc(u8, max_record);
    defer gpa.free(plain);
    var out: [512]u8 = undefined;

    for ([_]usize{ max_record, 1000, 1 }) |piece| {
        var server: Session = undefined;
        var client: Session = undefined;
        try finishedPair(&id, &server, &client);
        defer server.deinit();
        const n = try client.seal(sent, wire);
        var got: usize = 0;
        var at: usize = 0;
        while (at < n) {
            const take = @min(piece, n - at);
            got += (try server.push(wire[at..][0..take], &out, plain[got..])).plain_len;
            at += take;
        }
        try std.testing.expectEqualSlices(u8, sent, plain[0..got]);
    }

    var server: Session = undefined;
    var client: Session = undefined;
    try finishedPair(&id, &server, &client);
    defer server.deinit();
    // The header alone declares more than section 5.2 allows.
    const over = [_]u8{ 23, 0x03, 0x03 } ++ std.mem.toBytes(std.mem.nativeToBig(u16, max_fragment + 1));
    try std.testing.expectError(error.Protocol, server.push(&over, &out, plain));

    // 16385 content bytes in a record whose length is legal.
    try finishedPair(&id, &server, &client);
    const inner = max_plain + 2;
    @memset(wire[5..][0..inner], 'x');
    wire[5 + inner - 1] = 23;
    wire[0..3].* = .{ 23, 0x03, 0x03 };
    std.mem.writeInt(u16, wire[3..5], inner + 16, .big);
    var tag: [16]u8 = undefined;
    encrypt(client.suite, wire[5..][0..inner], &tag, wire[5..][0..inner], wire[0..5], xorNonce(client.write_iv, client.write_seq), client.write_key);
    @memcpy(wire[5 + inner ..][0..16], &tag);
    try std.testing.expectError(error.Protocol, server.push(wire[0 .. 5 + inner + 16], &out, plain));
}

test "ALPN is answered only when the client offers it" {
    const id = try quic_tls.loadIdentity(@import("h3_fixture.zig").cert_pem, @import("h3_fixture.zig").key_pem);
    var client = try Session.initClient([_]u8{0x31} ** 32, [_]u8{0x41} ** 32, .http1);
    var hello: [4096]u8 = undefined;
    const hello_n = try client.clientHello(&hello);
    var out: [4096]u8 = undefined;
    var plain: [256]u8 = undefined;
    var offered = try Session.initServer(&id, [_]u8{0x11} ** 32, [_]u8{0x21} ** 32);
    const with = try offered.push(hello[0..hello_n], &out, &plain);
    try std.testing.expect(offered.alpn_offered);

    // Renumber the ALPN extension to one the server does not know.
    const name = std.mem.find(u8, hello[0..hello_n], "http/1.1").?;
    const kind = std.mem.findLast(u8, hello[0..name], &.{ 0x00, 0x10 }).?;
    hello[kind..][0..2].* = .{ 0xfa, 0xfa };
    var silent = try Session.initServer(&id, [_]u8{0x11} ** 32, [_]u8{0x21} ** 32);
    const without = try silent.push(hello[0..hello_n], &out, &plain);
    try std.testing.expect(!silent.alpn_offered);
    try std.testing.expect(without.written < with.written);
}
