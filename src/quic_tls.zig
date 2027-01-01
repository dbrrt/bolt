const std = @import("std");

const HkdfSha256 = std.crypto.kdf.hkdf.HkdfSha256;
const Aes128Gcm = std.crypto.aead.aes_gcm.Aes128Gcm;
const Aes128 = std.crypto.core.aes.Aes128;
const Aes128Ctx = @TypeOf(Aes128.initEnc([_]u8{0} ** 16));

pub const initial_salt = [_]u8{
    0x38, 0x76, 0x2c, 0xf7, 0xf5, 0x59, 0x34, 0xb3, 0x4d, 0x17,
    0x9a, 0xe6, 0xa4, 0xc8, 0x0c, 0xad, 0xcc, 0xbb, 0x7f, 0x0a,
};

pub const Suite = enum {
    aes_128_gcm,
    chacha20_poly1305,
};

pub const DirectionalKeys = struct {
    secret: [32]u8 = [_]u8{0} ** 32,
    key: [32]u8 = [_]u8{0} ** 32,
    iv: [12]u8 = [_]u8{0} ** 12,
    hp: [32]u8 = [_]u8{0} ** 32,
    suite: Suite = .aes_128_gcm,
    /// The header-protection key schedule for `.aes_128_gcm`, expanded once in `quicKeys`.
    /// Expanding it per packet costs about 58 ns against 2 ns for the block encrypt itself.
    hp_aes: Aes128Ctx = std.mem.zeroes(Aes128Ctx),
};

pub const LevelKeys = struct {
    client: DirectionalKeys = .{},
    server: DirectionalKeys = .{},
    installed: bool = false,
};

pub const Error = error{
    Packet,
    Crypto,
    AuthenticationFailed,
};

pub fn initialSecret(dcid: []const u8) [32]u8 {
    return HkdfSha256.extract(&initial_salt, dcid);
}

pub fn expandLabel(secret: [32]u8, label: []const u8, comptime len: usize) [len]u8 {
    return std.crypto.tls.hkdfExpandLabel(HkdfSha256, secret, label, "", len);
}

pub fn quicKeys(secret: [32]u8, suite: Suite) DirectionalKeys {
    var keys: DirectionalKeys = .{ .secret = secret, .suite = suite };
    keys.iv = expandLabel(secret, "quic iv", 12);
    switch (suite) {
        .aes_128_gcm => {
            keys.key[0..16].* = expandLabel(secret, "quic key", 16);
            keys.hp[0..16].* = expandLabel(secret, "quic hp", 16);
            keys.hp_aes = Aes128.initEnc(keys.hp[0..16].*);
        },
        .chacha20_poly1305 => {
            keys.key = expandLabel(secret, "quic key", 32);
            keys.hp = expandLabel(secret, "quic hp", 32);
        },
    }
    return keys;
}

pub fn initialLevel(dcid: []const u8) LevelKeys {
    const secret = initialSecret(dcid);
    return .{
        .client = quicKeys(expandLabel(secret, "client in", 32), .aes_128_gcm),
        .server = quicKeys(expandLabel(secret, "server in", 32), .aes_128_gcm),
        .installed = true,
    };
}

/// The mask for one packet. Uses the expanded schedule in `keys` when the suite is AES.
pub fn headerMask(keys: *const DirectionalKeys, sample: *const [16]u8) [16]u8 {
    switch (keys.suite) {
        .aes_128_gcm => {
            var out: [16]u8 = undefined;
            keys.hp_aes.encrypt(&out, sample);
            return out;
        },
        .chacha20_poly1305 => return headerProtectionMask(keys.hp[0..32], sample, .chacha20_poly1305),
    }
}

pub fn headerProtectionMask(hp_key: []const u8, sample: *const [16]u8, suite: Suite) [16]u8 {
    switch (suite) {
        .aes_128_gcm => {
            var key: [16]u8 = undefined;
            @memcpy(&key, hp_key[0..16]);
            var ctx = std.crypto.core.aes.Aes128.initEnc(key);
            var out: [16]u8 = undefined;
            ctx.encrypt(&out, sample);
            return out;
        },
        .chacha20_poly1305 => {
            var key: [32]u8 = undefined;
            @memcpy(&key, hp_key[0..32]);
            var counter_bytes: [4]u8 = undefined;
            @memcpy(&counter_bytes, sample[0..4]);
            const counter = std.mem.readInt(u32, &counter_bytes, .little);
            var nonce: [12]u8 = undefined;
            @memcpy(&nonce, sample[4..16]);
            var zeros: [5]u8 = [_]u8{0} ** 5;
            var out: [5]u8 = undefined;
            std.crypto.stream.chacha.ChaCha20IETF.xor(&out, &zeros, counter, key, nonce);
            var mask: [16]u8 = [_]u8{0} ** 16;
            @memcpy(mask[0..5], &out);
            return mask;
        },
    }
}

pub const Opened = struct {
    packet_number: u64,
    payload_len: usize,
    header_len: usize,
};

pub fn openInitial(packet: []u8, initial_dcid: []const u8, from_client: bool, out: []u8) Error!Opened {
    const level = initialLevel(initial_dcid);
    return openLong(packet, if (from_client) level.client else level.server, out);
}

/// Decrypt one long-header packet in place. Plaintext is written to `out`.
pub fn openLong(packet: []u8, keys: DirectionalKeys, out: []u8) Error!Opened {
    if (packet.len < 7 or packet[0] & 0x80 == 0) return error.Packet;
    const pkt_type: u8 = (packet[0] & 0x30) >> 4;
    // Initial (0), 0-RTT (1), and Handshake (2). Retry has no protected payload.
    if (pkt_type > 2) return error.Packet;
    const version = std.mem.readInt(u32, packet[1..5], .big);
    if (version != 0x00000001) return error.Packet;

    var pos: usize = 5;
    if (pos >= packet.len) return error.Packet;
    const dcil: usize = packet[pos];
    pos += 1;
    if (dcil > 20 or pos + dcil >= packet.len) return error.Packet;
    pos += dcil;
    const scil: usize = packet[pos];
    pos += 1;
    if (scil > 20 or pos + scil > packet.len) return error.Packet;
    pos += scil;
    if (pkt_type == 0) {
        const token_len = readVarint(packet, &pos) catch return error.Packet;
        if (pos + token_len > packet.len) return error.Packet;
        pos += @intCast(token_len);
    }
    const length = readVarint(packet, &pos) catch return error.Packet;
    const pn_offset = pos;
    if (pn_offset + 4 + 16 > packet.len) return error.Packet;

    var sample: [16]u8 = undefined;
    @memcpy(&sample, packet[pn_offset + 4 ..][0..16]);
    const mask = headerMask(&keys, &sample);
    packet[0] ^= mask[0] & 0x0f;
    const pn_len: usize = @as(usize, packet[0] & 0x03) + 1;
    if (pn_offset + pn_len > packet.len) return error.Packet;
    var i: usize = 0;
    while (i < pn_len) : (i += 1) packet[pn_offset + i] ^= mask[1 + i];

    var pn: u64 = 0;
    i = 0;
    while (i < pn_len) : (i += 1) pn = (pn << 8) | packet[pn_offset + i];
    if (length < pn_len + 16) return error.Packet;
    const ct_len: usize = @intCast(length - pn_len - 16);
    const header_len = pn_offset + pn_len;
    if (header_len + ct_len + 16 > packet.len) return error.Packet;
    if (out.len < ct_len) return error.Packet;
    aeadOpen(keys, pn, packet[0..header_len], packet[header_len..][0..ct_len], packet[header_len + ct_len ..][0..16], out[0..ct_len]) catch return error.Crypto;
    return .{ .packet_number = pn, .payload_len = ct_len, .header_len = header_len };
}

