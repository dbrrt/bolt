//! Test certificate bytes. Not exported from `root.zig`.

pub const cert_pem = @embedFile("fixtures/http3_cert.pem");
pub const key_pem = @embedFile("fixtures/http3_key.pem");
