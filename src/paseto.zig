const std = @import("std");
const implementation = @import("zig-paseto");
const opaque_json = @import("opaque_json");

const Allocator = std.mem.Allocator;
const epoch = std.time.epoch;

pub const Ed25519 = implementation.Ed25519;
pub const subject_size_max = 64;
pub const payload_size_max = 512;
pub const footer_size_max = 128;
pub const token_size_max = 16 * 1024;
pub const token_segment_size_max = payload_size_max + Ed25519.Signature.encoded_length;
pub const private_key_base64_size = std.base64.standard.Encoder.calcSize(
    Ed25519.SecretKey.encoded_length,
);
pub const public_key_base64_size = std.base64.standard.Encoder.calcSize(
    Ed25519.PublicKey.encoded_length,
);
const paserk_public_prefix = "k4.public.";
const paserk_id_prefix = "k4.pid.";
const paserk_public_data_size = std.base64.url_safe_no_pad.Encoder.calcSize(
    Ed25519.PublicKey.encoded_length,
);
const paserk_id_data_size = std.base64.url_safe_no_pad.Encoder.calcSize(33);
pub const paserk_id_size = paserk_id_prefix.len + paserk_id_data_size;
const ascii_whitespace = " \t\r\n\x0b\x0c";
const expiration_utc_size = "0000-01-01T00:00:00Z".len;
const days_at_unix_epoch = days_before_year(epoch.epoch_year);

comptime {
    std.debug.assert(private_key_base64_size == 88);
    std.debug.assert(public_key_base64_size == 44);
    std.debug.assert(paserk_public_data_size == 43);
    std.debug.assert(paserk_id_data_size == 44);
    std.debug.assert(paserk_id_size == 51);
    std.debug.assert(token_segment_size_max < token_size_max);
    std.debug.assert(payload_size_max <= 2 * opaque_json.stringify_depth_max);
}

pub const Error = error{
    InvalidKey,
    InvalidSubject,
    InvalidToken,
    InvalidTtl,
    PayloadTooLarge,
    InternalFailure,
};

pub const IssueOptions = struct {
    subject: []const u8,
    now: i64,
    ttl_seconds: i64,
    processor_grants: ?std.json.Value = null,
};

pub const Claims = struct {
    sub: []const u8,
    exp: []const u8,
    deadline: std.Io.Timestamp,
    processor_grants: ?std.json.Value,
    parsed: std.json.Parsed(ParsedClaims),

    pub fn expiration(claims: *const Claims) *const Expiration {
        return &claims.parsed.value.exp;
    }

    pub fn deinit(claims: *Claims) void {
        std.debug.assert(claims.sub.len > 0);
        std.debug.assert(claims.sub.len <= subject_size_max);
        claims.parsed.deinit();
        claims.* = undefined;
    }
};

/// Structurally valid claims read without signature verification.
pub const UnverifiedClaims = struct {
    subject_bytes: [subject_size_max]u8,
    subject_len: u8,
    deadline: std.Io.Timestamp,
    processor_grants: enum { absent, null_value, non_null },

    pub fn subject(claims: *const UnverifiedClaims) []const u8 {
        std.debug.assert(claims.subject_len > 0);
        std.debug.assert(claims.subject_len <= subject_size_max);
        return claims.subject_bytes[0..claims.subject_len];
    }
};

const ClaimsJson = struct {
    sub: []const u8,
    exp: []const u8,
    processor_grants: ?std.json.Value,
};

const ParsedClaims = struct {
    sub: []const u8,
    exp: Expiration,
    processor_grants: opaque_json.Field = .{},
};

pub const Expiration = struct {
    text: []const u8,
    deadline: std.Io.Timestamp,
    fraction: []const u8,
    floor_ns: i96,

    pub fn is_before(expiration: *const Expiration, other: *const Expiration) bool {
        if (expiration.floor_ns != other.floor_ns) return expiration.floor_ns < other.floor_ns;
        // Removing trailing zeros makes lexicographic order match the decimal values.
        return std.mem.order(u8, expiration.fraction, other.fraction) == .lt;
    }

    pub fn remaining_seconds(expiration: *const Expiration, now: std.Io.Timestamp) i64 {
        std.debug.assert(now.nanoseconds < expiration.deadline.nanoseconds);
        std.debug.assert(now.nanoseconds <= expiration.floor_ns);
        return @intCast(@divFloor(expiration.floor_ns - now.nanoseconds, std.time.ns_per_s));
    }

    pub fn jsonParse(
        allocator: Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !Expiration {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        const timestamp = try std.json.innerParse([]const u8, allocator, source, options);
        return parse_expiration(timestamp) catch return error.UnexpectedToken;
    }
};

const Footer = struct {
    kid: []const u8,
};

const TokenParts = struct {
    signed: []const u8,
    footer: []const u8,
};

const TokenBuffers = struct {
    signed: [token_segment_size_max]u8,
    footer: [footer_size_max]u8,
    canonical: [token_size_max]u8,
};

pub fn generateKeyPair(
    random: std.Random,
    key_pair: *Ed25519.KeyPair,
) Error!void {
    const attempt_count_max = 8;
    var attempt: u8 = 0;
    while (attempt < attempt_count_max) : (attempt += 1) {
        var seed: [Ed25519.KeyPair.seed_length]u8 = undefined;
        defer std.crypto.secureZero(u8, &seed);
        random.bytes(&seed);
        key_pair.* = Ed25519.KeyPair.generateDeterministic(seed) catch continue;
        std.debug.assert(key_pair.secret_key.toBytes().len == 64);
        std.debug.assert(key_pair.public_key.toBytes().len == 32);
        return;
    }
    return error.InternalFailure;
}

pub fn issue(
    allocator: Allocator,
    random: std.Random,
    secret_key: *const Ed25519.SecretKey,
    options: IssueOptions,
) Error![]u8 {
    try validateSubject(options.subject);
    if (options.ttl_seconds <= 0) return error.InvalidTtl;
    const expiration = std.math.add(
        i64,
        options.now,
        options.ttl_seconds,
    ) catch return error.InvalidTtl;
    if (expiration <= options.now) return error.InvalidTtl;
    var expiration_buffer: [expiration_utc_size]u8 = undefined;
    const expiration_text = try format_expiration(expiration, &expiration_buffer);
    var prepared: PreparedClaims = undefined;
    try prepared.encode(.{
        .sub = options.subject,
        .exp = expiration_text,
        .processor_grants = options.processor_grants,
    });
    return prepared.sign(allocator, random, secret_key);
}

/// A bounded claims payload ready for signing once the private key is available.
pub const PreparedClaims = struct {
    buffer: [payload_size_max]u8,
    len: usize,

    pub fn init(
        prepared: *PreparedClaims,
        subject: []const u8,
        expiration: *const Expiration,
        processor_grants: std.json.Value,
    ) Error!void {
        try validateSubject(subject);
        try prepared.encode(.{
            .sub = subject,
            .exp = expiration.text,
            .processor_grants = processor_grants,
        });
    }

    fn encode(prepared: *PreparedClaims, claims: ClaimsJson) Error!void {
        if (claims.processor_grants) |*grants| {
            // The claims object occupies one level of the serializer's nesting stack.
            if (!opaque_json.fits_depth(grants, opaque_json.stringify_depth_max - 1)) {
                return error.PayloadTooLarge;
            }
        }
        const payload = encodeClaims(claims, &prepared.buffer) catch return error.PayloadTooLarge;
        prepared.len = payload.len;
    }

    pub fn sign(
        prepared: *const PreparedClaims,
        allocator: Allocator,
        random: std.Random,
        secret_key: *const Ed25519.SecretKey,
    ) Error![]u8 {
        std.debug.assert(prepared.len > 0);
        std.debug.assert(prepared.len <= prepared.buffer.len);
        const public_key = try publicKeyFromSecret(secret_key);
        var key_id: [paserk_id_size]u8 = undefined;
        const kid = paserkId(public_key, &key_id);
        var footer_buffer: [footer_size_max]u8 = undefined;
        const footer = encodeFooter(kid, &footer_buffer) catch return error.InternalFailure;

        const encoder = implementation.v4_public.V4Public.init(allocator);
        const signed = encoder.encode(
            random,
            prepared.buffer[0..prepared.len],
            secret_key.*,
            footer,
            "",
        ) catch return error.InternalFailure;
        defer allocator.free(signed);

        return encodeToken(allocator, signed, footer);
    }
};

pub fn verify(
    allocator: Allocator,
    token_input: []const u8,
    public_key: Ed25519.PublicKey,
    now: std.Io.Timestamp,
) Error!Claims {
    if (token_input.len > token_size_max) return error.InvalidToken;
    const token = std.mem.trim(u8, token_input, ascii_whitespace);
    if (token.len == 0) return error.InvalidToken;

    var buffers: TokenBuffers = undefined;
    const parts = try parseTokenInto(token, &buffers);

    const encoder = implementation.v4_public.V4Public.init(allocator);
    const payload = encoder.decode(
        parts.signed,
        public_key,
        parts.footer,
        "",
    ) catch |err| return map_token_error(err);
    defer allocator.free(payload);

    try verifyFooter(allocator, parts.footer, public_key);
    return verifyClaims(allocator, payload, now);
}

/// Check the wire format of a serialized token.
pub fn validate_token_format(token: []const u8) Error!void {
    var buffers: TokenBuffers = undefined;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&buffers));
    _ = try parseTokenInto(token, &buffers);
}