pub fn sealLong(clear_header: []const u8, pn_offset: usize, payload: []const u8, out: []u8, keys: DirectionalKeys, pn: u64) Error!usize {
    const pn_len = clear_header.len - pn_offset;
    const total = clear_header.len + payload.len + 16;
    if (out.len < total or pn_offset + 4 + 16 > total) return error.Packet;
    @memcpy(out[0..clear_header.len], clear_header);
    var tag: [16]u8 = undefined;
    aeadSeal(keys, pn, clear_header, payload, out[clear_header.len..][0..payload.len], &tag) catch return error.Crypto;
    @memcpy(out[clear_header.len + payload.len ..][0..16], &tag);
    var sample: [16]u8 = undefined;
    @memcpy(&sample, out[pn_offset + 4 ..][0..16]);
    const mask = headerMask(&keys, &sample);
    out[0] ^= mask[0] & 0x0f;
    var i: usize = 0;
    while (i < pn_len) : (i += 1) out[pn_offset + i] ^= mask[1 + i];
    return total;
}

pub fn sealShort(clear_header: []const u8, pn_offset: usize, payload: []const u8, out: []u8, keys: DirectionalKeys, pn: u64) Error!usize {
    const pn_len = clear_header.len - pn_offset;
    const total = clear_header.len + payload.len + 16;
    if (out.len < total or pn_offset + 4 + 16 > total) return error.Packet;
    @memcpy(out[0..clear_header.len], clear_header);
    var tag: [16]u8 = undefined;
    aeadSeal(keys, pn, clear_header, payload, out[clear_header.len..][0..payload.len], &tag) catch return error.Crypto;
    @memcpy(out[clear_header.len + payload.len ..][0..16], &tag);
    var sample: [16]u8 = undefined;
    @memcpy(&sample, out[pn_offset + 4 ..][0..16]);
    const mask = headerMask(&keys, &sample);
    out[0] ^= mask[0] & 0x1f;
    var i: usize = 0;
    while (i < pn_len) : (i += 1) out[pn_offset + i] ^= mask[1 + i];
    return total;
}

pub fn openShort(packet: []u8, dcid_len: usize, keys: DirectionalKeys, out: []u8) Error!Opened {
    return openShortNext(packet, dcid_len, keys, 0, out);
}

/// `next_pn` is one past the highest packet number received. A shortened number is read against it. RFC 9000 appendix A.3.
pub fn openShortNext(packet: []u8, dcid_len: usize, keys: DirectionalKeys, next_pn: u64, out: []u8) Error!Opened {
    if (dcid_len > 20 or packet.len < 1 + dcid_len + 20 or packet[0] & 0xc0 != 0x40) return error.Packet;
    const pn_offset = 1 + dcid_len;
    if (pn_offset + 4 + 16 > packet.len) return error.Packet;
    var sample: [16]u8 = undefined;
    @memcpy(&sample, packet[pn_offset + 4 ..][0..16]);
    const mask = headerMask(&keys, &sample);
    packet[0] ^= mask[0] & 0x1f;
    const pn_len: usize = @as(usize, packet[0] & 0x03) + 1;
    if (pn_offset + pn_len + 16 > packet.len) return error.Packet;
    var i: usize = 0;
    while (i < pn_len) : (i += 1) packet[pn_offset + i] ^= mask[1 + i];
    var pn: u64 = 0;
    i = 0;
    while (i < pn_len) : (i += 1) pn = (pn << 8) | packet[pn_offset + i];
    pn = fullPacketNumber(pn, pn_len, next_pn);
    const header_len = pn_offset + pn_len;
    const ct_len = packet.len - header_len - 16;
    if (out.len < ct_len) return error.Packet;
    aeadOpen(keys, pn, packet[0..header_len], packet[header_len..][0..ct_len], packet[header_len + ct_len ..][0..16], out[0..ct_len]) catch return error.Crypto;
    return .{ .packet_number = pn, .payload_len = ct_len, .header_len = header_len };
}

fn fullPacketNumber(truncated: u64, pn_len: usize, next_pn: u64) u64 {
    const win = @as(u64, 1) << @intCast(8 * pn_len);
    const candidate = (next_pn & ~(win - 1)) | truncated;
    if (candidate + win / 2 <= next_pn) return candidate + win;
    if (candidate > next_pn + win / 2 and candidate >= win) return candidate - win;
    return candidate;
}

test "a shortened packet number is read against the highest one received" {
    // RFC 9000 appendix A.3 gives this example.
    try std.testing.expectEqual(@as(u64, 0xa82f9b32), fullPacketNumber(0x9b32, 2, 0xa82f30eb));
    try std.testing.expectEqual(@as(u64, 300), fullPacketNumber(300 & 0xff, 1, 298));
    try std.testing.expectEqual(@as(u64, 250), fullPacketNumber(250, 1, 260));
    try std.testing.expectEqual(@as(u64, 7), fullPacketNumber(7, 2, 0));
}

fn xorPn(nonce: *[12]u8, pn: u64) void {
    var pn_tmp = pn;
    var n: usize = 12;
    while (n > 0) {
        n -= 1;
        nonce[n] ^= @intCast(pn_tmp & 0xff);
        pn_tmp >>= 8;
    }
}

fn aeadSeal(keys: DirectionalKeys, pn: u64, aad: []const u8, payload: []const u8, cipher: []u8, tag: *[16]u8) !void {
    var nonce = keys.iv;
    xorPn(&nonce, pn);
    switch (keys.suite) {
        .aes_128_gcm => {
            var key: [16]u8 = undefined;
            @memcpy(&key, keys.key[0..16]);
            Aes128Gcm.encrypt(cipher, tag, payload, aad, nonce, key);
        },
        .chacha20_poly1305 => {
            var key: [32]u8 = undefined;
            @memcpy(&key, keys.key[0..32]);
            std.crypto.aead.chacha_poly.ChaCha20Poly1305.encrypt(cipher, tag, payload, aad, nonce, key);
        },
    }
}

fn aeadOpen(keys: DirectionalKeys, pn: u64, aad: []const u8, cipher: []const u8, tag_bytes: []const u8, plain: []u8) !void {
    var nonce = keys.iv;
    xorPn(&nonce, pn);
    var tag: [16]u8 = undefined;
    @memcpy(&tag, tag_bytes);
    switch (keys.suite) {
        .aes_128_gcm => {
            var key: [16]u8 = undefined;
            @memcpy(&key, keys.key[0..16]);
            try Aes128Gcm.decrypt(plain, cipher, tag, aad, nonce, key);
        },
        .chacha20_poly1305 => {
            var key: [32]u8 = undefined;
            @memcpy(&key, keys.key[0..32]);
            try std.crypto.aead.chacha_poly.ChaCha20Poly1305.decrypt(plain, cipher, tag, aad, nonce, key);
        },
    }
}

pub const Identity = struct {
    cert_der: [768]u8 = undefined,
    cert_len: u16 = 0,
    secret: [32]u8 = [_]u8{0} ** 32,
    public_sec1: [65]u8 = [_]u8{0} ** 65,
    /// Derived once in `loadIdentity`. Deriving it per handshake costs one P-256 base multiplication.
    key_pair: Ecdsa.KeyPair = undefined,

    pub fn cert(self: *const Identity) []const u8 {
        return self.cert_der[0..self.cert_len];
    }
};

