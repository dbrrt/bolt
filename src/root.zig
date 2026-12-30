const std = @import("std");

pub const parse = @import("parse.zig");
pub const response = @import("response.zig");
pub const conn = @import("conn.zig");
pub const server = @import("server.zig");
pub const io_poll = @import("io_poll.zig");
pub const io_macos = @import("io_macos.zig");
pub const io_linux = @import("io_linux.zig");
pub const loadgen = @import("loadgen.zig");
pub const h2load = @import("h2load.zig");
pub const grpcload = @import("grpcload.zig");
pub const router = @import("router.zig");
pub const app = @import("app.zig");
pub const transport = @import("transport.zig");
pub const hpack = @import("hpack.zig");
pub const h2 = @import("h2.zig");
pub const quic = @import("quic.zig");
pub const quic_loss = @import("quic_loss.zig");
pub const quic_tls = @import("quic_tls.zig");
pub const tls = @import("tls.zig");
pub const ws = @import("ws.zig");
pub const qpack = @import("qpack.zig");
pub const h3 = @import("h3.zig");
pub const protobuf = @import("protobuf.zig");
pub const client = @import("client.zig");
pub const conformance = @import("conformance.zig");

pub const Server = server.Server;
pub const Backend = server.Backend;
pub const Request = conn.Request;
pub const Response = conn.Response;
pub const Handler = conn.Handler;
pub const Limits = conn.Limits;
pub const Method = conn.Method;
pub const Version = conn.Version;
pub const Header = conn.Header;
pub const Router = router.Router;
pub const Route = router.Route;
pub const Params = router.Params;
pub const App = app.App;
pub const Middleware = app.Middleware;
pub const Next = app.Next;
pub const Client = client.Client;
pub const Protocol = client.Protocol;
pub const Tls = client.Tls;

const h3_test_client = @import("h3_test_client.zig");

/// Handshake-per-request HTTP/3 load. The test client stays unexported.
pub fn runH3HandshakeLoad(
    allocator: std.mem.Allocator,
    port: u16,
    connections: usize,
    warmup_s: u32,
    duration_s: u32,
) !h3_test_client.LoadResult {
    return h3_test_client.runLoad(allocator, port, connections, warmup_s, duration_s);
}

/// Reused-connection HTTP/3 measurement. Not a documented public client.
pub fn runH3Load(
    allocator: std.mem.Allocator,
    port: u16,
    connections: usize,
    warmup_s: u32,
    duration_s: u32,
    depth: usize,
) !loadgen.RunMetric {
    return h3_test_client.run(allocator, port, connections, warmup_s, duration_s, depth);
}

pub const plaintext_body = conn.plaintext_body;
pub const documentBody = conn.documentBody;
pub const benchmarkHandler = conn.benchmarkHandler;
pub const formatImfFixdate = response.formatImfFixdate;
pub const cachedHttpDate = response.cachedHttpDate;
pub const encodeChunked = response.encodeChunked;

test {
    _ = parse;
    _ = response;
    _ = conn;
    _ = server;
    _ = io_poll;
    _ = io_macos;
    _ = io_linux;
    _ = loadgen;
    _ = router;
    _ = app;
    _ = transport;
    _ = hpack;
    _ = h2;
    _ = h2load;
    _ = grpcload;
    _ = conformance;
    _ = quic;
    _ = quic_loss;
    _ = quic_tls;
    _ = tls;
    _ = ws;
    _ = qpack;
    _ = h3;
    _ = @import("grpc.zig");
    _ = protobuf;
    _ = @import("proto_gen.zig");
    _ = client;
    _ = @import("h3_test_client.zig");
    _ = @import("h3_fixture.zig");
}