pub fn inspect_unverified_claims(
    allocator: Allocator,
    token: []const u8,
) Error!UnverifiedClaims {
    var buffers: TokenBuffers = undefined;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&buffers));
    const parts = try parseTokenInto(token, &buffers);

    const footer = try parse_footer(allocator, parts.footer);
    defer footer.deinit();
    const kid = footer.value.kid;
    if (kid.len != paserk_id_size) return error.InvalidToken;
    if (!std.mem.startsWith(u8, kid, paserk_id_prefix)) return error.InvalidToken;
    var kid_bytes: [33]u8 = undefined;
    _ = decodeBase64Url(kid[paserk_id_prefix.len..], &kid_bytes, &buffers.canonical) catch
        return error.InvalidToken;

    const payload_len = parts.signed.len - Ed25519.Signature.encoded_length;
    const parsed = try parse_claims(allocator, parts.signed[0..payload_len]);
    defer parsed.deinit();
    var claims: UnverifiedClaims = .{
        .subject_bytes = @splat(0),
        .subject_len = @intCast(parsed.value.sub.len),
        .deadline = parsed.value.exp.deadline,
        .processor_grants = if (parsed.value.processor_grants.value) |grants|
            if (grants == .null) .null_value else .non_null
        else
            .absent,
    };
    @memcpy(claims.subject_bytes[0..claims.subject_len], parsed.value.sub);
    return claims;
}

pub fn writeClaims(writer: *std.Io.Writer, claims: *const Claims) !void {
    std.debug.assert(claims.sub.len > 0);
    std.debug.assert(claims.sub.len <= subject_size_max);
    try std.json.Stringify.value(ClaimsJson{
        .sub = claims.sub,
        .exp = claims.exp,
        .processor_grants = claims.processor_grants,
    }, .{ .emit_null_optional_fields = false }, writer);
    try writer.writeByte('\n');
}

pub fn validateSubject(subject: []const u8) Error!void {
    if (subject.len == 0) return error.InvalidSubject;
    if (subject.len > subject_size_max) return error.InvalidSubject;
    if (!std.unicode.utf8ValidateSlice(subject)) return error.InvalidSubject;
    std.debug.assert(subject.len > 0);
    std.debug.assert(subject.len <= subject_size_max);
}

pub fn encodePrivateKey(
    secret_key: *const Ed25519.SecretKey,
    buffer: *[private_key_base64_size]u8,
) []const u8 {
    var bytes = secret_key.toBytes();
    defer std.crypto.secureZero(u8, &bytes);
    const encoded = std.base64.standard.Encoder.encode(buffer, &bytes);
    std.debug.assert(encoded.len == private_key_base64_size);
    std.debug.assert(encoded.len == buffer.len);
    return encoded;
}

pub fn encodePublicKey(
    public_key: Ed25519.PublicKey,
    buffer: *[public_key_base64_size]u8,
) []const u8 {
    const bytes = public_key.toBytes();
    const encoded = std.base64.standard.Encoder.encode(buffer, &bytes);
    std.debug.assert(encoded.len == public_key_base64_size);
    std.debug.assert(encoded.len == buffer.len);
    return encoded;
}

pub fn decodePrivateKey(encoded: []const u8) Error!Ed25519.SecretKey {
    if (encoded.len != private_key_base64_size) return error.InvalidKey;
    var bytes: [Ed25519.SecretKey.encoded_length]u8 = undefined;
    defer std.crypto.secureZero(u8, &bytes);
    std.base64.standard.Decoder.decode(&bytes, encoded) catch return error.InvalidKey;
    var canonical_buffer: [private_key_base64_size]u8 = undefined;
    const canonical = std.base64.standard.Encoder.encode(&canonical_buffer, &bytes);
    if (!std.mem.eql(u8, encoded, canonical)) return error.InvalidKey;

    var recomputed = Ed25519.KeyPair.generateDeterministic(
        bytes[0..Ed25519.KeyPair.seed_length].*,
    ) catch return error.InvalidKey;
    defer wipeSecretKey(&recomputed.secret_key);
    if (!std.mem.eql(
        u8,
        &recomputed.public_key.toBytes(),
        bytes[Ed25519.KeyPair.seed_length..],
    )) return error.InvalidKey;
    std.debug.assert(bytes.len == Ed25519.SecretKey.encoded_length);
    std.debug.assert(canonical.len == encoded.len);
    return Ed25519.SecretKey.fromBytes(bytes);
}