/// Decode one PEM certificate into `dest`. Empty or non-PEM input is `error.Crypto`.
pub fn certDer(cert_pem: []const u8, dest: []u8) Error!usize {
    if (cert_pem.len == 0) return error.Crypto;
    return decodePem(cert_pem, dest);
}

pub fn loadIdentity(cert_pem: []const u8, key_pem: []const u8) Error!Identity {
    if (cert_pem.len == 0 or key_pem.len == 0) return error.Crypto;
    var id: Identity = .{};
    const cert_len = try decodePem(cert_pem, &id.cert_der);
    if (cert_len == 0 or cert_len > id.cert_der.len) return error.Crypto;
    id.cert_len = @intCast(cert_len);

    var key_der: [512]u8 = undefined;
    const key_len = try decodePem(key_pem, &key_der);
    id.secret = try p256Secret(key_der[0..key_len]);

    const sk = Ecdsa.SecretKey.fromBytes(id.secret) catch return error.Crypto;
    const kp = Ecdsa.KeyPair.fromSecretKey(sk) catch return error.Crypto;
    id.public_sec1 = kp.public_key.toUncompressedSec1();
    id.key_pair = kp;

    const parsed = (std.crypto.Certificate{ .buffer = id.cert(), .index = 0 }).parse() catch return error.Crypto;
    if (parsed.signature_algorithm != .ecdsa_with_SHA256) return error.Crypto;
    const curve = switch (parsed.pub_key_algo) {
        .X9_62_id_ecPublicKey => |named| named,
        else => return error.Crypto,
    };
    if (curve != .X9_62_prime256v1) return error.Crypto;
    const pk = parsed.pubKey();
    if (!std.mem.eql(u8, pk, &id.public_sec1)) return error.Crypto;
    return id;
}

fn decodePem(pem: []const u8, dest: []u8) Error!usize {
    const begin = std.mem.find(u8, pem, "-----BEGIN ") orelse return error.Crypto;
    const nl = std.mem.findScalarPos(u8, pem, begin, '\n') orelse return error.Crypto;
    const end = std.mem.findPos(u8, pem, nl, "-----END ") orelse return error.Crypto;
    const body = pem[nl + 1 .. end];
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    return decoder.decode(dest, body) catch return error.Crypto;
}

fn p256Secret(der: []const u8) Error![32]u8 {
    const Elem = std.crypto.Certificate.der.Element;
    const outer = Elem.parse(der, 0) catch return error.Crypto;
    const first = Elem.parse(der, outer.slice.start) catch return error.Crypto;
    if (first.identifier.tag != .integer or first.slice.end - first.slice.start < 1) return error.Crypto;
    const ver = der[first.slice.start];
    if (ver == 0) {
        const alg = Elem.parse(der, first.slice.end) catch return error.Crypto;
        const oct = Elem.parse(der, alg.slice.end) catch return error.Crypto;
        if (oct.identifier.tag != .octetstring) return error.Crypto;
        return p256Secret(der[oct.slice.start..oct.slice.end]);
    }
    if (ver != 1) return error.Crypto;
    const oct = Elem.parse(der, first.slice.end) catch return error.Crypto;
    if (oct.identifier.tag != .octetstring) return error.Crypto;
    if (oct.slice.end - oct.slice.start != 32) return error.Crypto;
    var secret: [32]u8 = undefined;
    @memcpy(&secret, der[oct.slice.start..oct.slice.end]);
    return secret;
}

fn readVarint(buf: []const u8, pos: *usize) !u64 {
    if (pos.* >= buf.len) return error.Packet;
    const first = buf[pos.*];
    const len: usize = @as(usize, 1) << @intCast(first >> 6);
    if (pos.* + len > buf.len) return error.Packet;
    var value: u64 = first & 0x3f;
    var i: usize = 1;
    while (i < len) : (i += 1) value = (value << 8) | buf[pos.* + i];
    pos.* += len;
    return value;
}

fn expectHex(expected_hex: []const u8, actual: []const u8) !void {
    var decoded: [64]u8 = undefined;
    const want = try std.fmt.hexToBytes(decoded[0 .. expected_hex.len / 2], expected_hex);
    try std.testing.expectEqualSlices(u8, want, actual);
}

test "rfc9001 initial secrets" {
    const dcid = [_]u8{ 0x83, 0x94, 0xc8, 0xf0, 0x3e, 0x51, 0x57, 0x08 };
    const secret = initialSecret(&dcid);
    try expectHex("7db5df06e7a69e432496adedb00851923595221596ae2ae9fb8115c1e9ed0a44", &secret);
    const level = initialLevel(&dcid);
    try expectHex("c00cf151ca5be075ed0ebfb5c80323c42d6b7db67881289af4008f1f6c357aea", &level.client.secret);
    try expectHex("1f369613dd76d5467730efcbe3b1a22d", level.client.key[0..16]);
    try expectHex("fa044b2f42a3fd3b46fb255c", &level.client.iv);
    try expectHex("9f50449e04a0e810283a1e9933adedd2", level.client.hp[0..16]);
    try expectHex("3c199828fd139efd216c155ad844cc81fb82fa8d7446fa7d78be803acdda951b", &level.server.secret);
    try expectHex("cf3a5331653c364c88f0f379b6067e37", level.server.key[0..16]);
    try expectHex("0ac1493ca1905853b0bba03e", &level.server.iv);
    try expectHex("c206b8d9b9f0f37644430b490eeaa314", level.server.hp[0..16]);
}

