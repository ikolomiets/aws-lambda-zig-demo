//! Processor Grants exchange tests through the handler and Lambda Runtime API.
const std = @import("std");
const authentication = @import("authentication_lambda.zig");
const http = @import("http");
const paseto = @import("paseto");

const testing = authentication.testing;
const allocator = std.testing.allocator;
const path = "/auth/paseto/exchange";
const subject = "tenant:42";
const now = "2023-11-14T22:13:20Z";
const parent_exp = "2023-11-14T22:15:00.1234567899Z";
const earlier_exp = "2023-11-14T22:45:00.1234567898+00:30";
const parent_payload = "{\"sub\":\"" ++ subject ++ "\",\"exp\":\"" ++ parent_exp ++ "\"}";
const grants = "{\"custom\":[true,null,9007199254740993123456,1.2300e+42]}";
const oversized_grant = &@as([paseto.payload_size_max]u8, @splat('x'));
const nested_grant = &@as([256]u8, @splat('[')) ++ "null" ++ &@as([256]u8, @splat(']'));

test "grants exchange preserves the Tenant, exact JSON numbers, and inherited or earlier expiry" {
    var services: testing.Services = undefined;
    try services.init();
    defer services.deinit();
    const bearer = try authorization(&services.key_pair, parent_payload);
    defer allocator.free(bearer);

    for ([_][]const u8{
        "{\"processor_grants\":" ++ grants ++ "}",
        "{\"processor_grants\":" ++ grants ++ ",\"exp\":\"" ++ earlier_exp ++ "\"}",
    }, [_][]const u8{ parent_exp, earlier_exp }) |body, expected_exp| {
        var response = invoke(&services, bearer, body);
        defer response.deinit();
        try std.testing.expectEqual(.ok, response.status);
        try testing.expect_response_header(response.headers, "Cache-Control", "no-store");
        try testing.expect_response_header(response.headers, "Content-Type", "application/json");
        const issued = try testing.issued_token(&response);
        defer issued.deinit();
        try std.testing.expectEqualStrings("Bearer", issued.value.token_type);
        try std.testing.expectEqual(100, issued.value.expires_in);
        var claims = try verify(&services, issued.value.access_token);
        defer claims.deinit();
        try std.testing.expectEqualStrings(subject, claims.sub);
        try std.testing.expectEqualStrings(expected_exp, claims.exp);
        const compact = try std.json.Stringify.valueAlloc(allocator, claims.processor_grants.?, .{});
        defer allocator.free(compact);
        try std.testing.expectEqualStrings(grants, compact);
    }
    try std.testing.expectEqual(2, services.signing_key_reads);
    try expect_no_provider_or_store_calls(&services);
}

test "grants exchange accepts explicit null grants and a fractional lifetime below one second" {
    var services: testing.Services = undefined;
    try services.init();
    defer services.deinit();
    const bearer = try authorization(
        &services.key_pair,
        parent_payload[0 .. parent_payload.len - 1] ++ ",\"processor_grants\":null}",
    );
    defer allocator.free(bearer);
    const expiry = "2023-11-14T22:13:20.9999999999Z";
    var response = invoke(&services, bearer, "{\"processor_grants\":null,\"exp\":\"" ++ expiry ++ "\"}");
    defer response.deinit();
    try std.testing.expectEqual(.ok, response.status);
    const issued = try testing.issued_token(&response);
    defer issued.deinit();
    try std.testing.expectEqual(0, issued.value.expires_in);
    var claims = try verify(&services, issued.value.access_token);
    defer claims.deinit();
    try std.testing.expect(claims.processor_grants.? == .null);
    try std.testing.expectEqualStrings(expiry, claims.exp);

    services.now_offset_ns = 1_000;
    var expired = invoke(&services, bearer, "{\"processor_grants\":null,\"exp\":\"2023-11-14T22:13:20.000001Z\"}");
    defer expired.deinit();
    try std.testing.expectEqual(.bad_request, expired.status);
    try std.testing.expectEqual(1, services.signing_key_reads);
}