pub fn decodePublicKey(encoded: []const u8) Error!Ed25519.PublicKey {
    if (encoded.len != public_key_base64_size) return error.InvalidKey;
    var bytes: [Ed25519.PublicKey.encoded_length]u8 = undefined;
    std.base64.standard.Decoder.decode(&bytes, encoded) catch return error.InvalidKey;
    var canonical_buffer: [public_key_base64_size]u8 = undefined;
    const canonical = std.base64.standard.Encoder.encode(&canonical_buffer, &bytes);
    if (!std.mem.eql(u8, encoded, canonical)) return error.InvalidKey;
    std.debug.assert(bytes.len == Ed25519.PublicKey.encoded_length);
    std.debug.assert(canonical.len == encoded.len);
    return Ed25519.PublicKey.fromBytes(bytes) catch return error.InvalidKey;
}

pub fn publicKeyFromSecret(
    secret_key: *const Ed25519.SecretKey,
) Error!Ed25519.PublicKey {
    var key_pair = Ed25519.KeyPair.fromSecretKey(secret_key.*) catch {
        return error.InvalidKey;
    };
    defer wipeSecretKey(&key_pair.secret_key);
    const public_bytes = secret_key.publicKeyBytes();
    if (!std.mem.eql(u8, &public_bytes, &key_pair.public_key.toBytes())) {
        return error.InvalidKey;
    }
    std.debug.assert(public_bytes.len == Ed25519.PublicKey.encoded_length);
    std.debug.assert(key_pair.secret_key.toBytes().len == Ed25519.SecretKey.encoded_length);
    return key_pair.public_key;
}

pub fn wipeSecretKey(secret_key: *Ed25519.SecretKey) void {
    std.debug.assert(secret_key.bytes.len == Ed25519.SecretKey.encoded_length);
    std.debug.assert(@sizeOf(Ed25519.SecretKey) == Ed25519.SecretKey.encoded_length);
    std.crypto.secureZero(u8, &secret_key.bytes);
}

pub fn paserkId(
    public_key: Ed25519.PublicKey,
    output: *[paserk_id_size]u8,
) []const u8 {
    var public_paserk: [paserk_public_prefix.len + paserk_public_data_size]u8 = undefined;
    @memcpy(public_paserk[0..paserk_public_prefix.len], paserk_public_prefix);
    const public_bytes = public_key.toBytes();
    _ = std.base64.url_safe_no_pad.Encoder.encode(
        public_paserk[paserk_public_prefix.len..],
        &public_bytes,
    );

    const Blake2b264 = std.crypto.hash.blake2.Blake2b(264);
    var hash = Blake2b264.init(.{});
    hash.update(paserk_id_prefix);
    hash.update(&public_paserk);
    var digest: [Blake2b264.digest_length]u8 = undefined;
    hash.final(&digest);

    @memcpy(output[0..paserk_id_prefix.len], paserk_id_prefix);
    _ = std.base64.url_safe_no_pad.Encoder.encode(
        output[paserk_id_prefix.len..],
        &digest,
    );
    std.debug.assert(output.len == paserk_id_size);
    std.debug.assert(std.mem.startsWith(u8, output, paserk_id_prefix));
    return output;
}

fn encodeClaims(
    claims: ClaimsJson,
    buffer: *[payload_size_max]u8,
) ![]const u8 {
    std.debug.assert(claims.sub.len > 0);
    std.debug.assert(claims.sub.len <= subject_size_max);
    var writer: std.Io.Writer = .fixed(buffer);
    try std.json.Stringify.value(claims, .{ .emit_null_optional_fields = false }, &writer);
    const payload = writer.buffered();
    std.debug.assert(payload.len > 0);
    std.debug.assert(payload.len <= buffer.len);
    return payload;
}

fn encodeFooter(
    kid: []const u8,
    buffer: *[footer_size_max]u8,
) ![]const u8 {
    std.debug.assert(kid.len == paserk_id_size);
    std.debug.assert(std.mem.startsWith(u8, kid, paserk_id_prefix));
    var writer: std.Io.Writer = .fixed(buffer);
    try std.json.Stringify.value(Footer{ .kid = kid }, .{}, &writer);
    const footer = writer.buffered();
    std.debug.assert(footer.len > kid.len);
    std.debug.assert(footer.len <= buffer.len);
    return footer;
}

fn encodeToken(
    allocator: Allocator,
    signed: []const u8,
    footer: []const u8,
) Error![]u8 {
    if (signed.len > token_segment_size_max) return error.InternalFailure;
    if (footer.len > footer_size_max) return error.InternalFailure;
    const signed_size = std.base64.url_safe_no_pad.Encoder.calcSize(signed.len);
    const footer_size = std.base64.url_safe_no_pad.Encoder.calcSize(footer.len);
    const token_size = "v4.public.".len + signed_size + 1 + footer_size;
    if (token_size > token_size_max) return error.InternalFailure;

    const token = allocator.alloc(u8, token_size) catch return error.InternalFailure;
    errdefer allocator.free(token);
    const prefix = "v4.public.";
    @memcpy(token[0..prefix.len], prefix);
    const signed_start = prefix.len;
    const signed_end = signed_start + signed_size;
    _ = std.base64.url_safe_no_pad.Encoder.encode(
        token[signed_start..signed_end],
        signed,
    );
    token[signed_end] = '.';
    const footer_start = signed_end + 1;
    _ = std.base64.url_safe_no_pad.Encoder.encode(token[footer_start..], footer);
    std.debug.assert(footer_start + footer_size == token.len);
    return token;
}

fn parseTokenInto(token: []const u8, buffers: *TokenBuffers) Error!TokenParts {
    if (token.len > token_size_max) return error.InvalidToken;
    var iterator = std.mem.splitScalar(u8, token, '.');
    const version = iterator.next() orelse return error.InvalidToken;
    const purpose = iterator.next() orelse return error.InvalidToken;
    const signed_base64 = iterator.next() orelse return error.InvalidToken;
    const footer_base64 = iterator.next() orelse return error.InvalidToken;
    if (iterator.next() != null) return error.InvalidToken;
    if (!std.mem.eql(u8, version, "v4")) return error.InvalidToken;
    if (!std.mem.eql(u8, purpose, "public")) return error.InvalidToken;
    if (signed_base64.len == 0) return error.InvalidToken;
    if (footer_base64.len == 0) return error.InvalidToken;

    const signed = decodeBase64Url(
        signed_base64,
        &buffers.signed,
        &buffers.canonical,
    ) catch return error.InvalidToken;
    const footer = decodeBase64Url(
        footer_base64,
        &buffers.footer,
        &buffers.canonical,
    ) catch return error.InvalidToken;
    if (signed.len < Ed25519.Signature.encoded_length) return error.InvalidToken;
    std.debug.assert(signed.len <= buffers.signed.len);
    std.debug.assert(footer.len <= buffers.footer.len);
    return .{ .signed = signed, .footer = footer };
}