test "rfc9001 client initial packet" {
    const packet_hex =
        "c000000001088394c8f03e5157080000449e7b9aec34d1b1c98dd7689fb8ec11" ++
        "d242b123dc9bd8bab936b47d92ec356c0bab7df5976d27cd449f63300099f399" ++
        "1c260ec4c60d17b31f8429157bb35a1282a643a8d2262cad67500cadb8e7378c" ++
        "8eb7539ec4d4905fed1bee1fc8aafba17c750e2c7ace01e6005f80fcb7df6212" ++
        "30c83711b39343fa028cea7f7fb5ff89eac2308249a02252155e2347b63d58c5" ++
        "457afd84d05dfffdb20392844ae812154682e9cf012f9021a6f0be17ddd0c208" ++
        "4dce25ff9b06cde535d0f920a2db1bf362c23e596d11a4f5a6cf3948838a3aec" ++
        "4e15daf8500a6ef69ec4e3feb6b1d98e610ac8b7ec3faf6ad760b7bad1db4ba3" ++
        "485e8a94dc250ae3fdb41ed15fb6a8e5eba0fc3dd60bc8e30c5c4287e53805db" ++
        "059ae0648db2f64264ed5e39be2e20d82df566da8dd5998ccabdae053060ae6c" ++
        "7b4378e846d29f37ed7b4ea9ec5d82e7961b7f25a9323851f681d582363aa5f8" ++
        "9937f5a67258bf63ad6f1a0b1d96dbd4faddfcefc5266ba6611722395c906556" ++
        "be52afe3f565636ad1b17d508b73d8743eeb524be22b3dcbc2c7468d54119c74" ++
        "68449a13d8e3b95811a198f3491de3e7fe942b330407abf82a4ed7c1b311663a" ++
        "c69890f4157015853d91e923037c227a33cdd5ec281ca3f79c44546b9d90ca00" ++
        "f064c99e3dd97911d39fe9c5d0b23a229a234cb36186c4819e8b9c5927726632" ++
        "291d6a418211cc2962e20fe47feb3edf330f2c603a9d48c0fcb5699dbfe58964" ++
        "25c5bac4aee82e57a85aaf4e2513e4f05796b07ba2ee47d80506f8d2c25e50fd" ++
        "14de71e6c418559302f939b0e1abd576f279c4b2e0feb85c1f28ff18f58891ff" ++
        "ef132eef2fa09346aee33c28eb130ff28f5b766953334113211996d20011a198" ++
        "e3fc433f9f2541010ae17c1bf202580f6047472fb36857fe843b19f5984009dd" ++
        "c324044e847a4f4a0ab34f719595de37252d6235365e9b84392b061085349d73" ++
        "203a4a13e96f5432ec0fd4a1ee65accdd5e3904df54c1da510b0ff20dcc0c77f" ++
        "cb2c0e0eb605cb0504db87632cf3d8b4dae6e705769d1de354270123cb11450e" ++
        "fc60ac47683d7b8d0f811365565fd98c4c8eb936bcab8d069fc33bd801b03ade" ++
        "a2e1fbc5aa463d08ca19896d2bf59a071b851e6c239052172f296bfb5e724047" ++
        "90a2181014f3b94a4e97d117b438130368cc39dbb2d198065ae3986547926cd2" ++
        "162f40a29f0c3c8745c0f50fba3852e566d44575c29d39a03f0cda721984b6f4" ++
        "40591f355e12d439ff150aab7613499dbd49adabc8676eef023b15b65bfc5ca0" ++
        "6948109f23f350db82123535eb8a7433bdabcb909271a6ecbcb58b936a88cd4e" ++
        "8f2e6ff5800175f113253d8fa9ca8885c2f552e657dc603f252e1a8e308f76f0" ++
        "be79e2fb8f5d5fbbe2e30ecadd220723c8c0aea8078cdfcb3868263ff8f09400" ++
        "54da48781893a7e49ad5aff4af300cd804a6b6279ab3ff3afb64491c85194aab" ++
        "760d58a606654f9f4400e8b38591356fbf6425aca26dc85244259ff2b19c41b9" ++
        "f96f3ca9ec1dde434da7d2d392b905ddf3d1f9af93d1af5950bd493f5aa731b4" ++
        "056df31bd267b6b90a079831aaf579be0a39013137aac6d404f518cfd4684064" ++
        "7e78bfe706ca4cf5e9c5453e9f7cfd2b8b4c8d169a44e55c88d4a9a7f9474241" ++
        "e221af44860018ab0856972e194cd934";
    var packet: [packet_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&packet, packet_hex);
    const dcid = [_]u8{ 0x83, 0x94, 0xc8, 0xf0, 0x3e, 0x51, 0x57, 0x08 };
    var plain: [1200]u8 = undefined;
    const opened = try openInitial(&packet, &dcid, true, &plain);
    try std.testing.expectEqual(@as(u64, 2), opened.packet_number);
    try std.testing.expectEqual(@as(usize, 1162), opened.payload_len);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x06, 0x00, 0x40, 0xf1 }, plain[0..4]);
    const expect_header = [_]u8{
        0xc3, 0x00, 0x00, 0x00, 0x01, 0x08, 0x83, 0x94, 0xc8, 0xf0, 0x3e, 0x51,
        0x57, 0x08, 0x00, 0x00, 0x44, 0x9e, 0x00, 0x00, 0x00, 0x02,
    };
    try std.testing.expectEqualSlices(u8, &expect_header, packet[0..opened.header_len]);
}

const Sha256 = std.crypto.hash.sha2.Sha256;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;

pub const max_alpn = 4;
pub const max_alpn_len = 16;