test "grants exchange rejects invalid JSON, out-of-range expiration, and oversized claims" {
    var services: testing.Services = undefined;
    try services.init();
    defer services.deinit();
    const bearer = try authorization(&services.key_pair, parent_payload);
    defer allocator.free(bearer);

    for ([_][]const u8{
        "",
        "{",
        "[]",
        "{}",
        "{\"processor_grants\":false,\"sub\":\"other\"}",
        "{\"processor_grants\":false,\"processor_grants\":true}",
        "{\"processor_grants\":{\"x\":1,\"\\u0078\":2}}",
        "{\"processor_grants\":null,\"exp\":null}",
        "{\"processor_grants\":null,\"exp\":1700000100}",
        "{\"processor_grants\":null,\"exp\":\"tomorrow\"}",
        "{\"processor_grants\":null,\"exp\":\"2023-11-14T22:13:19Z\"}",
        "{\"processor_grants\":null,\"exp\":\"" ++ now ++ "\"}",
        "{\"processor_grants\":null,\"exp\":\"2023-11-14T22:45:00.12345678990+00:30\"}",
        "{\"processor_grants\":null,\"exp\":\"2023-11-14T22:15:00.12345678999Z\"}",
        "{\"processor_grants\":\"" ++ oversized_grant ++ "\"}",
        "{\"processor_grants\":" ++ nested_grant ++ "}",
        "{\"processor_grants\":null}" ++ &@as([4096]u8, @splat(' ')),
    }) |body| {
        var response = invoke(&services, bearer, body);
        defer response.deinit();
        try std.testing.expectEqual(.bad_request, response.status);
        try std.testing.expectEqualStrings("{\"error\":\"bad_request\"}", response.body);
    }
    try std.testing.expectEqual(0, services.signing_key_reads);
    try expect_no_provider_or_store_calls(&services);
}

test "grants exchange authenticates and checks the current grant before reading the body" {
    var services: testing.Services = undefined;
    try services.init();
    defer services.deinit();
    var wrong_key = try paseto.Ed25519.KeyPair.generateDeterministic(@splat(0x24));
    defer paseto.wipeSecretKey(&wrong_key.secret_key);
    const forged = try authorization(&wrong_key, parent_payload);
    defer allocator.free(forged);
    const expired = try authorization(
        &services.key_pair,
        "{\"sub\":\"" ++ subject ++ "\",\"exp\":\"" ++ now ++ "\"}",
    );
    defer allocator.free(expired);
    const restricted = try authorization(
        &services.key_pair,
        parent_payload[0 .. parent_payload.len - 1] ++ ",\"processor_grants\":false}",
    );
    defer allocator.free(restricted);

    var body_reads: u8 = 0;
    for ([_][]const http.Header{
        &.{},
        &.{.{ .key = "Authorization", .value = "Bearer gho_fixture" }},
        &.{.{ .key = "Authorization", .value = forged }},
        &.{.{ .key = "Authorization", .value = expired }},
        &.{
            .{ .key = "Authorization", .value = restricted },
            .{ .key = "authorization", .value = restricted },
        },
        &.{.{ .key = "Authorization", .value = restricted }},
    }, 0..) |headers, index| {
        var response = handle(&services, &.{
            .method = .POST,
            .path = path,
            .headers = headers,
            .body = .{ .deferred = .{
                .context = &body_reads,
                .is_empty = false,
                .read_fn = count_read,
            } },
        });
        defer response.deinit();
        if (index == 5) {
            try std.testing.expectEqual(.forbidden, response.status);
        } else {
            try std.testing.expectEqual(.unauthorized, response.status);
            try testing.expect_response_header(response.headers, "WWW-Authenticate", "Bearer");
        }
    }
    try std.testing.expectEqual(0, body_reads);
    try std.testing.expectEqual(0, services.signing_key_reads);
    try expect_no_provider_or_store_calls(&services);
}

test "grants exchange rechecks both expirations after signing-key retrieval" {
    var services: testing.Services = undefined;
    try services.init();
    defer services.deinit();
    const bearer = try authorization(&services.key_pair, parent_payload);
    defer allocator.free(bearer);

    services.signing_key_delay_seconds = 1;
    var child = invoke(&services, bearer, "{\"processor_grants\":true,\"exp\":\"2023-11-14T22:13:21Z\"}");
    defer child.deinit();
    try std.testing.expectEqual(.bad_request, child.status);

    services.signing_key_delay_seconds = 100;
    var parent = invoke(&services, bearer, "{\"processor_grants\":true}");
    defer parent.deinit();
    try std.testing.expectEqual(.unauthorized, parent.status);
    try testing.expect_response_header(parent.headers, "WWW-Authenticate", "Bearer");
    try std.testing.expectEqual(2, services.signing_key_reads);
}