fn decodeBase64Url(
    input: []const u8,
    output: []u8,
    canonical: []u8,
) ![]const u8 {
    if (input.len == 0) return error.InvalidBase64;
    if (input.len > canonical.len) return error.InvalidBase64;
    const size = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(input) catch {
        return error.InvalidBase64;
    };
    if (size > output.len) return error.InvalidBase64;
    std.base64.url_safe_no_pad.Decoder.decode(output[0..size], input) catch {
        return error.InvalidBase64;
    };
    const encoded = std.base64.url_safe_no_pad.Encoder.encode(
        canonical[0..input.len],
        output[0..size],
    );
    if (!std.mem.eql(u8, input, encoded)) return error.InvalidBase64;
    std.debug.assert(size <= output.len);
    std.debug.assert(encoded.len == input.len);
    return output[0..size];
}

fn verifyFooter(
    allocator: Allocator,
    footer_json: []const u8,
    public_key: Ed25519.PublicKey,
) Error!void {
    const parsed = try parse_footer(allocator, footer_json);
    defer parsed.deinit();

    var expected_buffer: [paserk_id_size]u8 = undefined;
    const expected = paserkId(public_key, &expected_buffer);
    if (!std.mem.eql(u8, parsed.value.kid, expected)) return error.InvalidToken;
    std.debug.assert(parsed.value.kid.len == paserk_id_size);
    std.debug.assert(std.mem.startsWith(u8, parsed.value.kid, paserk_id_prefix));
}

fn parse_footer(allocator: Allocator, footer_json: []const u8) Error!std.json.Parsed(Footer) {
    return std.json.parseFromSlice(Footer, allocator, footer_json, .{
        .duplicate_field_behavior = .@"error",
        .ignore_unknown_fields = false,
        .max_value_len = footer_size_max,
        .allocate = .alloc_if_needed,
    }) catch |err| return map_token_error(err);
}

fn verifyClaims(
    allocator: Allocator,
    payload_json: []const u8,
    now: std.Io.Timestamp,
) Error!Claims {
    const parsed = try parse_claims(allocator, payload_json);
    errdefer parsed.deinit();

    const expiration = parsed.value.exp;
    if (now.nanoseconds >= expiration.deadline.nanoseconds) return error.InvalidToken;
    return .{
        .sub = parsed.value.sub,
        .exp = expiration.text,
        .deadline = expiration.deadline,
        .processor_grants = parsed.value.processor_grants.value,
        .parsed = parsed,
    };
}

fn parse_claims(allocator: Allocator, payload_json: []const u8) Error!std.json.Parsed(ParsedClaims) {
    if (payload_json.len > payload_size_max) return error.InvalidToken;
    const parsed = std.json.parseFromSlice(ParsedClaims, allocator, payload_json, .{
        .duplicate_field_behavior = .@"error",
        .ignore_unknown_fields = false,
        .max_value_len = payload_size_max,
        .allocate = .alloc_always,
    }) catch |err| return map_token_error(err);
    errdefer parsed.deinit();
    validateSubject(parsed.value.sub) catch return error.InvalidToken;
    return parsed;
}

fn format_expiration(seconds: i64, buffer: *[expiration_utc_size]u8) error{InvalidTtl}![]const u8 {
    const days = @divFloor(seconds, epoch.secs_per_day) + days_at_unix_epoch;
    if (days < 0 or days >= days_before_year(10_000)) return error.InvalidTtl;

    const years_per_cycle = 400;
    const days_per_cycle = days_before_year(years_per_cycle);
    const cycle_start_year: u16 = @intCast(@divTrunc(days, days_per_cycle) * years_per_cycle);
    var day = @mod(days, days_per_cycle);
    var year = cycle_start_year;
    while (year < cycle_start_year + years_per_cycle) : (year += 1) {
        const days_in_year = epoch.getDaysInYear(year);
        if (day < days_in_year) break;
        day -= days_in_year;
    }
    std.debug.assert(year < cycle_start_year + years_per_cycle);
    std.debug.assert(day < epoch.getDaysInYear(year));
    const year_day = epoch.YearAndDay{ .year = year, .day = @intCast(day) };
    const date = year_day.calculateMonthDay();
    const time = epoch.DaySeconds{ .secs = @intCast(@mod(seconds, epoch.secs_per_day)) };
    const result = std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year,
        date.month.numeric(),
        date.day_index + 1,
        time.getHoursIntoDay(),
        time.getMinutesIntoHour(),
        time.getSecondsIntoMinute(),
    }) catch unreachable;
    std.debug.assert(result.len == buffer.len);
    return result;
}

pub fn parse_expiration(text: []const u8) error{InvalidToken}!Expiration {
    if (text.len < expiration_utc_size) return error.InvalidToken;
    if (text[4] != '-' or text[7] != '-' or text[10] != 'T' or
        text[13] != ':' or text[16] != ':') return error.InvalidToken;

    const year = try parse_decimal(text[0..4]);
    const month = try parse_decimal(text[5..7]);
    const day = try parse_decimal(text[8..10]);
    const hour = try parse_decimal(text[11..13]);
    const minute = try parse_decimal(text[14..16]);
    const second = try parse_decimal(text[17..19]);
    if (month == 0 or month > 12) return error.InvalidToken;
    if (day == 0 or day > epoch.getDaysInMonth(year, @fromBackingInt(@as(u4, @intCast(month))))) {
        return error.InvalidToken;
    }
    if (hour > 23 or minute > 59 or second > 59) return error.InvalidToken;

    var offset_index: usize = 19;
    var fraction_ns: i64 = 0;
    var fraction: []const u8 = "";
    var round_up = false;
    if (text[offset_index] == '.') {
        offset_index += 1;
        var place: i64 = std.time.ns_per_s;
        while (offset_index < text.len and std.ascii.isDigit(text[offset_index])) {
            const digit = text[offset_index] - '0';
            place = @divTrunc(place, 10);
            fraction_ns += digit * place;
            round_up = round_up or (place == 0 and digit != 0);
            offset_index += 1;
        }
        if (offset_index == 20) return error.InvalidToken;
        fraction = std.mem.trimEnd(u8, text[20..offset_index], "0");
    }
    const offset_seconds = try parse_offset(text[offset_index..]);
    var days = days_before_year(year) - days_at_unix_epoch + day - 1;
    for (1..month) |earlier_month| {
        days += epoch.getDaysInMonth(year, @fromBackingInt(@as(u4, @intCast(earlier_month))));
    }
    const seconds = days * epoch.secs_per_day + @as(i64, hour) * std.time.s_per_hour +
        @as(i64, minute) * std.time.s_per_min + second - offset_seconds;
    const floor_ns = @as(i96, seconds) * std.time.ns_per_s + fraction_ns;
    return .{
        .text = text,
        .fraction = fraction,
        .floor_ns = floor_ns,
        // The first clock tick at or after the signed instant may be in the next second.
        .deadline = .fromNanoseconds(floor_ns + @intFromBool(round_up)),
    };
}

fn parse_offset(text: []const u8) error{InvalidToken}!i64 {
    if (std.mem.eql(u8, text, "Z")) return 0;
    if (text.len != 6 or text[3] != ':') return error.InvalidToken;
    if (text[0] != '+' and text[0] != '-') return error.InvalidToken;
    const hour = try parse_decimal(text[1..3]);
    const minute = try parse_decimal(text[4..6]);
    if (hour > 23 or minute > 59) return error.InvalidToken;
    const seconds = @as(i64, hour) * std.time.s_per_hour + @as(i64, minute) * std.time.s_per_min;
    return if (text[0] == '+') seconds else -seconds;
}

