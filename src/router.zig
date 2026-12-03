const std = @import("std");
const conn = @import("conn.zig");
const parse = @import("parse.zig");

pub const max_params = 8;

pub const Param = struct {
    name: []const u8,
    value: []const u8,
};

pub const Params = struct {
    buf: [max_params]Param = undefined,
    len: usize = 0,

    pub fn get(self: *const Params, name: []const u8) ?[]const u8 {
        for (self.buf[0..self.len]) |p| {
            if (std.mem.eql(u8, p.name, name)) return p.value;
        }
        return null;
    }

    pub fn slice(self: *const Params) []const Param {
        return self.buf[0..self.len];
    }
};

pub const RouteHandler = *const fn (req: *const conn.Request, resp: *conn.Response, params: *const Params) void;

pub const Route = struct {
    method: parse.Method,
    pattern: []const u8,
    handler: RouteHandler,

    pub fn get(comptime pattern: []const u8, comptime h: RouteHandler) Route {
        return .{ .method = .GET, .pattern = pattern, .handler = h };
    }

    pub fn head(comptime pattern: []const u8, comptime h: RouteHandler) Route {
        return .{ .method = .HEAD, .pattern = pattern, .handler = h };
    }

    pub fn post(comptime pattern: []const u8, comptime h: RouteHandler) Route {
        return .{ .method = .POST, .pattern = pattern, .handler = h };
    }

    pub fn put(comptime pattern: []const u8, comptime h: RouteHandler) Route {
        return .{ .method = .PUT, .pattern = pattern, .handler = h };
    }

    pub fn delete(comptime pattern: []const u8, comptime h: RouteHandler) Route {
        return .{ .method = .DELETE, .pattern = pattern, .handler = h };
    }

    pub fn options(comptime pattern: []const u8, comptime h: RouteHandler) Route {
        return .{ .method = .OPTIONS, .pattern = pattern, .handler = h };
    }

    pub fn patch(comptime pattern: []const u8, comptime h: RouteHandler) Route {
        return .{ .method = .PATCH, .pattern = pattern, .handler = h };
    }
};

fn isStaticPattern(comptime pattern: []const u8) bool {
    for (pattern) |ch| {
        if (ch == ':' or ch == '*') return false;
    }
    return true;
}

/// Zero-allocation comptime router that compiles static and parameterized
/// routes (`:param` and `*wildcard`) into a direct `bolt.Handler` function.
pub fn Router(comptime routes: []const Route) type {
    return struct {
        pub fn handler(req: *const conn.Request, resp: *conn.Response) void {
            const path = req.path();
            var params: Params = .{};
            var path_matched = false;

            // Pass 1: exact static routes (inlined at comptime)
            inline for (routes) |r| {
                if (comptime isStaticPattern(r.pattern)) {
                    if (path.len == r.pattern.len and std.mem.eql(u8, path, r.pattern)) {
                        path_matched = true;
                        if (req.method == r.method or (req.method == .HEAD and r.method == .GET)) {
                            r.handler(req, resp, &params);
                            return;
                        }
                    }
                }
            }

            // Pass 2: parameterized (:param) and wildcard (*rest) routes
            inline for (routes) |r| {
                if (comptime !isStaticPattern(r.pattern)) {
                    var candidate_params: Params = .{};
                    if (matchPattern(r.pattern, path, &candidate_params)) {
                        path_matched = true;
                        if (req.method == r.method or (req.method == .HEAD and r.method == .GET)) {
                            r.handler(req, resp, &candidate_params);
                            return;
                        }
                    }
                }
            }

            if (path_matched) {
                resp.status = 405;
                resp.setHeader("allow", "GET, HEAD, POST") catch {};
                resp.body = "";
                return;
            }

            resp.status = 404;
            resp.setHeader("content-type", "text/plain; charset=utf-8") catch {};
            resp.body = "not found\n";
        }
    };
}