pub const Handshake = struct {
    server: bool = false,
    identity: ?*const Identity = null,
    suite: Suite = .aes_128_gcm,
    x_secret: [32]u8 = [_]u8{0} ** 32,
    x_public: [32]u8 = [_]u8{0} ** 32,
    peer_x: [32]u8 = [_]u8{0} ** 32,
    shared: [32]u8 = [_]u8{0} ** 32,
    local_cid: [8]u8 = [_]u8{0} ** 8,
    peer_cid: [8]u8 = [_]u8{0} ** 8,
    original_dcid: [8]u8 = [_]u8{0} ** 8,
    random: [32]u8 = [_]u8{0} ** 32,
    /// Running hash of every handshake message so far. `transcriptHash` finishes a copy, so each
    /// use costs one block, not a pass over the whole transcript.
    transcript: Sha256 = Sha256.init(.{}),
    initial_send: [1024]u8 = undefined,
    initial_send_len: usize = 0,
    handshake_send: [2048]u8 = undefined,
    handshake_send_len: usize = 0,
    initial_recv: [1024]u8 = undefined,
    initial_recv_len: usize = 0,
    initial_read: usize = 0,
    hs_recv: [2048]u8 = undefined,
    hs_recv_len: usize = 0,
    hs_read: usize = 0,
    client_hs_secret: [32]u8 = [_]u8{0} ** 32,
    server_hs_secret: [32]u8 = [_]u8{0} ** 32,
    client_app_secret: [32]u8 = [_]u8{0} ** 32,
    server_app_secret: [32]u8 = [_]u8{0} ** 32,
    hs_keys_ready: bool = false,
    app_keys_ready: bool = false,
    done: bool = false,
    got_ch: bool = false,
    got_sh: bool = false,
    cert_pub: [65]u8 = [_]u8{0} ** 65,
    /// Offered cipher suites. AES-128-GCM is preferred when both are present.
    client_suites: [2]u16 = .{ 0x1301, 0x1303 },
    /// Protocols this endpoint will select, in the order it offers them. Empty means `h3` only.
    alpn_name: [max_alpn][max_alpn_len]u8 = [_][max_alpn_len]u8{[_]u8{0} ** max_alpn_len} ** max_alpn,
    alpn_nlen: [max_alpn]u8 = [_]u8{0} ** max_alpn,
    alpn_count: u8 = 0,
    /// The protocol both peers settled on. Empty until the ClientHello or EncryptedExtensions is read.
    chosen: [max_alpn_len]u8 = [_]u8{0} ** max_alpn_len,
    chosen_len: u8 = 0,
    /// Client only. Check the server certificate's own signature. This client has no trust anchor, so
    /// the check only confirms the certificate is well formed; CertificateVerify still proves the server
    /// holds the key. It costs one P-256 verification (about 0.7 ms), which a load generator can skip.
    verify_cert_signature: bool = true,
    /// When set, the server certificate DER must match these bytes.
    expect_der: []const u8 = "",
    /// Credit this side offers: the whole connection, and each request stream it opens.
    max_data: u64 = 1_048_576,
    max_stream: u64 = 1_048_576,
    /// Credit the peer offered. A missing parameter means zero.
    peer_max_data: u64 = 0,
    peer_max_stream: u64 = 0,
    peer_max_uni: u64 = 0,

    pub fn initClient(seed: [32]u8, random_bytes: [32]u8, local_cid: [8]u8, original_dcid: [8]u8) Error!Handshake {
        const kp = std.crypto.dh.X25519.KeyPair.generateDeterministic(seed) catch return error.Crypto;
        return .{
            .server = false,
            .x_secret = kp.secret_key,
            .x_public = kp.public_key,
            .random = random_bytes,
            .local_cid = local_cid,
            .original_dcid = original_dcid,
        };
    }

    pub fn initServer(identity: *const Identity, seed: [32]u8, random_bytes: [32]u8, local_cid: [8]u8) Error!Handshake {
        const kp = std.crypto.dh.X25519.KeyPair.generateDeterministic(seed) catch return error.Crypto;
        return .{
            .server = true,
            .identity = identity,
            .x_secret = kp.secret_key,
            .x_public = kp.public_key,
            .random = random_bytes,
            .local_cid = local_cid,
        };
    }

    /// Replace the offered protocols. The peer's list is walked in order and the first name in both sets wins.
    pub fn setAlpn(self: *Handshake, names: []const []const u8) Error!void {
        if (names.len == 0 or names.len > max_alpn) return error.Crypto;
        for (names, 0..) |name, i| {
            if (name.len == 0 or name.len > max_alpn_len) return error.Crypto;
            @memcpy(self.alpn_name[i][0..name.len], name);
            self.alpn_nlen[i] = @intCast(name.len);
        }
        self.alpn_count = @intCast(names.len);
    }

    pub fn chosenAlpn(self: *const Handshake) []const u8 {
        return self.chosen[0..self.chosen_len];
    }

    fn ensureAlpn(self: *Handshake) void {
        if (self.alpn_count != 0) return;
        self.alpn_count = 1;
        self.alpn_nlen[0] = 2;
        self.alpn_name[0][0] = 'h';
        self.alpn_name[0][1] = '3';
    }

    fn writeOfferedAlpn(self: *Handshake, dst: []u8) usize {
        self.ensureAlpn();
        var names: usize = 0;
        var i: u8 = 0;
        while (i < self.alpn_count) : (i += 1) names += 1 + self.alpn_nlen[i];
        std.mem.writeInt(u16, dst[0..2], @intCast(names), .big);
        var p: usize = 2;
        i = 0;
        while (i < self.alpn_count) : (i += 1) {
            const n = self.alpn_nlen[i];
            dst[p] = n;
            p += 1;
            @memcpy(dst[p..][0..n], self.alpn_name[i][0..n]);
            p += n;
        }
        return p;
    }

    /// `ext` is the ALPN extension body. The first peer name this endpoint also offers is selected.
    fn selectAlpn(self: *Handshake, ext: []const u8) bool {
        self.ensureAlpn();
        if (ext.len < 2) return false;
        const list_len = readU16(ext[0..2]);
        if (list_len + 2 != ext.len) return false;
        var p: usize = 2;
        while (p < ext.len) {
            if (p >= ext.len) return false;
            const n = ext[p];
            p += 1;
            if (n == 0 or p + n > ext.len) return false;
            const name = ext[p..][0..n];
            p += n;
            var i: u8 = 0;
            while (i < self.alpn_count) : (i += 1) {
                if (self.alpn_nlen[i] == n and std.mem.eql(u8, self.alpn_name[i][0..n], name)) {
                    @memcpy(self.chosen[0..n], name);
                    self.chosen_len = n;
                    return true;
                }
            }
        }
        return false;
    }

    pub fn writeClientHello(self: *Handshake) Error!void {
        if (self.server) return error.Crypto;
        return self.writeClientHelloOnce();
    }

    fn writeClientHelloOnce(self: *Handshake) Error!void {
        var params: [128]u8 = undefined;
        var pc = Cursor.init(&params);
        try writeParams(&pc, false, &self.original_dcid, &self.local_cid, self.max_data, self.max_stream);
        var b = Cursor.init(&self.initial_send);
        const at = try b.startMsg(1);
        try b.putU16(0x0303);
        try b.bytes(&self.random);
        try b.putU8(0);
        try b.putU16(4);
        try b.putU16(self.client_suites[0]);
        try b.putU16(self.client_suites[1]);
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
        var alpn_buf: [80]u8 = undefined;
        const alpn_n = self.writeOfferedAlpn(&alpn_buf);
        try putExt(&b, 0x0010, alpn_buf[0..alpn_n]);
        try putExt(&b, 0x0039, pc.written());
        b.patch16(ext_at);
        try b.endMsg(at);
        self.initial_send_len = b.n;
        self.append(b.written());
    }

    pub fn acceptInitial(self: *Handshake, data: []const u8) Error!void {
        if (self.initial_recv_len + data.len > self.initial_recv.len) return error.Crypto;
        @memcpy(self.initial_recv[self.initial_recv_len..][0..data.len], data);
        self.initial_recv_len += data.len;
        try self.pump(false);
    }

    /// Drop handshake secrets after authentication fails so application keys cannot be used.
    pub fn abandon(self: *Handshake) void {
        self.done = false;
        self.app_keys_ready = false;
        self.hs_keys_ready = false;
        @memset(&self.client_hs_secret, 0);
        @memset(&self.server_hs_secret, 0);
        @memset(&self.client_app_secret, 0);
        @memset(&self.server_app_secret, 0);
    }

    pub fn acceptHandshake(self: *Handshake, data: []const u8) Error!void {
        if (self.hs_recv_len + data.len > self.hs_recv.len) return error.Crypto;
        @memcpy(self.hs_recv[self.hs_recv_len..][0..data.len], data);
        self.hs_recv_len += data.len;
        try self.pump(true);
    }

    fn pump(self: *Handshake, handshake_level: bool) Error!void {
        const buf = if (handshake_level) self.hs_recv[0..self.hs_recv_len] else self.initial_recv[0..self.initial_recv_len];
        const read: *usize = if (handshake_level) &self.hs_read else &self.initial_read;
        while (read.* + 4 <= buf.len) {
            const len: usize = readU24(buf[read.* + 1 ..][0..3]);
            if (read.* + 4 + len > buf.len) break;
            const msg = buf[read.* .. read.* + 4 + len];
            try self.onMsg(msg);
            read.* += msg.len;
        }
    }

    fn onMsg(self: *Handshake, msg: []const u8) Error!void {
        switch (msg[0]) {
            1 => try self.onClientHello(msg),
            2 => try self.onServerHello(msg),
            8 => try self.onExtensions(msg),
            11 => try self.onCertificate(msg),
            15 => try self.onCertVerify(msg),
            20 => try self.onFinished(msg),
            else => return error.Crypto,
        }
    }

    fn onClientHello(self: *Handshake, msg: []const u8) Error!void {
        if (!self.server or self.got_ch) return error.Crypto;
        const body = msg[4..];
        var p: usize = 0;
        if (body.len < 35) return error.Crypto;
        p += 2;
        p += 32;
        const sid_len = body[p];
        p += 1;
        if (p + sid_len > body.len) return error.Crypto;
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
        const share = findExt(exts, 0x0033) orelse return error.Crypto;
        const alpn = findExt(exts, 0x0010) orelse return error.Crypto;
        const tp = findExt(exts, 0x0039) orelse return error.Crypto;
        if (!self.selectAlpn(alpn)) return error.Crypto;
        try self.takeX25519Share(share, true);
        try self.checkParams(tp, false);
        self.append(msg);
        self.got_ch = true;
        self.shared = std.crypto.dh.X25519.scalarmult(self.x_secret, self.peer_x) catch return error.Crypto;
        try self.writeServerHello();
        try self.writeServerFlight();
    }

    fn writeServerHello(self: *Handshake) Error!void {
        var b = Cursor.init(&self.initial_send);
        const at = try b.startMsg(2);
        try b.putU16(0x0303);
        try b.bytes(&self.random);
        try b.putU8(0);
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
        self.initial_send_len = b.n;
        self.append(b.written());
        const th = self.transcriptHash();
        const hs = handshakeSecret(self.shared);
        self.client_hs_secret = expandLabelCtx(hs, "c hs traffic", th);
        self.server_hs_secret = expandLabelCtx(hs, "s hs traffic", th);
        self.hs_keys_ready = true;
    }

    fn writeServerFlight(self: *Handshake) Error!void {
        const id = self.identity orelse return error.Crypto;
        var b = Cursor.init(&self.handshake_send);
        {
            var params: [160]u8 = undefined;
            var pc = Cursor.init(&params);
            try writeParams(&pc, true, &self.original_dcid, &self.local_cid, self.max_data, self.max_stream);
            const at = try b.startMsg(8);
            const ext_at = b.n;
            try b.putU16(0);
            var alpn_buf: [32]u8 = undefined;
            const alpn_n = writeOneAlpn(&alpn_buf, self.chosenAlpn());
            try putExt(&b, 0x0010, alpn_buf[0..alpn_n]);
            try putExt(&b, 0x0039, pc.written());
            b.patch16(ext_at);
            try b.endMsg(at);
        }
        self.append(b.d[0..b.n]);
        const ee_end = b.n;
        {
            const at = try b.startMsg(11);
            try b.putU8(0);
            const list_at = b.n;
            try b.putU24(0);
            try b.putU24(@intCast(id.cert_len));
            try b.bytes(id.cert());
            try b.putU16(0);
            const list_len: u24 = @intCast(b.n - list_at - 3);
            std.mem.writeInt(u24, b.d[list_at..][0..3], list_len, .big);
            try b.endMsg(at);
        }
        self.append(b.d[ee_end..b.n]);
        const cert_end = b.n;
        const th = self.transcriptHash();
        var signed_buf: [160]u8 = undefined;
        const signed = certVerifyMessage(&signed_buf, th);
        const sig = id.key_pair.sign(signed, null) catch return error.Crypto;
        var der_buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
        const der = sig.toDer(&der_buf);
        {
            const at = try b.startMsg(15);
            try b.putU16(0x0403);
            try b.putU16(@intCast(der.len));
            try b.bytes(der);
            try b.endMsg(at);
        }
        self.append(b.d[cert_end..b.n]);
        const cv_end = b.n;
        const verify = self.finishedMac(self.server_hs_secret);
        {
            const at = try b.startMsg(20);
            try b.bytes(&verify);
            try b.endMsg(at);
        }
        self.append(b.d[cv_end..b.n]);
        self.handshake_send_len = b.n;
        self.deriveApp();
    }

    fn onServerHello(self: *Handshake, msg: []const u8) Error!void {
        if (self.server or self.got_sh) return error.Crypto;
        const body = msg[4..];
        var p: usize = 34;
        if (body.len < 40) return error.Crypto;
        const sid_len = body[p];
        p += 1 + sid_len;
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
        try self.takeX25519Share(share, false);
        self.append(msg);
        self.got_sh = true;
        self.shared = std.crypto.dh.X25519.scalarmult(self.x_secret, self.peer_x) catch return error.Crypto;
        const th = self.transcriptHash();
        const hs = handshakeSecret(self.shared);
        self.client_hs_secret = expandLabelCtx(hs, "c hs traffic", th);
        self.server_hs_secret = expandLabelCtx(hs, "s hs traffic", th);
        self.hs_keys_ready = true;
    }

    fn onExtensions(self: *Handshake, msg: []const u8) Error!void {
        if (self.server) return error.Crypto;
        self.append(msg);
        const body = msg[4..];
        if (body.len < 2) return error.Crypto;
        const ext_len = readU16(body[0..2]);
        if (ext_len + 2 != body.len) return error.Crypto;
        const exts = body[2..];
        const alpn = findExt(exts, 0x0010) orelse return error.Crypto;
        const tp = findExt(exts, 0x0039) orelse return error.Crypto;
        if (!self.selectAlpn(alpn)) return error.Crypto;
        try self.checkParams(tp, true);
    }

    fn onCertificate(self: *Handshake, msg: []const u8) Error!void {
        if (self.server) return error.Crypto;
        self.append(msg);
        const body = msg[4..];
        if (body.len < 1) return error.Crypto;
        const ctx_len = body[0];
        var p: usize = 1 + ctx_len;
        if (p + 3 > body.len) return error.Crypto;
        p += 3;
        if (p + 3 > body.len) return error.Crypto;
        const cert_len = readU24(body[p..][0..3]);
        p += 3;
        if (p + cert_len > body.len) return error.Crypto;
        const der = body[p .. p + cert_len];
        if (self.expect_der.len > 0 and !std.mem.eql(u8, der, self.expect_der)) return error.Crypto;
        const parsed = (std.crypto.Certificate{ .buffer = der, .index = 0 }).parse() catch return error.Crypto;
        if (parsed.signature_algorithm != .ecdsa_with_SHA256) return error.Crypto;
        const pk = parsed.pubKey();
        if (pk.len != 65) return error.Crypto;
        @memcpy(&self.cert_pub, pk);
        if (!self.verify_cert_signature) return;
        const sig = Ecdsa.Signature.fromDer(parsed.signature()) catch return error.Crypto;
        const public_key = Ecdsa.PublicKey.fromSec1(pk) catch return error.Crypto;
        sig.verify(parsed.message(), public_key) catch return error.Crypto;
    }

    fn onCertVerify(self: *Handshake, msg: []const u8) Error!void {
        if (self.server) return error.Crypto;
        const body = msg[4..];
        if (body.len < 4) return error.Crypto;
        if (readU16(body[0..2]) != 0x0403) return error.Crypto;
        const sig_len = readU16(body[2..4]);
        if (4 + sig_len != body.len) return error.Crypto;
        var signed_buf: [160]u8 = undefined;
        const signed = certVerifyMessage(&signed_buf, self.transcriptHash());
        const sig = Ecdsa.Signature.fromDer(body[4 .. 4 + sig_len]) catch return error.Crypto;
        const public_key = Ecdsa.PublicKey.fromSec1(&self.cert_pub) catch return error.Crypto;
        sig.verify(signed, public_key) catch return error.Crypto;
        self.append(msg);
    }

    fn onFinished(self: *Handshake, msg: []const u8) Error!void {
        const body = msg[4..];
        if (body.len != 32) return error.Crypto;
        if (self.server) {
            const expect = self.finishedMac(self.client_hs_secret);
            if (!std.crypto.timing_safe.eql([32]u8, expect, body[0..32].*)) return error.Crypto;
            self.append(msg);
            self.done = true;
            return;
        }
        const expect = self.finishedMac(self.server_hs_secret);
        if (!std.crypto.timing_safe.eql([32]u8, expect, body[0..32].*)) return error.Crypto;
        self.append(msg);
        self.deriveApp();
        const verify = self.finishedMac(self.client_hs_secret);
        var b = Cursor.init(self.handshake_send[self.handshake_send_len..]);
        const at = try b.startMsg(20);
        try b.bytes(&verify);
        try b.endMsg(at);
        self.append(b.written());
        self.handshake_send_len += b.n;
        self.done = true;
    }

    fn deriveApp(self: *Handshake) void {
        const zeros = [_]u8{0} ** 32;
        var empty: [32]u8 = undefined;
        Sha256.hash(&.{}, &empty, .{});
        const derived = expandLabelCtx(handshakeSecret(self.shared), "derived", empty);
        const master = HkdfSha256.extract(&derived, &zeros);
        const th = self.transcriptHash();
        self.client_app_secret = expandLabelCtx(master, "c ap traffic", th);
        self.server_app_secret = expandLabelCtx(master, "s ap traffic", th);
        self.app_keys_ready = true;
    }

    fn finishedMac(self: *const Handshake, traffic: [32]u8) [32]u8 {
        const key = expandLabel(traffic, "finished", 32);
        const th = self.transcriptHash();
        var mac: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, &th, &key);
        return mac;
    }

    fn transcriptHash(self: *const Handshake) [32]u8 {
        var running = self.transcript;
        var out: [32]u8 = undefined;
        running.final(&out);
        return out;
    }

    fn append(self: *Handshake, msg: []const u8) void {
        self.transcript.update(msg);
    }

    fn takeX25519Share(self: *Handshake, data: []const u8, list: bool) Error!void {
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

    fn checkParams(self: *Handshake, data: []const u8, from_server: bool) Error!void {
        var saw_scid = false;
        var saw_odcid = false;
        var p: usize = 0;
        while (p < data.len) {
            var pos = p;
            const id = readVarint(data, &pos) catch return error.Crypto;
            const len = readVarint(data, &pos) catch return error.Crypto;
            if (pos + len > data.len) return error.Crypto;
            const val = data[pos .. pos + @as(usize, @intCast(len))];
            p = pos + @as(usize, @intCast(len));
            if (id == 0x0f) {
                if (val.len != 8 or !std.mem.eql(u8, val, &self.peer_cid)) return error.Crypto;
                saw_scid = true;
            } else if (id == 0x00 and from_server) {
                if (val.len != 8 or !std.mem.eql(u8, val, &self.original_dcid)) return error.Crypto;
                saw_odcid = true;
            } else switch (id) {
                // Credit for the streams this side sends on: its own requests, or responses to the peer's.
                0x04 => self.peer_max_data = try paramValue(val),
                0x05 => if (!from_server) {
                    self.peer_max_stream = try paramValue(val);
                },
                0x06 => if (from_server) {
                    self.peer_max_stream = try paramValue(val);
                },
                0x07 => self.peer_max_uni = try paramValue(val),
                else => {},
            }
        }
        if (!saw_scid) return error.Crypto;
        if (from_server and !saw_odcid) return error.Crypto;
    }
};

