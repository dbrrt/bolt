const std = @import("std");
const conn = @import("conn.zig");
const router_mod = @import("router.zig");

pub const Next = *const fn (req: *const conn.Request, resp: *conn.Response) void;

/// Runs before the route. Call `next` to continue. Return without calling it to answer now.
pub const Middleware = *const fn (req: *const conn.Request, resp: *conn.Response, next: Next) void;

/// Middleware, then the router, as one `bolt.Handler`.
/// The first middleware runs first. The benchmark handler does not use this path.
pub fn App(comptime stack: []const Middleware, comptime routes: []const router_mod.Route) type {
    return struct {
        pub fn handler(req: *const conn.Request, resp: *conn.Response) void {
            dispatch(0, req, resp);
        }

        fn dispatch(comptime index: usize, req: *const conn.Request, resp: *conn.Response) void {
            if (index >= stack.len) {
                router_mod.Router(routes).handler(req, resp);
                return;
            }
            const Rest = struct {
                fn call(r: *const conn.Request, p: *conn.Response) void {
                    dispatch(index + 1, r, p);
                }
            };
            stack[index](req, resp, Rest.call);
        }
    };
}

fn sample(method: conn.Method, target: []const u8, headers: []const conn.Header) conn.Request {
    return .{
        .method = method,
        .target = target,
        .version = .http_1_1,
        .headers = headers,
        .body = "",
        .keep_alive = true,
    };
}

test "middleware can answer before the route" {
    const Gate = struct {
        fn auth(r: *const conn.Request, resp: *conn.Response, next: Next) void {
            if (r.header("authorization") == null) {
                resp.status = 401;
                resp.body = "unauthorized\n";
                return;
            }
            next(r, resp);
        }
        fn page(_: *const conn.Request, resp: *conn.Response, _: *const router_mod.Params) void {
            resp.body = "page";
        }
    };
    const Web = App(&.{Gate.auth}, &.{router_mod.Route.get("/", Gate.page)});
    var scratch: [128]u8 = undefined;

    var denied: conn.Response = .{ .scratch = &scratch };
    const bare = sample(.GET, "/", &.{});
    Web.handler(&bare, &denied);
    try std.testing.expectEqual(@as(u16, 401), denied.status);
    try std.testing.expectEqualStrings("unauthorized\n", denied.body);

    var allowed: conn.Response = .{ .scratch = &scratch };
    const token = sample(.GET, "/", &.{.{ .name = "authorization", .value = "Bearer t" }});
    Web.handler(&token, &allowed);
    try std.testing.expectEqual(@as(u16, 200), allowed.status);
    try std.testing.expectEqualStrings("page", allowed.body);
}

test "middleware runs in order and can run after the route" {
    const Order = struct {
        var marks: [3]u8 = .{ 0, 0, 0 };
        var n: usize = 0;

        fn first(r: *const conn.Request, resp: *conn.Response, next: Next) void {
            marks[n] = 1;
            n += 1;
            next(r, resp);
        }
        fn second(r: *const conn.Request, resp: *conn.Response, next: Next) void {
            marks[n] = 2;
            n += 1;
            next(r, resp);
            marks[n] = 3;
            n += 1;
        }
        fn page(_: *const conn.Request, resp: *conn.Response, _: *const router_mod.Params) void {
            resp.body = "ok";
        }
    };
    Order.n = 0;
    const Web = App(&.{ Order.first, Order.second }, &.{router_mod.Route.get("/ok", Order.page)});
    var scratch: [32]u8 = undefined;
    var resp: conn.Response = .{ .scratch = &scratch };
    const request = sample(.GET, "/ok", &.{});
    Web.handler(&request, &resp);
    try std.testing.expectEqualStrings("ok", resp.body);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, &Order.marks);
}

test "an empty middleware list is the router" {
    const Routes = struct {
        fn page(_: *const conn.Request, resp: *conn.Response, params: *const router_mod.Params) void {
            const id = params.get("id") orelse "";
            _ = resp.formatBody("{s}", .{id});
        }
    };
    const Web = App(&.{}, &.{router_mod.Route.get("/users/:id", Routes.page)});
    var scratch: [32]u8 = undefined;
    var resp: conn.Response = .{ .scratch = &scratch };
    const request = sample(.GET, "/users/7", &.{});
    Web.handler(&request, &resp);
    try std.testing.expectEqualStrings("7", resp.body);
}