fn parse_decimal(text: []const u8) error{InvalidToken}!u16 {
    std.debug.assert(text.len == 2 or text.len == 4);
    var value: u16 = 0;
    for (text) |character| {
        if (!std.ascii.isDigit(character)) return error.InvalidToken;
        value = value * 10 + (character - '0');
    }
    return value;
}

fn days_before_year(year: i64) i64 {
    std.debug.assert(year >= 0);
    std.debug.assert(year <= 10_000);
    // Count leap years in [0, year), including year zero in the Gregorian cycle.
    const leap_days = @divTrunc(year + 3, 4) - @divTrunc(year + 99, 100) +
        @divTrunc(year + 399, 400);
    return year * 365 + leap_days;
}

fn map_token_error(err: anyerror) Error {
    if (err == error.OutOfMemory) return error.InternalFailure;
    return error.InvalidToken;
}

test "key generation encoding decoding and wiping preserve matching material" {
    var random = std.Random.DefaultPrng.init(0x4b455947454e);
    var key_pair: Ed25519.KeyPair = undefined;
    try generateKeyPair(random.random(), &key_pair);
    defer wipeSecretKey(&key_pair.secret_key);

    var private_buffer: [private_key_base64_size]u8 = undefined;
    defer std.crypto.secureZero(u8, &private_buffer);
    var public_buffer: [public_key_base64_size]u8 = undefined;
    const private_encoded = encodePrivateKey(&key_pair.secret_key, &private_buffer);
    const public_encoded = encodePublicKey(key_pair.public_key, &public_buffer);
    var secret_key = try decodePrivateKey(private_encoded);
    defer wipeSecretKey(&secret_key);
    const public_key = try decodePublicKey(public_encoded);

    try std.testing.expectEqualSlices(
        u8,
        &secret_key.publicKeyBytes(),
        &public_key.toBytes(),
    );
    wipeSecretKey(&secret_key);
    try std.testing.expectEqualSlices(
        u8,
        &(@as([Ed25519.SecretKey.encoded_length]u8, @splat(0))),
        &secret_key.bytes,
    );
}

test "private and public key decoding rejects malformed configuration" {
    var key_pair = testKeyPair(0x42);
    defer wipeSecretKey(&key_pair.secret_key);
    var private_buffer: [private_key_base64_size]u8 = undefined;
    defer std.crypto.secureZero(u8, &private_buffer);
    var public_buffer: [public_key_base64_size]u8 = undefined;
    const private_encoded = encodePrivateKey(&key_pair.secret_key, &private_buffer);
    const public_encoded = encodePublicKey(key_pair.public_key, &public_buffer);

    try std.testing.expectError(
        error.InvalidKey,
        decodePrivateKey(private_encoded[0 .. private_encoded.len - 1]),
    );
    try std.testing.expectError(
        error.InvalidKey,
        decodePublicKey(public_encoded[0 .. public_encoded.len - 1]),
    );
    private_buffer[0] = '!';
    public_buffer[0] = '!';
    try std.testing.expectError(error.InvalidKey, decodePrivateKey(&private_buffer));
    try std.testing.expectError(error.InvalidKey, decodePublicKey(&public_buffer));

    var mismatched_bytes = key_pair.secret_key.toBytes();
    defer std.crypto.secureZero(u8, &mismatched_bytes);
    mismatched_bytes[mismatched_bytes.len - 1] ^= 1;
    _ = std.base64.standard.Encoder.encode(&private_buffer, &mismatched_bytes);
    try std.testing.expectError(error.InvalidKey, decodePrivateKey(&private_buffer));
}

test "v4.public issuance and verification return validated claims" {
    var key_pair = testKeyPair(0x31);
    defer wipeSecretKey(&key_pair.secret_key);
    var random = std.Random.DefaultPrng.init(0x4953535545);
    const token = try issue(
        std.testing.allocator,
        random.random(),
        &key_pair.secret_key,
        .{
            .subject = "alice",
            .now = 1000,
            .ttl_seconds = 60,
        },
    );
    defer std.testing.allocator.free(token);
    try std.testing.expect(std.mem.startsWith(u8, token, "v4.public."));

    var claims = try verify(
        std.testing.allocator,
        token,
        key_pair.public_key,
        testing.timestamp(1000),
    );
    defer claims.deinit();
    try std.testing.expectEqualStrings("alice", claims.sub);
    try std.testing.expectEqualStrings("1970-01-01T00:17:40Z", claims.exp);
    try std.testing.expectEqual(testing.timestamp(1060), claims.deadline);
}

test "v4.public verification accepts whitespace and rejects expired tokens" {
    var key_pair = testKeyPair(0x23);
    defer wipeSecretKey(&key_pair.secret_key);
    var random = std.Random.DefaultPrng.init(0x5748495445);
    const token = try issue(
        std.testing.allocator,
        random.random(),
        &key_pair.secret_key,
        .{
            .subject = "a",
            .now = 1000,
            .ttl_seconds = 100,
        },
    );
    defer std.testing.allocator.free(token);
    const whitespace_token = try std.fmt.allocPrint(
        std.testing.allocator,
        " \t{s}\r\n",
        .{token},
    );
    defer std.testing.allocator.free(whitespace_token);

    var claims = try verify(
        std.testing.allocator,
        whitespace_token,
        key_pair.public_key,
        testing.timestamp(1099),
    );
    claims.deinit();
    try std.testing.expectError(
        error.InvalidToken,
        verify(std.testing.allocator, token, key_pair.public_key, testing.timestamp(1100)),
    );
}

test "v4.public verification normalizes RFC 3339 offsets and expires on the first clock tick" {
    var key_pair = testKeyPair(0x67);
    defer wipeSecretKey(&key_pair.secret_key);
    const cases = [_]struct { exp: []const u8, deadline_ns: i96 }{
        .{ .exp = "2029-12-31T23:30:00-00:30", .deadline_ns = 1_893_456_000_000_000_000 },
        .{ .exp = "2030-01-01T05:45:00+05:45", .deadline_ns = 1_893_456_000_000_000_000 },
        .{ .exp = "2000-02-29T00:00:00-00:00", .deadline_ns = 951_782_400_000_000_000 },
        .{ .exp = "1970-01-01T00:29:59.5+00:30", .deadline_ns = -500_000_000 },
        .{ .exp = "1970-01-01T00:00:00.123456789Z", .deadline_ns = 123_456_789 },
        .{ .exp = "1970-01-01T00:00:00.123456789000Z", .deadline_ns = 123_456_789 },
        .{ .exp = "1970-01-01T00:00:00.123456789001Z", .deadline_ns = 123_456_790 },
        .{ .exp = "1970-01-01T00:00:00.999999999001Z", .deadline_ns = 1_000_000_000 },
    };
    for (cases) |case| {
        var buffer: [payload_size_max]u8 = undefined;
        const payload = try std.fmt.bufPrint(
            &buffer,
            "{{\"sub\":\"a\",\"exp\":\"{s}\"}}",
            .{case.exp},
        );
        const token = try testing.sign_token(&key_pair, payload);
        defer std.testing.allocator.free(token);

        const deadline: std.Io.Timestamp = .fromNanoseconds(case.deadline_ns);
        var claims = try verify(
            std.testing.allocator,
            token,
            key_pair.public_key,
            .fromNanoseconds(case.deadline_ns - 1),
        );
        defer claims.deinit();
        try std.testing.expectEqualStrings(case.exp, claims.exp);
        try std.testing.expectEqual(deadline, claims.deadline);
        try std.testing.expectError(
            error.InvalidToken,
            verify(std.testing.allocator, token, key_pair.public_key, deadline),
        );
    }
}

