const std = @import("std");
const paseto = @import("paseto");

const lifetime_seconds_default = 8 * 60 * 60;

pub const Options = struct {
    subject: []const u8,
    now_seconds: i64,
    signing_key_base64: []const u8,
    public_key_base64: []const u8,
};

pub fn issue(
    allocator: std.mem.Allocator,
    random: std.Random,
    options: *const Options,
) error{InternalFailure}![]u8 {
    var secret_key: paseto.Ed25519.SecretKey = undefined;
    try matching_signing_key(&secret_key, options.signing_key_base64, options.public_key_base64);
    defer paseto.wipeSecretKey(&secret_key);
    const token = paseto.issue(allocator, random, &secret_key, .{
        .subject = options.subject,
        .now = options.now_seconds,
        .ttl_seconds = lifetime_seconds_default,
    }) catch return error.InternalFailure;
    return token_response(allocator, token, lifetime_seconds_default);
}

pub fn matching_signing_key(
    secret_key: *paseto.Ed25519.SecretKey,
    signing_key_base64: []const u8,
    public_key_base64: []const u8,
) error{InternalFailure}!void {
    secret_key.* = paseto.decodePrivateKey(signing_key_base64) catch return error.InternalFailure;
    errdefer paseto.wipeSecretKey(secret_key);
    const expected_key = paseto.decodePublicKey(public_key_base64) catch return error.InternalFailure;
    if (!std.mem.eql(u8, &expected_key.toBytes(), &secret_key.publicKeyBytes())) {
        return error.InternalFailure;
    }
}

/// Takes ownership of the token and wipes it after constructing the response body.
pub fn token_response(
    allocator: std.mem.Allocator,
    token: []u8,
    expires_in: i64,
) error{InternalFailure}![]u8 {
    std.debug.assert(token.len > 0);
    std.debug.assert(expires_in >= 0);
    defer {
        std.crypto.secureZero(u8, token);
        allocator.free(token);
    }
    return std.json.Stringify.valueAlloc(allocator, .{
        .access_token = token,
        .token_type = "Bearer",
        .expires_in = expires_in,
    }, .{}) catch return error.InternalFailure;
}