/// Matches a route pattern supporting `:param` segments and trailing `*wildcard`
/// against `path` with zero heap allocations.
pub fn matchPattern(comptime pattern: []const u8, path: []const u8, out_params: *Params) bool {
    var pat_pos: usize = 0;
    var path_pos: usize = 0;
    out_params.len = 0;

    while (pat_pos < pattern.len) {
        if (pattern[pat_pos] == '/') {
            if (path_pos >= path.len or path[path_pos] != '/') return false;
            pat_pos += 1;
            path_pos += 1;
            continue;
        }

        const next_pat_slash = std.mem.indexOfScalarPos(u8, pattern, pat_pos, '/') orelse pattern.len;
        const pat_seg = pattern[pat_pos..next_pat_slash];

        if (pat_seg.len > 0 and pat_seg[0] == '*') {
            const wildcard_name = pat_seg[1..];
            const rest_val = path[path_pos..];
            if (out_params.len < max_params) {
                out_params.buf[out_params.len] = .{ .name = wildcard_name, .value = rest_val };
                out_params.len += 1;
            }
            return true;
        }

        if (path_pos >= path.len) return false;
        const next_path_slash = std.mem.indexOfScalarPos(u8, path, path_pos, '/') orelse path.len;
        const path_seg = path[path_pos..next_path_slash];
        if (path_seg.len == 0) return false;

        if (pat_seg.len > 0 and pat_seg[0] == ':') {
            const param_name = pat_seg[1..];
            if (out_params.len < max_params) {
                out_params.buf[out_params.len] = .{ .name = param_name, .value = path_seg };
                out_params.len += 1;
            }
        } else {
            if (!std.mem.eql(u8, pat_seg, path_seg)) return false;
        }

        pat_pos = next_pat_slash;
        path_pos = next_path_slash;
    }

    return path_pos == path.len;
}

test "Router dispatches static, parameterized, and wildcard routes without allocation" {
    const TestRoutes = struct {
        fn getUser(req: *const conn.Request, resp: *conn.Response, params: *const Params) void {
            _ = req;
            const id = params.get("id") orelse "missing";
            _ = resp.formatBody("user:{s}", .{id});
        }
        fn getFile(req: *const conn.Request, resp: *conn.Response, params: *const Params) void {
            _ = req;
            const p = params.get("path") orelse "";
            _ = resp.formatBody("file:{s}", .{p});
        }
    };

    const AppRouter = Router(&.{
        Route.get("/users/:id", TestRoutes.getUser),
        Route.get("/files/*path", TestRoutes.getFile),
    });

    var scratch: [128]u8 = undefined;
    var resp1: conn.Response = .{ .scratch = &scratch };
    const req1: conn.Request = .{
        .method = .GET,
        .target = "/users/42?tab=profile",
        .version = .http_1_1,
        .headers = &.{},
        .body = "",
        .keep_alive = true,
    };
    AppRouter.handler(&req1, &resp1);
    try std.testing.expectEqual(@as(u16, 200), resp1.status);
    try std.testing.expectEqualStrings("user:42", resp1.body);
    try std.testing.expectEqualStrings("tab=profile", req1.query().?);

    var resp2: conn.Response = .{ .scratch = &scratch };
    const req2: conn.Request = .{
        .method = .GET,
        .target = "/files/css/app.min.css",
        .version = .http_1_1,
        .headers = &.{},
        .body = "",
        .keep_alive = true,
    };
    AppRouter.handler(&req2, &resp2);
    try std.testing.expectEqual(@as(u16, 200), resp2.status);
    try std.testing.expectEqualStrings("file:css/app.min.css", resp2.body);

    // POST to a GET-only route returns 405 Method Not Allowed
    var resp3: conn.Response = .{ .scratch = &scratch };
    const req3: conn.Request = .{
        .method = .POST,
        .target = "/users/42",
        .version = .http_1_1,
        .headers = &.{},
        .body = "",
        .keep_alive = true,
    };
    AppRouter.handler(&req3, &resp3);
    try std.testing.expectEqual(@as(u16, 405), resp3.status);
}