test "v4.public verification rejects malformed RFC 3339 dates and offsets" {
    var key_pair = testKeyPair(0x68);
    defer wipeSecretKey(&key_pair.secret_key);
    const invalid = [_][]const u8{
        "2030-00-01T00:00:00Z",
        "2030-13-01T00:00:00Z",
        "2030-01-00T00:00:00Z",
        "2030-04-31T00:00:00Z",
        "2030-02-29T00:00:00Z",
        "2100-02-29T00:00:00Z",
        "2030-01-01T24:00:00Z",
        "2030-01-01T00:60:00Z",
        "2030-06-30T23:59:60Z",
        "2030-01-01t00:00:00Z",
        "2030-01-01T00:00:00z",
        "2030-01-01 00:00:00Z",
        "2030-01-01T00:00:00",
        "2030-01-01T00:00:00.Z",
        "2030-01-01T00:00:00,5Z",
        "2030-01-01T00:00:00.001",
        "2030-01-01T00:00:00+24:00",
        "2030-01-01T00:00:00-00:60",
        "2030-01-01T00:00:00+05:5x",
        "2030-01-01T00:00:00+05",
        "2030-01-01T00:00:00+0545",
        "2030-01-01T00:00:00+05:45Z",
        "+030-01-01T00:00:00Z",
        "10000-01-01T00:00:00Z",
    };
    for (invalid) |exp| {
        var buffer: [payload_size_max]u8 = undefined;
        const payload = try std.fmt.bufPrint(&buffer, "{{\"sub\":\"a\",\"exp\":\"{s}\"}}", .{exp});
        const token = try testing.sign_token(&key_pair, payload);
        defer std.testing.allocator.free(token);
        try std.testing.expectError(
            error.InvalidToken,
            verify(std.testing.allocator, token, key_pair.public_key, .zero),
        );
    }
}

test "v4.public issuance represents four-digit UTC years and rejects dates outside them" {
    var key_pair = testKeyPair(0x69);
    defer wipeSecretKey(&key_pair.secret_key);
    const cases = [_]struct { seconds: i64, exp: []const u8 }{
        .{ .seconds = -62_167_219_200, .exp = "0000-01-01T00:00:00Z" },
        .{ .seconds = -1, .exp = "1969-12-31T23:59:59Z" },
        .{ .seconds = 951_782_400, .exp = "2000-02-29T00:00:00Z" },
        .{ .seconds = 1_893_456_000, .exp = "2030-01-01T00:00:00Z" },
        .{ .seconds = 253_402_300_799, .exp = "9999-12-31T23:59:59Z" },
    };
    for (cases) |case| {
        const now = case.seconds - 1;
        const token = try testIssue(&key_pair, "a", now, 1);
        defer std.testing.allocator.free(token);
        var claims = try verify(
            std.testing.allocator,
            token,
            key_pair.public_key,
            testing.timestamp(now),
        );
        defer claims.deinit();
        try std.testing.expectEqualStrings(case.exp, claims.exp);
        try std.testing.expectEqual(testing.timestamp(case.seconds), claims.deadline);
    }
    try std.testing.expectError(error.InvalidTtl, testIssue(&key_pair, "a", -62_167_219_202, 1));
    try std.testing.expectError(error.InvalidTtl, testIssue(&key_pair, "a", 253_402_300_799, 1));
}

test "v4.public verification rejects wrong keys signatures and token structures" {
    var key_pair = testKeyPair(0x11);
    defer wipeSecretKey(&key_pair.secret_key);
    var wrong_key_pair = testKeyPair(0x12);
    defer wipeSecretKey(&wrong_key_pair.secret_key);
    const token = try testIssue(&key_pair, "a", 1000, 100);
    defer std.testing.allocator.free(token);

    try std.testing.expectError(
        error.InvalidToken,
        verify(std.testing.allocator, token, wrong_key_pair.public_key, testing.timestamp(1000)),
    );
    const mutated = try std.testing.allocator.dupe(u8, token);
    defer std.testing.allocator.free(mutated);
    const mutation_index = "v4.public.".len;
    mutated[mutation_index] = if (mutated[mutation_index] == 'A') 'B' else 'A';
    try std.testing.expectError(
        error.InvalidToken,
        verify(std.testing.allocator, mutated, key_pair.public_key, testing.timestamp(1000)),
    );

    const malformed = [_][]const u8{
        "",
        "v4.public.abc",
        "v4.public..abc",
        "v4.public.abc.",
        "v4.public.abc.def.extra",
        "v3.public.abc.def",
        "v4.local.abc.def",
        "v4.public.!.Zg",
        "v4.public.Zg.!",
        "first second",
    };
    for (malformed) |value| {
        try std.testing.expectError(
            error.InvalidToken,
            verify(std.testing.allocator, value, key_pair.public_key, testing.timestamp(1000)),
        );
    }
}

test "v4.public verification rejects invalid footers" {
    var key_pair = testKeyPair(0x52);
    defer wipeSecretKey(&key_pair.secret_key);
    const footers = [_][]const u8{
        "{}",
        "{\"kid\":\"wrong\"}",
        "{\"kid\":1}",
        "{\"kid\":\"a\",\"kid\":\"b\"}",
        "{\"kid\":\"a\",\"extra\":true}",
        "not-json",
    };
    for (footers) |footer| {
        const token = try signTestToken(
            &key_pair,
            "{\"sub\":\"a\",\"exp\":\"1970-01-01T00:18:20Z\"}",
            footer,
        );
        defer std.testing.allocator.free(token);
        try std.testing.expectError(
            error.InvalidToken,
            verify(std.testing.allocator, token, key_pair.public_key, testing.timestamp(1000)),
        );
    }
}

test "verified Processor Grants preserve signed JSON and explicit null" {
    var key_pair = testKeyPair(0x63);
    defer wipeSecretKey(&key_pair.secret_key);
    var footer_buffer: [footer_size_max]u8 = undefined;
    const footer = testFooter(key_pair.public_key, &footer_buffer);
    const values = [_][]const u8{ "[true,{\"n\":1.234567890123456789e100}]", "null" };
    for (values) |value| {
        const payload = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"sub\":\"a\",\"exp\":\"1970-01-01T00:18:20Z\",\"processor_grants\":{s}}}",
            .{value},
        );
        defer std.testing.allocator.free(payload);
        const token = try signTestToken(&key_pair, payload, footer);
        defer std.testing.allocator.free(token);
        var claims = try verify(
            std.testing.allocator,
            token,
            key_pair.public_key,
            testing.timestamp(1000),
        );
        defer claims.deinit();
        var buffer: [payload_size_max + 1]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try writeClaims(&writer, &claims);
        try std.testing.expectEqualStrings(payload, std.mem.trimEnd(u8, writer.buffered(), "\n"));
        try std.testing.expectError(
            error.InvalidToken,
            verify(std.testing.allocator, token, key_pair.public_key, testing.timestamp(1100)),
        );
    }
}