test "grants exchange sanitizes unavailable and mismatched signing keys" {
    var services: testing.Services = undefined;
    try services.init();
    defer services.deinit();
    const bearer = try authorization(&services.key_pair, parent_payload);
    defer allocator.free(bearer);
    var wrong_key = try paseto.Ed25519.KeyPair.generateDeterministic(@splat(0x24));
    defer paseto.wipeSecretKey(&wrong_key.secret_key);
    var wrong_private_key: [paseto.private_key_base64_size]u8 = undefined;
    defer std.crypto.secureZero(u8, &wrong_private_key);

    services.signing_key = error.Unavailable;
    var unavailable = invoke(&services, bearer, "{\"processor_grants\":true}");
    defer unavailable.deinit();
    try std.testing.expectEqual(.service_unavailable, unavailable.status);
    try std.testing.expectEqualStrings("{\"error\":\"service_unavailable\"}", unavailable.body);

    services.signing_key = paseto.encodePrivateKey(&wrong_key.secret_key, &wrong_private_key);
    var mismatch = invoke(&services, bearer, "{\"processor_grants\":true}");
    defer mismatch.deinit();
    try std.testing.expectEqual(.internal_server_error, mismatch.status);
    try std.testing.expectEqualStrings("{\"error\":\"internal_error\"}", mismatch.body);
    try expect_no_provider_or_store_calls(&services);
}

test "runtime integration: payload 2.0 routes the grants exchange and decodes its body" {
    if (comptime !@import("runtime_test_options").enabled) return error.SkipZigTest;
    const runtime = @import("runtime_test_support");
    var fixture: runtime.Fixture = .{};
    defer fixture.deinit();
    var services: testing.Services = undefined;
    try services.init();
    defer services.deinit();
    const bearer = try authorization(&services.key_pair, parent_payload);
    defer allocator.free(bearer);
    const body = "{\"processor_grants\":[\"opaque\"]}" ++ &@as([1200]u8, @splat(' '));
    const encoder = std.base64.standard.Encoder;
    var encoded: [encoder.calcSize(body.len)]u8 = undefined;
    const event = try std.json.Stringify.valueAlloc(fixture.allocator(), .{
        .version = "2.0",
        .routeKey = "POST " ++ path,
        .rawPath = path,
        .headers = .{ .authorization = bearer },
        .requestContext = .{ .http = .{ .method = "POST", .path = path } },
        .body = encoder.encode(&encoded, body),
        .isBase64Encoded = true,
    }, .{});
    const response = try testing.run_runtime(&fixture, &services.dependencies(), .{
        .event = event,
        .public_key = &services.public_key,
    });
    try std.testing.expectEqual(200, response.object.get("statusCode").?.integer);
    const issued = try std.json.parseFromSliceLeaky(testing.TokenResponse, fixture.allocator(), response.object.get("body").?.string, .{});
    var claims = try verify(&services, issued.access_token);
    defer claims.deinit();
    try std.testing.expectEqualStrings(subject, claims.sub);
    try std.testing.expectEqualStrings("opaque", claims.processor_grants.?.array.items[0].string);
    try expect_no_provider_or_store_calls(&services);
}

fn authorization(key_pair: *const paseto.Ed25519.KeyPair, payload: []const u8) ![]u8 {
    const token = try paseto.testing.sign_token(key_pair, payload);
    defer allocator.free(token);
    return std.fmt.allocPrint(allocator, "Bearer {s}", .{token});
}

fn invoke(services: *testing.Services, bearer: []const u8, body: []const u8) http.HttpResponse {
    return handle(services, &.{
        .method = .POST,
        .path = path,
        .headers = &.{.{ .key = "Authorization", .value = bearer }},
        .body = .{ .bytes = body },
    });
}

fn handle(services: *testing.Services, request: *const http.HttpRequest) http.HttpResponse {
    return authentication.handle_http(allocator, request, &services.config(), &services.dependencies());
}

fn verify(services: *const testing.Services, token: []const u8) !paseto.Claims {
    const now_timestamp = paseto.testing.timestamp(services.now_seconds).addDuration(
        .fromNanoseconds(services.now_offset_ns),
    );
    return paseto.verify(allocator, token, services.key_pair.public_key, now_timestamp);
}

fn count_read(context: *anyopaque, _: std.mem.Allocator) anyerror!?[]const u8 {
    const reads: *u8 = @ptrCast(@alignCast(context));
    reads.* += 1;
    return "{\"processor_grants\":null}";
}

fn expect_no_provider_or_store_calls(services: *const testing.Services) !void {
    try std.testing.expectEqual(0, services.app_secret_reads);
    try std.testing.expectEqual(0, services.github_checks);
    try std.testing.expectEqual(0, services.pending_store_calls);
}
