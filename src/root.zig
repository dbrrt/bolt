const std = @import("std");

/// Body for `GET /plaintext`. The ranking contract allows this to be prebuilt.
pub const plaintext_body = "Hello, World!";

/// Body for `GET /document`. Callers must format this on every request.
pub fn documentBody(buf: []u8) []u8 {
    return std.fmt.bufPrint(buf, "{{\"message\":\"{s}\"}}", .{plaintext_body}) catch unreachable;
}

test "plaintext body is the ranking payload" {
    try std.testing.expectEqualStrings("Hello, World!", plaintext_body);
    try std.testing.expectEqual(@as(usize, 13), plaintext_body.len);
}

test "document body is formatted from the plaintext message" {
    var buf: [64]u8 = undefined;
    const body = documentBody(&buf);
    try std.testing.expectEqualStrings("{\"message\":\"Hello, World!\"}", body);
}