test "verification enforces the 512 byte signed payload boundary with Processor Grants" {
    var key_pair = testKeyPair(0x64);
    defer wipeSecretKey(&key_pair.secret_key);
    var footer_buffer: [footer_size_max]u8 = undefined;
    const footer = testFooter(key_pair.public_key, &footer_buffer);
    const prefix = "{\"sub\":\"a\",\"exp\":\"1970-01-01T00:18:20Z\",\"processor_grants\":\"";
    const suffix = "\"}";
    const size = payload_size_max - prefix.len - suffix.len;
    const grants = &@as([size]u8, @splat('x'));
    const token = try signTestToken(&key_pair, prefix ++ grants ++ suffix, footer);
    defer std.testing.allocator.free(token);
    var claims = try verify(
        std.testing.allocator,
        token,
        key_pair.public_key,
        testing.timestamp(1000),
    );
    defer claims.deinit();
    try std.testing.expectEqualStrings(grants, claims.processor_grants.?.string);

    const oversized = try signTestToken(&key_pair, prefix ++ grants ++ "x" ++ suffix, footer);
    defer std.testing.allocator.free(oversized);
    try std.testing.expectError(
        error.InvalidToken,
        verify(std.testing.allocator, oversized, key_pair.public_key, testing.timestamp(1000)),
    );
}

test "verification accepts fractional digits through the signed payload limit" {
    var key_pair = testKeyPair(0x6a);
    defer wipeSecretKey(&key_pair.secret_key);
    const prefix = "{\"sub\":\"a\",\"exp\":\"1970-01-01T00:00:00.";
    const suffix = "1Z\"}";
    const zeros = &@as([payload_size_max - prefix.len - suffix.len]u8, @splat('0'));
    const token = try testing.sign_token(&key_pair, prefix ++ zeros ++ suffix);
    defer std.testing.allocator.free(token);
    var claims = try verify(std.testing.allocator, token, key_pair.public_key, .zero);
    defer claims.deinit();
    try std.testing.expectEqual(std.Io.Timestamp.fromNanoseconds(1), claims.deadline);

    const oversized = try testing.sign_token(&key_pair, prefix ++ zeros ++ "0" ++ suffix);
    defer std.testing.allocator.free(oversized);
    try std.testing.expectError(
        error.InvalidToken,
        verify(std.testing.allocator, oversized, key_pair.public_key, .zero),
    );
}

test "v4.public verification rejects invalid claims" {
    var key_pair = testKeyPair(0x62);
    defer wipeSecretKey(&key_pair.secret_key);
    var footer_buffer: [footer_size_max]u8 = undefined;
    const footer = testFooter(key_pair.public_key, &footer_buffer);
    const future_exp = "\"1970-01-01T00:18:20Z\"";
    const invalid_payloads = [_][]const u8{
        "{}",
        "{\"exp\":" ++ future_exp ++ "}",
        "{\"sub\":\"a\"}",
        "{\"sub\":\"a\",\"sub\":\"b\",\"exp\":" ++ future_exp ++ "}",
        "{\"sub\":\"a\",\"exp\":" ++ future_exp ++ ",\"exp\":" ++ future_exp ++ "}",
        "{\"sub\":\"a\",\"exp\":" ++ future_exp ++ ",\"extra\":true}",
        "{\"sub\":\"a\",\"exp\":" ++ future_exp ++
            ",\"processor_grants\":true,\"processor_grants\":null}",
        "{\"sub\":\"a\",\"exp\":" ++ future_exp ++
            ",\"processor_grants\":[{\"x\":1,\"\\u0078\":2}]}",
        "{\"sub\":1,\"exp\":" ++ future_exp ++ "}",
        "{\"sub\":\"a\",\"exp\":\"1100\"}",
        "{\"sub\":\"a\",\"exp\":1100}",
        "{\"sub\":\"a\",\"exp\":1100.0}",
        "{\"sub\":\"a\",\"exp\":null}",
        "{\"sub\":\"a\",\"exp\":true}",
        "{\"sub\":\"a\",\"exp\":[]}",
        "{\"sub\":\"a\",\"exp\":{}}",
        "{\"sub\":\"\",\"exp\":" ++ future_exp ++ "}",
        "{\"sub\":\"a\",\"exp\":\"1970-01-01T00:16:40Z\"}",
        "{\"sub\":\"a\",\"exp\":\"1970-01-01T00:16:39Z\"}",
        "{\"sub\":\"" ++ (&@as([65]u8, @splat('a'))) ++ "\",\"exp\":" ++ future_exp ++ "}",
        "{\"sub\":\"" ++ std.mem.asBytes(&@as([32][2]u8, @splat("é".*))) ++
            "a\",\"exp\":" ++ future_exp ++ "}",
    };
    for (invalid_payloads) |payload| {
        const token = try signTestToken(&key_pair, payload, footer);
        defer std.testing.allocator.free(token);
        try std.testing.expectError(
            error.InvalidToken,
            verify(std.testing.allocator, token, key_pair.public_key, testing.timestamp(1000)),
        );
    }
}

test "subject TTL and token bounds are enforced" {
    const valid_subjects = [_][]const u8{
        &@as([subject_size_max]u8, @splat('a')),
        std.mem.asBytes(&@as([subject_size_max / 2][2]u8, @splat("é".*))),
    };
    for (valid_subjects) |subject| try validateSubject(subject);
    const invalid_subjects = [_][]const u8{
        "",
        &@as([subject_size_max + 1]u8, @splat('a')),
        (std.mem.asBytes(&@as([subject_size_max / 2][2]u8, @splat("é".*)))) ++ "a",
        "\xff",
    };
    for (invalid_subjects) |subject| {
        try std.testing.expectError(error.InvalidSubject, validateSubject(subject));
    }

    var key_pair = testKeyPair(0x74);
    defer wipeSecretKey(&key_pair.secret_key);
    var random = std.Random.DefaultPrng.init(0x424f554e4453);
    try std.testing.expectError(
        error.InvalidTtl,
        issue(
            std.testing.allocator,
            random.random(),
            &key_pair.secret_key,
            .{ .subject = "a", .now = 1, .ttl_seconds = 0 },
        ),
    );
    try std.testing.expectError(
        error.InvalidTtl,
        issue(
            std.testing.allocator,
            random.random(),
            &key_pair.secret_key,
            .{
                .subject = "a",
                .now = 1,
                .ttl_seconds = std.math.maxInt(i64),
            },
        ),
    );
    try std.testing.expectError(
        error.InvalidToken,
        verify(
            std.testing.allocator,
            &@as([token_size_max + 1]u8, @splat('a')),
            key_pair.public_key,
            testing.timestamp(1000),
        ),
    );
}

