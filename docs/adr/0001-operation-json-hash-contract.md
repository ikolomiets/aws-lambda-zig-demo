# Use one operation model and a fixed JSON hash contract

Use one `Operation` model for input, output, and DynamoDB persistence so that invariants are defined
once while each view admits only its own fields. `Operation.tenant` is required server-owned
metadata: Lambda derives it only from the verified PASETO `sub` claim, while the persistence
`create` command accepts it only through `--tenant`. Caller-supplied Operation JSON cannot set it.
Intake and the persistence CLI generate a nonzero Internal ULID before the conditional create.
`Operation.internal_ulid` is a `u128` with zero representing an unassigned value. DynamoDB stores
the winning value in `internal_ulid` as a canonical uppercase ULID string. Matching retries use
that value, and the public input and output views expose only the Operation UUID as an identifier.
The operation hash is always BLAKE3-256 of the compact Zig 0.16 `std.json.Value` serialization of
the fixed-order envelope
`{"tenant":<JSON-encoded-tenant>,"name":<JSON-encoded-name>,"body":<normalized-body>}`. This
normalization deliberately is not RFC 8785 canonical JSON: insignificant whitespace and equivalent
string escapes compare equally, but object key order is retained and therefore affects the hash.

`Operation.body` and `Operation.result` are optional `std.json.Value` fields owned, together with
their nested strings and collections, by the caller's lifetime arena. Input bodies and terminal
results are parsed once with duplicate-key rejection and owned strings. Hashing and the Operation
JSON writer serialize those Values directly. The writer preserves `body` whenever the in-memory view
contains it. DynamoDB omits `body`, so persisted output views remain bodyless, and stores a terminal
`result` as the compact Value serialization in an `S` attribute; reads accept only an exact compact
reserialization no larger than 98,304 bytes (96 KiB).

The reference envelope
`{"tenant":"tenant-a","name":"echo","body":{"message":"hello","count":2}}` has lowercase
digest `d271e3bd560113d2b82e42dfc46be33fb90b43d7f4b12114f3da4888eae445d4`. Tenant is therefore part
of idempotency identity. UUIDs remain globally scoped: reusing a UUID under another tenant produces
a different hash and an Operation conflict. Query reads by the global UUID and then requires the
stored tenant to match the verified PASETO subject; missing and cross-tenant items share one `404`
response. This authorization boundary does not introduce tenant-scoped table keys. Changing the
shared model, hash algorithm, envelope, or normalization rules requires an explicit schema migration
or a new versioned contract.


Processor transport is now a separate minimal message contract, as recorded in
[Minimal processor messages](0003-minimal-processor-messages.md). This changes queued wire views,
not the persisted Operation schema or the original-input hash algorithm.