fn paramValue(val: []const u8) Error!u64 {
    var pos: usize = 0;
    const v = readVarint(val, &pos) catch return error.Crypto;
    if (pos != val.len) return error.Crypto;
    return v;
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

fn certVerifyMessage(buf: []u8, transcript_hash: [32]u8) []const u8 {
    const ctx = "TLS 1.3, server CertificateVerify";
    @memset(buf[0..64], 0x20);
    @memcpy(buf[64..][0..ctx.len], ctx);
    buf[64 + ctx.len] = 0;
    @memcpy(buf[64 + ctx.len + 1 ..][0..32], &transcript_hash);
    return buf[0 .. 64 + ctx.len + 1 + 32];
}

fn writeParams(b: *Cursor, from_server: bool, original_dcid: *const [8]u8, local_cid: *const [8]u8, max_data: u64, max_stream: u64) Error!void {
    if (from_server) try putParam(b, 0x00, original_dcid);
    try putParamVar(b, 0x01, 60_000);
    try putParamVar(b, 0x04, max_data);
    try putParamVar(b, 0x05, max_stream);
    try putParamVar(b, 0x06, 1_048_576);
    try putParamVar(b, 0x07, 4_096);
    try putParamVar(b, 0x08, 128);
    try putParamVar(b, 0x09, 8);
    try putParam(b, 0x0c, &.{});
    try putParamVar(b, 0x0e, 2);
    try putParam(b, 0x0f, local_cid);
}

fn putParam(b: *Cursor, id: u64, val: []const u8) Error!void {
    try b.varint(id);
    try b.varint(val.len);
    try b.bytes(val);
}

fn putParamVar(b: *Cursor, id: u64, value: u64) Error!void {
    var tmp: [8]u8 = undefined;
    const n = writeVarintRaw(&tmp, value);
    try putParam(b, id, tmp[0..n]);
}

fn putExt(b: *Cursor, kind: u16, data: []const u8) Error!void {
    try b.putU16(kind);
    try b.putU16(@intCast(data.len));
    try b.bytes(data);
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

fn writeOneAlpn(dst: []u8, name: []const u8) usize {
    const list: u16 = @intCast(1 + name.len);
    std.mem.writeInt(u16, dst[0..2], list, .big);
    dst[2] = @intCast(name.len);
    @memcpy(dst[3..][0..name.len], name);
    return 3 + name.len;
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
        if (self.n + v.len > self.d.len) return error.Crypto;
        @memcpy(self.d[self.n..][0..v.len], v);
        self.n += v.len;
    }

    fn putU8(self: *Cursor, v: u8) Error!void {
        if (self.n + 1 > self.d.len) return error.Crypto;
        self.d[self.n] = v;
        self.n += 1;
    }

    fn putU16(self: *Cursor, v: u16) Error!void {
        if (self.n + 2 > self.d.len) return error.Crypto;
        std.mem.writeInt(u16, self.d[self.n..][0..2], v, .big);
        self.n += 2;
    }

    fn putU24(self: *Cursor, v: u24) Error!void {
        if (self.n + 3 > self.d.len) return error.Crypto;
        std.mem.writeInt(u24, self.d[self.n..][0..3], v, .big);
        self.n += 3;
    }

    fn varint(self: *Cursor, v: u64) Error!void {
        if (self.n + 8 > self.d.len) return error.Crypto;
        self.n += writeVarintRaw(self.d[self.n..], v);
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

    fn reserve(self: *Cursor, n: usize) Error!usize {
        if (self.n + n > self.d.len) return error.Crypto;
        const at = self.n;
        self.n += n;
        return at;
    }
};

fn writeVarintRaw(dst: []u8, value: u64) usize {
    if (value <= 63) {
        dst[0] = @intCast(value);
        return 1;
    }
    if (value <= 16383) {
        dst[0] = @intCast(0x40 | (value >> 8));
        dst[1] = @intCast(value & 0xff);
        return 2;
    }
    std.mem.writeInt(u32, dst[0..4], @intCast(value), .big);
    dst[0] |= 0x80;
    return 4;
}

test "p256 fixture matches its private key" {
    const cert_pem = @import("h3_fixture.zig").cert_pem;
    const key_pem = @import("h3_fixture.zig").key_pem;
    const id = try loadIdentity(cert_pem, key_pem);
    try std.testing.expect(id.cert_len > 64);
    try std.testing.expectEqual(@as(u8, 0x04), id.public_sec1[0]);
    try std.testing.expectError(error.Crypto, loadIdentity("", key_pem));
    try std.testing.expectError(error.Crypto, loadIdentity(cert_pem, "not-a-key"));
    const mismatch_key =
        \\-----BEGIN PRIVATE KEY-----
        \\MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgZ7OLWCPQHmj/5PrC
        \\/X+JpCBnXwKMPh2B6A+BpzpdHDGhRANCAARVo4EpE7FcZR1WZ5Pd8i+95HubAZI8
        \\bGSysWQOHtw3qdR0IlPBjfDuUYzhAHqrYzXd1v+/zSeKa8xsePOVl613
        \\-----END PRIVATE KEY-----
    ;
    const p384_key =
        \\-----BEGIN PRIVATE KEY-----
        \\MIG2AgEAMBAGByqGSM49AgEGBSuBBAAiBIGeMIGbAgEBBDBgKi0uQc/6FodOHu6G
        \\xcPOmh8duu5f5mEtx78AGPhZfKPRXD17Zq75Cx5LOLUpMz+hZANiAAR0FMnmrBRu
        \\1kTV/MOn4jufM7j7SN3GiRMfPdJFQs6Wa4JO6LxiqiNTWiD1Pop58rynHaEBYbkz
        \\I4mJ2g+8k8Uasu6SMcQG8Uib3aLlmSd/cg6vRrGuvlRbEOkccPp9z0Y=
        \\-----END PRIVATE KEY-----
    ;
    try std.testing.expectError(error.Crypto, loadIdentity(cert_pem, mismatch_key));
    try std.testing.expectError(error.Crypto, loadIdentity(cert_pem, p384_key));
}

test "tls handshake secrets agree" {
    const cert_pem = @import("h3_fixture.zig").cert_pem;
    const key_pem = @import("h3_fixture.zig").key_pem;
    const id = try loadIdentity(cert_pem, key_pem);
    const local = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const original = [_]u8{ 8, 7, 6, 5, 4, 3, 2, 1 };
    const server_cid = [_]u8{ 9, 9, 9, 9, 9, 9, 9, 9 };
    var client = try Handshake.initClient(
        [_]u8{0x11} ** 32,
        [_]u8{0x21} ** 32,
        local,
        original,
    );
    var server = try Handshake.initServer(&id, [_]u8{0x22} ** 32, [_]u8{0x31} ** 32, server_cid);
    server.peer_cid = local;
    server.original_dcid = original;
    client.peer_cid = server_cid;
    try client.writeClientHello();
    try server.acceptInitial(client.initial_send[0..client.initial_send_len]);
    try client.acceptInitial(server.initial_send[0..server.initial_send_len]);
    try client.acceptHandshake(server.handshake_send[0..server.handshake_send_len]);
    try server.acceptHandshake(client.handshake_send[0..client.handshake_send_len]);
    try std.testing.expect(client.done);
    try std.testing.expect(server.done);
    try std.testing.expect(client.app_keys_ready);
    try std.testing.expectEqual(Suite.aes_128_gcm, server.suite);
    try std.testing.expectEqualSlices(u8, &client.client_app_secret, &server.client_app_secret);
    try std.testing.expectEqualSlices(u8, &client.server_app_secret, &server.server_app_secret);
    try std.testing.expectEqualSlices(u8, &client.client_hs_secret, &server.client_hs_secret);
}

test "server accepts ChaCha20-Poly1305 when AES-128-GCM is not offered" {
    const cert_pem = @import("h3_fixture.zig").cert_pem;
    const key_pem = @import("h3_fixture.zig").key_pem;
    const id = try loadIdentity(cert_pem, key_pem);
    const local = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const original = [_]u8{ 8, 7, 6, 5, 4, 3, 2, 1 };
    const server_cid = [_]u8{ 9, 9, 9, 9, 9, 9, 9, 9 };
    var client = try Handshake.initClient([_]u8{0x11} ** 32, [_]u8{0x21} ** 32, local, original);
    client.client_suites = .{ 0x1303, 0x1303 };
    var server = try Handshake.initServer(&id, [_]u8{0x22} ** 32, [_]u8{0x31} ** 32, server_cid);
    server.peer_cid = local;
    server.original_dcid = original;
    client.peer_cid = server_cid;
    try client.writeClientHello();
    try server.acceptInitial(client.initial_send[0..client.initial_send_len]);
    try client.acceptInitial(server.initial_send[0..server.initial_send_len]);
    try client.acceptHandshake(server.handshake_send[0..server.handshake_send_len]);
    try server.acceptHandshake(client.handshake_send[0..client.handshake_send_len]);
    try std.testing.expect(server.done);
    try std.testing.expectEqual(Suite.chacha20_poly1305, server.suite);
    try std.testing.expectEqual(Suite.chacha20_poly1305, client.suite);
    try std.testing.expectEqualSlices(u8, &client.client_app_secret, &server.client_app_secret);
}

test "server selects moqt-23 when that is the only protocol the client offers" {
    const cert_pem = @import("h3_fixture.zig").cert_pem;
    const key_pem = @import("h3_fixture.zig").key_pem;
    const id = try loadIdentity(cert_pem, key_pem);
    const local = [_]u8{0x41} ** 8;
    const original = [_]u8{0x51} ** 8;
    var client = try Handshake.initClient([_]u8{0x61} ** 32, [_]u8{0x71} ** 32, local, original);
    client.peer_cid = [_]u8{0x42} ** 8;
    try client.setAlpn(&.{"moqt-23"});
    try client.writeClientHello();
    var server = try Handshake.initServer(&id, [_]u8{0x62} ** 32, [_]u8{0x72} ** 32, [_]u8{0x42} ** 8);
    server.peer_cid = local;
    server.original_dcid = original;
    try server.setAlpn(&.{ "h3", "moqt-23" });
    try server.acceptInitial(client.initial_send[0..client.initial_send_len]);
    try std.testing.expectEqualStrings("moqt-23", server.chosenAlpn());
    try std.testing.expect(std.mem.find(u8, server.handshake_send[0..server.handshake_send_len], "moqt-23") != null);
    try client.acceptInitial(server.initial_send[0..server.initial_send_len]);
    try client.acceptHandshake(server.handshake_send[0..server.handshake_send_len]);
    try std.testing.expectEqualStrings("moqt-23", client.chosenAlpn());
}

test "server rejects a non-h3 ALPN, an unknown suite, and a non-X25519 share" {
    const cert_pem = @import("h3_fixture.zig").cert_pem;
    const key_pem = @import("h3_fixture.zig").key_pem;
    const id = try loadIdentity(cert_pem, key_pem);
    const local = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const original = [_]u8{ 8, 7, 6, 5, 4, 3, 2, 1 };
    const server_cid = [_]u8{ 9, 9, 9, 9, 9, 9, 9, 9 };

    var alpn_client = try Handshake.initClient([_]u8{0x11} ** 32, [_]u8{0x21} ** 32, local, original);
    var alpn_server = try Handshake.initServer(&id, [_]u8{0x22} ** 32, [_]u8{0x31} ** 32, server_cid);
    alpn_server.peer_cid = local;
    alpn_server.original_dcid = original;
    try alpn_client.writeClientHello();
    const alpn_at = std.mem.find(u8, alpn_client.initial_send[0..alpn_client.initial_send_len], "h3") orelse return error.Crypto;
    alpn_client.initial_send[alpn_at + 1] = '2';
    try std.testing.expectError(error.Crypto, alpn_server.acceptInitial(alpn_client.initial_send[0..alpn_client.initial_send_len]));

    var suite_client = try Handshake.initClient([_]u8{0x11} ** 32, [_]u8{0x21} ** 32, local, original);
    var suite_server = try Handshake.initServer(&id, [_]u8{0x22} ** 32, [_]u8{0x31} ** 32, server_cid);
    suite_server.peer_cid = local;
    suite_server.original_dcid = original;
    try suite_client.writeClientHello();
    const suites = std.mem.find(u8, suite_client.initial_send[0..suite_client.initial_send_len], &[_]u8{ 0x13, 0x01, 0x13, 0x03 }) orelse return error.Crypto;
    suite_client.initial_send[suites] = 0x13;
    suite_client.initial_send[suites + 1] = 0x02;
    suite_client.initial_send[suites + 2] = 0x13;
    suite_client.initial_send[suites + 3] = 0x02;
    try std.testing.expectError(error.Crypto, suite_server.acceptInitial(suite_client.initial_send[0..suite_client.initial_send_len]));

    var share_client = try Handshake.initClient([_]u8{0x11} ** 32, [_]u8{0x21} ** 32, local, original);
    var share_server = try Handshake.initServer(&id, [_]u8{0x22} ** 32, [_]u8{0x31} ** 32, server_cid);
    share_server.peer_cid = local;
    share_server.original_dcid = original;
    try share_client.writeClientHello();
    const share = std.mem.find(u8, share_client.initial_send[0..share_client.initial_send_len], &[_]u8{ 0x00, 0x1d, 0x00, 0x20 }) orelse return error.Crypto;
    share_client.initial_send[share + 1] = 0x17;
    try std.testing.expectError(error.Crypto, share_server.acceptInitial(share_client.initial_send[0..share_client.initial_send_len]));
}