test "PASERK k4.pid matches the official public key example" {
    const public_paserk_data = "cHFyc3R1dnd4eXp7fH1-f4CBgoOEhYaHiImKi4yNjo8";
    var public_bytes: [Ed25519.PublicKey.encoded_length]u8 = undefined;
    try std.base64.url_safe_no_pad.Decoder.decode(&public_bytes, public_paserk_data);
    const public_key = try Ed25519.PublicKey.fromBytes(public_bytes);
    var buffer: [paserk_id_size]u8 = undefined;
    const actual = paserkId(public_key, &buffer);
    try std.testing.expectEqualStrings(
        "k4.pid.9ShR3xc8-qVJ_di0tc9nx0IDIqbatdeM2mqLFBJsKRHs",
        actual,
    );
}

test "PASETO V4.local dependency compatibility" {
    const key = "0123456789abcdef0123456789abcdef";
    const message = "zig-paseto compatibility";
    const footer = "kid=integration-test";
    const implicit = "fixture assertion";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var encoder = implementation.V4Local.init(allocator);
    defer encoder.deinit();
    try encoder.withMessage(message);
    try encoder.withFooter(footer);
    try encoder.withImplicit(implicit);

    var random = std.Random.DefaultPrng.init(0x4c4f43414c);
    encoder.withRandom(random.random());
    const token = try encoder.encode(key);
    defer allocator.free(token);
    try std.testing.expect(std.mem.startsWith(u8, token, "v4.local."));

    var decoder = implementation.V4Local.init(allocator);
    defer decoder.deinit();
    try decoder.withImplicit(implicit);
    try decoder.decode(token, key);
    try std.testing.expectEqualStrings(message, decoder.message);
    try std.testing.expectEqualStrings(footer, decoder.footer);
    try std.testing.expectEqualStrings(implicit, decoder.implicit);
}

test "PASETO V4.local rejects invalid key sizes" {
    const key = "0123456789abcdef0123456789abcdef";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var encoder = implementation.V4Local.init(allocator);
    defer encoder.deinit();
    var random = std.Random.DefaultPrng.init(0x4b455953);
    encoder.withRandom(random.random());
    try std.testing.expectError(
        error.PasetoInvalidKeySize,
        encoder.encode(key[0 .. key.len - 1]),
    );
    try std.testing.expectError(
        error.PasetoInvalidKeySize,
        encoder.encode(key ++ "x"),
    );
}

test "PASETO V4.local rejects authenticated mutations" {
    const key = "0123456789abcdef0123456789abcdef";
    const implicit = "fixture assertion";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var encoder = implementation.V4Local.init(allocator);
    defer encoder.deinit();
    try encoder.withMessage("zig-paseto compatibility");
    try encoder.withImplicit(implicit);
    var random = std.Random.DefaultPrng.init(0x4d5554415445);
    encoder.withRandom(random.random());
    const token = try encoder.encode(key);
    defer allocator.free(token);
    const mutated = try allocator.dupe(u8, token);
    defer allocator.free(mutated);
    mutated["v4.local.".len] = if (mutated["v4.local.".len] == 'A') 'B' else 'A';

    var decoder = implementation.V4Local.init(allocator);
    defer decoder.deinit();
    try decoder.withImplicit(implicit);
    try std.testing.expectError(
        error.PasetoInvalidPreAuthenticationHeader,
        decoder.decode(mutated, key),
    );
}

test "PASETO V4.local rejects the wrong implicit assertion" {
    const key = "0123456789abcdef0123456789abcdef";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var encoder = implementation.V4Local.init(allocator);
    defer encoder.deinit();
    try encoder.withMessage("zig-paseto compatibility");
    try encoder.withImplicit("fixture assertion");
    var random = std.Random.DefaultPrng.init(0x494d504c49434954);
    encoder.withRandom(random.random());
    const token = try encoder.encode(key);
    defer allocator.free(token);

    var decoder = implementation.V4Local.init(allocator);
    defer decoder.deinit();
    try decoder.withImplicit("different assertion");
    try std.testing.expectError(
        error.PasetoInvalidPreAuthenticationHeader,
        decoder.decode(token, key),
    );
}

fn testKeyPair(seed_byte: u8) Ed25519.KeyPair {
    const seed = @as([Ed25519.KeyPair.seed_length]u8, @splat(seed_byte));
    const key_pair = Ed25519.KeyPair.generateDeterministic(seed) catch unreachable;
    std.debug.assert(key_pair.secret_key.toBytes().len == Ed25519.SecretKey.encoded_length);
    std.debug.assert(key_pair.public_key.toBytes().len == Ed25519.PublicKey.encoded_length);
    return key_pair;
}

fn testIssue(
    key_pair: *const Ed25519.KeyPair,
    subject: []const u8,
    now: i64,
    ttl_seconds: i64,
) ![]u8 {
    var random = std.Random.DefaultPrng.init(0x5445535449535355);
    return issue(
        std.testing.allocator,
        random.random(),
        &key_pair.secret_key,
        .{
            .subject = subject,
            .now = now,
            .ttl_seconds = ttl_seconds,
        },
    );
}

fn testFooter(
    public_key: Ed25519.PublicKey,
    buffer: *[footer_size_max]u8,
) []const u8 {
    var kid_buffer: [paserk_id_size]u8 = undefined;
    const kid = paserkId(public_key, &kid_buffer);
    const footer = encodeFooter(kid, buffer) catch unreachable;
    std.debug.assert(footer.len > kid.len);
    std.debug.assert(footer.len <= footer_size_max);
    return footer;
}

pub const testing = struct {
    pub fn timestamp(seconds: i64) std.Io.Timestamp {
        return .fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s);
    }

    pub fn sign_token(key_pair: *const Ed25519.KeyPair, payload: []const u8) ![]u8 {
        var footer_buffer: [footer_size_max]u8 = undefined;
        return signTestToken(key_pair, payload, testFooter(key_pair.public_key, &footer_buffer));
    }
};

fn signTestToken(
    key_pair: *const Ed25519.KeyPair,
    payload: []const u8,
    footer: []const u8,
) ![]u8 {
    var random = std.Random.DefaultPrng.init(0x5349474e54455354);
    const encoder = implementation.v4_public.V4Public.init(std.testing.allocator);
    const signed = try encoder.encode(
        random.random(),
        payload,
        key_pair.secret_key,
        footer,
        "",
    );
    defer std.testing.allocator.free(signed);
    // Build signed fixtures independently of the production size checks.
    const base64 = std.base64.url_safe_no_pad.Encoder;
    var signed_buffer: [base64.calcSize(token_segment_size_max + 1)]u8 = undefined;
    var footer_buffer: [base64.calcSize(footer_size_max)]u8 = undefined;
    return std.fmt.allocPrint(std.testing.allocator, "v4.public.{s}.{s}", .{
        base64.encode(&signed_buffer, signed),
        base64.encode(&footer_buffer, footer),
    });
}
