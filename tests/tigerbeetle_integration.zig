const std = @import("std");
const tigerbeetle = @import("tigerbeetle");
const c = @import("tigerbeetle_c");
const seat = @import("seat_reservation");
const messages = @import("processor_message");
const native = @import("tiger_beetle_processor");

const assert = std.debug.assert;

const cluster_id: u128 = 0;
const cluster_addresses_default = "127.0.0.1:3000";
const ledger: u32 = 7101;
const account_code: u16 = 1;
const transfer_code: u16 = 1;
const transfer_amount: u128 = 10;
const linked_transfer_amount_total: u128 = transfer_amount * 2;
const unique_id_count = 21;

fn fresh_base_id() !u128 {
    var bytes: [16]u8 = undefined;
    try std.Io.randomSecure(std.testing.io, &bytes);
    const random = std.mem.readInt(u128, &bytes, .little);
    return (random | (@as(u128, 1) << 127)) & ~@as(u128, 0xffff);
}

const TestNamespace = struct {
    base: u128,

    fn init() !TestNamespace {
        return .{ .base = try fresh_base_id() };
    }

    fn id(namespace: TestNamespace, offset: u16) u128 {
        assert(offset != std.math.maxInt(u16));
        const result = namespace.base + offset;
        assert(result != 0);
        assert(result != std.math.maxInt(u128));
        return result;
    }
};

const account_linked_flag: u16 = @intCast(c.TB_ACCOUNT_LINKED);
const account_created: u32 = @intCast(c.TB_CREATE_ACCOUNT_CREATED);
const account_exists: u32 = @intCast(c.TB_CREATE_ACCOUNT_EXISTS);
const account_linked_event_failed: u32 = @intCast(
    c.TB_CREATE_ACCOUNT_LINKED_EVENT_FAILED,
);
const account_linked_event_chain_open: u32 = @intCast(
    c.TB_CREATE_ACCOUNT_LINKED_EVENT_CHAIN_OPEN,
);
const account_ledger_must_not_be_zero: u32 = @intCast(
    c.TB_CREATE_ACCOUNT_LEDGER_MUST_NOT_BE_ZERO,
);
const transfer_linked_flag: u16 = @intCast(c.TB_TRANSFER_LINKED);
const transfer_created: u32 = @intCast(c.TB_CREATE_TRANSFER_CREATED);
const transfer_exists: u32 = @intCast(c.TB_CREATE_TRANSFER_EXISTS);
const transfer_linked_event_failed: u32 = @intCast(
    c.TB_CREATE_TRANSFER_LINKED_EVENT_FAILED,
);
const transfer_linked_event_chain_open: u32 = @intCast(
    c.TB_CREATE_TRANSFER_LINKED_EVENT_CHAIN_OPEN,
);
const debit_account_not_found: u32 = @intCast(
    c.TB_CREATE_TRANSFER_DEBIT_ACCOUNT_NOT_FOUND,
);

comptime {
    assert(c.TB_ACCOUNT_LINKED > 0);
    assert(c.TB_ACCOUNT_LINKED <= std.math.maxInt(u16));
    assert(c.TB_CREATE_ACCOUNT_CREATED <= std.math.maxInt(u32));
    assert(c.TB_CREATE_ACCOUNT_EXISTS <= std.math.maxInt(u32));
    assert(c.TB_CREATE_ACCOUNT_LINKED_EVENT_FAILED <= std.math.maxInt(u32));
    assert(c.TB_CREATE_ACCOUNT_LINKED_EVENT_CHAIN_OPEN <= std.math.maxInt(u32));
    assert(c.TB_CREATE_ACCOUNT_LEDGER_MUST_NOT_BE_ZERO <= std.math.maxInt(u32));
    assert(c.TB_TRANSFER_LINKED > 0);
    assert(c.TB_TRANSFER_LINKED <= std.math.maxInt(u16));
    assert(c.TB_CREATE_TRANSFER_CREATED <= std.math.maxInt(u32));
    assert(c.TB_CREATE_TRANSFER_EXISTS <= std.math.maxInt(u32));
    assert(c.TB_CREATE_TRANSFER_LINKED_EVENT_FAILED <= std.math.maxInt(u32));
    assert(c.TB_CREATE_TRANSFER_LINKED_EVENT_CHAIN_OPEN <= std.math.maxInt(u32));
    assert(c.TB_CREATE_TRANSFER_DEBIT_ACCOUNT_NOT_FOUND <= std.math.maxInt(u32));
    assert(transfer_amount > 0);
    assert(linked_transfer_amount_total > transfer_amount);
    assert(unique_id_count <= 256);
}

const TestIds = struct {
    debit_account: u128,
    credit_account: u128,
    missing_lookup_account: u128,
    posted_transfer: u128,
    missing_debit_account: u128,
    rejected_transfer: u128,
    committed_account_first: u128,
    committed_account_second: u128,
    rolled_back_account: u128,
    invalid_ledger_account: u128,
    open_chain_account: u128,
    linked_debit_account: u128,
    linked_credit_account: u128,
    committed_transfer_first: u128,
    committed_transfer_second: u128,
    rolled_back_transfer: u128,
    linked_missing_debit_account: u128,
    invalid_debit_transfer: u128,
    open_chain_transfer: u128,
    operation_account: u128,
    operation_credit_account: u128,

    fn generate() !TestIds {
        const base_id = try fresh_base_id();

        const ids: TestIds = .{
            .debit_account = base_id,
            .credit_account = base_id + 1,
            .missing_lookup_account = base_id + 2,
            .posted_transfer = base_id + 3,
            .missing_debit_account = base_id + 4,
            .rejected_transfer = base_id + 5,
            .committed_account_first = base_id + 6,
            .committed_account_second = base_id + 7,
            .rolled_back_account = base_id + 8,
            .invalid_ledger_account = base_id + 9,
            .open_chain_account = base_id + 10,
            .linked_debit_account = base_id + 11,
            .linked_credit_account = base_id + 12,
            .committed_transfer_first = base_id + 13,
            .committed_transfer_second = base_id + 14,
            .rolled_back_transfer = base_id + 15,
            .linked_missing_debit_account = base_id + 16,
            .invalid_debit_transfer = base_id + 17,
            .open_chain_transfer = base_id + 18,
            .operation_account = base_id + 19,
            .operation_credit_account = base_id + 20,
        };
        ids.assert_valid();
        return ids;
    }

    fn assert_valid(ids: *const TestIds) void {
        const id_values = ids.values();
        for (id_values, 0..) |id, index| {
            assert(id != 0);
            assert(id != std.math.maxInt(u128));
            for (id_values[0..index]) |previous_id| {
                assert(id != previous_id);
            }
        }
    }

    fn values(ids: *const TestIds) [unique_id_count]u128 {
        return .{
            ids.debit_account,
            ids.credit_account,
            ids.missing_lookup_account,
            ids.posted_transfer,
            ids.missing_debit_account,
            ids.rejected_transfer,
            ids.committed_account_first,
            ids.committed_account_second,
            ids.rolled_back_account,
            ids.invalid_ledger_account,
            ids.open_chain_account,
            ids.linked_debit_account,
            ids.linked_credit_account,
            ids.committed_transfer_first,
            ids.committed_transfer_second,
            ids.rolled_back_transfer,
            ids.linked_missing_debit_account,
            ids.invalid_debit_transfer,
            ids.open_chain_transfer,
            ids.operation_account,
            ids.operation_credit_account,
        };
    }

    fn print_failure(ids: *const TestIds, failure: anyerror) void {
        std.debug.print(
            "TigerBeetle live test failed: {s}\n" ++
                "  debit_account={x}\n" ++
                "  credit_account={x}\n" ++
                "  missing_lookup_account={x}\n" ++
                "  posted_transfer={x}\n" ++
                "  missing_debit_account={x}\n" ++
                "  rejected_transfer={x}\n" ++
                "  committed_account_first={x}\n" ++
                "  committed_account_second={x}\n" ++
                "  rolled_back_account={x}\n" ++
                "  invalid_ledger_account={x}\n" ++
                "  open_chain_account={x}\n" ++
                "  linked_debit_account={x}\n" ++
                "  linked_credit_account={x}\n" ++
                "  committed_transfer_first={x}\n" ++
                "  committed_transfer_second={x}\n" ++
                "  rolled_back_transfer={x}\n" ++
                "  linked_missing_debit_account={x}\n" ++
                "  invalid_debit_transfer={x}\n" ++
                "  open_chain_transfer={x}\n" ++
                "  operation_account={x}\n" ++
                "  operation_credit_account={x}\n",
            .{
                @errorName(failure),
                ids.debit_account,
                ids.credit_account,
                ids.missing_lookup_account,
                ids.posted_transfer,
                ids.missing_debit_account,
                ids.rejected_transfer,
                ids.committed_account_first,
                ids.committed_account_second,
                ids.rolled_back_account,
                ids.invalid_ledger_account,
                ids.open_chain_account,
                ids.linked_debit_account,
                ids.linked_credit_account,
                ids.committed_transfer_first,
                ids.committed_transfer_second,
                ids.rolled_back_transfer,
                ids.linked_missing_debit_account,
                ids.invalid_debit_transfer,
                ids.open_chain_transfer,
                ids.operation_account,
                ids.operation_credit_account,
            },
        );
    }
};

const AccountBalance = struct {
    debits_pending: u128,
    debits_posted: u128,
    credits_pending: u128,
    credits_posted: u128,

    fn from_account(account: *const tigerbeetle.Account) AccountBalance {
        assert(account.id != 0);
        assert(account.id != std.math.maxInt(u128));
        return .{
            .debits_pending = account.debits_pending,
            .debits_posted = account.debits_posted,
            .credits_pending = account.credits_pending,
            .credits_posted = account.credits_posted,
        };
    }
};

const AccountBalancePair = struct {
    debit_account: AccountBalance,
    credit_account: AccountBalance,
};

fn cluster_addresses() ![]const u8 {
    const configured = std.c.getenv("TIGERBEETLE_ADDRESSES") orelse return cluster_addresses_default;
    const address = std.mem.span(configured);
    if (std.mem.eql(u8, address, cluster_addresses_default)) return address;
    const owned = std.c.getenv("TIGERBEETLE_TEST_OWNED") orelse return error.LocalReplicaOwnershipRequired;
    if (!std.mem.eql(u8, std.mem.span(owned), "fresh-local-cluster")) {
        return error.LocalReplicaOwnershipRequired;
    }
    const prefix = "127.0.0.1:";
    if (!std.mem.startsWith(u8, address, prefix)) return error.NonLocalReplicaAddress;
    const port = std.fmt.parseInt(u16, address[prefix.len..], 10) catch
        return error.NonLocalReplicaAddress;
    if (port == 0) return error.NonLocalReplicaAddress;
    return address;
}

fn local_client() !*tigerbeetle.Client {
    const address = try cluster_addresses();
    std.debug.print("TigerBeetle live: connect cluster 0 at {s}; native calls may wait.\n", .{address});
    return tigerbeetle.Client.create(std.testing.allocator, std.testing.io, cluster_id, address);
}

fn logged_create_accounts(
    client: *tigerbeetle.Client,
    input: []const tigerbeetle.Account,
    output: []tigerbeetle.CreateAccountResult,
) !usize {
    assert(input.len > 0);
    std.debug.print("TigerBeetle live: createAccounts count={d} first_id={d}\n", .{ input.len, input[0].id });
    return client.createAccounts(input, output);
}

fn logged_create_transfers(
    client: *tigerbeetle.Client,
    input: []const tigerbeetle.Transfer,
    output: []tigerbeetle.CreateTransferResult,
) !usize {
    assert(input.len > 0);
    std.debug.print("TigerBeetle live: createTransfers count={d} first_id={d}\n", .{ input.len, input[0].id });
    return client.createTransfers(input, output);
}

fn logged_lookup_accounts(
    client: *tigerbeetle.Client,
    input: []const u128,
    output: []tigerbeetle.Account,
) !usize {
    assert(input.len > 0);
    std.debug.print("TigerBeetle live: lookupAccounts count={d} first_id={d}\n", .{ input.len, input[0] });
    return client.lookupAccounts(input, output);
}

test "live account, transfer, and linked chain operations" {
    const ids = try TestIds.generate();
    run_live_scenario(&ids) catch |failure| {
        ids.print_failure(failure);
        return failure;
    };
}

fn run_live_scenario(ids: *const TestIds) !void {
    ids.assert_valid();
    const client = try local_client();
    defer client.destroy();

    try run_execution_accounting_workflow(client, ids);

    const accounts = [_]tigerbeetle.Account{
        make_account(ids.debit_account),
        make_account(ids.credit_account),
    };
    try create_accounts(client, &accounts);
    try resubmit_account(client, accounts[0]);
    try verify_initial_lookup(client, ids);
    try create_posted_transfer(client, ids);
    try expect_posted_balances(
        client,
        ids.debit_account,
        ids.credit_account,
        transfer_amount,
    );
    try reject_missing_debit_transfer(client, ids);
    try expect_posted_balances(
        client,
        ids.debit_account,
        ids.credit_account,
        transfer_amount,
    );

    try create_linked_accounts_successfully(client, ids);
    try roll_back_linked_accounts(client, ids);
    try reject_open_account_chain(client, ids);

    const linked_transfer_accounts = [_]tigerbeetle.Account{
        make_account(ids.linked_debit_account),
        make_account(ids.linked_credit_account),
    };
    try create_accounts(client, &linked_transfer_accounts);
    try expect_posted_balances(
        client,
        ids.linked_debit_account,
        ids.linked_credit_account,
        0,
    );
    try create_linked_transfers_successfully(client, ids);
    try roll_back_linked_transfers(client, ids);
    try reject_open_transfer_chain(client, ids);
}

fn run_execution_accounting_workflow(
    client: *tigerbeetle.Client,
    ids: *const TestIds,
) !void {
    const prerequisite_account = make_account(ids.operation_credit_account);
    var prerequisite_created: [1]tigerbeetle.CreateAccountResult = undefined;
    try std.testing.expectEqual(@as(usize, 1), try logged_create_accounts(
        client,
        &.{prerequisite_account},
        &prerequisite_created,
    ));
    try std.testing.expectEqual(account_created, prerequisite_created[0].status);
    const prerequisite_input = &[_]u128{ids.operation_credit_account};
    const prerequisite_buffer = try std.testing.allocator.alloc(
        tigerbeetle.Account,
        prerequisite_input.len,
    );
    defer std.testing.allocator.free(prerequisite_buffer);
    const prerequisite_count = try logged_lookup_accounts(client, prerequisite_input, prerequisite_buffer);
    const prerequisite = prerequisite_buffer[0..prerequisite_count];
    try std.testing.expectEqual(@as(usize, 1), prerequisite.len);
    try std.testing.expectEqual(ids.operation_credit_account, prerequisite[0].id);
    try std.testing.expectEqual(ledger, prerequisite[0].ledger);
    const credit_before = AccountBalance.from_account(&prerequisite[0]);

    const account = make_account(ids.operation_account);
    const account_results_input = &[_]tigerbeetle.Account{account};
    const account_results_buffer = try std.testing.allocator.alloc(
        tigerbeetle.CreateAccountResult,
        account_results_input.len,
    );
    defer std.testing.allocator.free(account_results_buffer);
    const account_results_count = try logged_create_accounts(
        client,
        account_results_input,
        account_results_buffer,
    );
    const account_results = account_results_buffer[0..account_results_count];
    try std.testing.expectEqual(@as(usize, 1), account_results.len);
    try std.testing.expect(tigerbeetle.create_account_succeeded(account_results[0].status));
    try std.testing.expectEqual(account_created, account_results[0].status);

    const account_replay_input = &[_]tigerbeetle.Account{account};
    const account_replay_buffer = try std.testing.allocator.alloc(
        tigerbeetle.CreateAccountResult,
        account_replay_input.len,
    );
    defer std.testing.allocator.free(account_replay_buffer);
    const account_replay_count = try logged_create_accounts(
        client,
        account_replay_input,
        account_replay_buffer,
    );
    const account_replay = account_replay_buffer[0..account_replay_count];
    try std.testing.expectEqual(@as(usize, 1), account_replay.len);
    try std.testing.expect(tigerbeetle.create_account_succeeded(account_replay[0].status));
    try std.testing.expectEqual(account_exists, account_replay[0].status);

    var transfer = make_transfer(ids.operation_account, ids.operation_account, ids.operation_credit_account);
    transfer.amount = 100;
    const transfer_results_input = &[_]tigerbeetle.Transfer{transfer};
    const transfer_results_buffer = try std.testing.allocator.alloc(
        tigerbeetle.CreateTransferResult,
        transfer_results_input.len,
    );
    defer std.testing.allocator.free(transfer_results_buffer);
    const transfer_results_count = try logged_create_transfers(
        client,
        transfer_results_input,
        transfer_results_buffer,
    );
    const transfer_results = transfer_results_buffer[0..transfer_results_count];
    try std.testing.expectEqual(@as(usize, 1), transfer_results.len);
    try std.testing.expect(tigerbeetle.create_transfer_succeeded(transfer_results[0].status));
    try std.testing.expectEqual(transfer_created, transfer_results[0].status);

    const transfer_replay_input = &[_]tigerbeetle.Transfer{transfer};
    const transfer_replay_buffer = try std.testing.allocator.alloc(
        tigerbeetle.CreateTransferResult,
        transfer_replay_input.len,
    );
    defer std.testing.allocator.free(transfer_replay_buffer);
    const transfer_replay_count = try logged_create_transfers(
        client,
        transfer_replay_input,
        transfer_replay_buffer,
    );
    const transfer_replay = transfer_replay_buffer[0..transfer_replay_count];
    try std.testing.expectEqual(@as(usize, 1), transfer_replay.len);
    try std.testing.expect(tigerbeetle.create_transfer_succeeded(transfer_replay[0].status));
    try std.testing.expectEqual(transfer_exists, transfer_replay[0].status);

    const balances = try lookup_account_balances(
        client,
        ids.operation_account,
        ids.operation_credit_account,
    );
    const expected_credit_posted = try std.math.add(u128, credit_before.credits_posted, 100);
    try std.testing.expectEqual(@as(u128, 100), balances.debit_account.debits_posted);
    try std.testing.expectEqual(expected_credit_posted, balances.credit_account.credits_posted);
    try std.testing.expectEqual(
        credit_before.debits_pending,
        balances.credit_account.debits_pending,
    );
    try std.testing.expectEqual(
        credit_before.debits_posted,
        balances.credit_account.debits_posted,
    );
    try std.testing.expectEqual(
        credit_before.credits_pending,
        balances.credit_account.credits_pending,
    );
}

fn create_accounts(
    client: *tigerbeetle.Client,
    accounts: *const [2]tigerbeetle.Account,
) !void {
    const results_buffer = try std.testing.allocator.alloc(
        tigerbeetle.CreateAccountResult,
        accounts.len,
    );
    defer std.testing.allocator.free(results_buffer);
    const results_count = try logged_create_accounts(client, accounts, results_buffer);
    const results = results_buffer[0..results_count];

    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqual(account_created, results[0].status);
    try std.testing.expectEqual(account_created, results[1].status);
}

fn resubmit_account(client: *tigerbeetle.Client, account: tigerbeetle.Account) !void {
    const results_input = &[_]tigerbeetle.Account{account};
    const results_buffer = try std.testing.allocator.alloc(
        tigerbeetle.CreateAccountResult,
        results_input.len,
    );
    defer std.testing.allocator.free(results_buffer);
    const results_count = try logged_create_accounts(client, results_input, results_buffer);
    const results = results_buffer[0..results_count];

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(account_exists, results[0].status);
}

fn verify_initial_lookup(client: *tigerbeetle.Client, ids: *const TestIds) !void {
    const lookup_ids = [_]u128{
        ids.debit_account,
        ids.credit_account,
        ids.missing_lookup_account,
    };
    const accounts_buffer = try std.testing.allocator.alloc(
        tigerbeetle.Account,
        lookup_ids.len,
    );
    defer std.testing.allocator.free(accounts_buffer);
    const accounts_count = try logged_lookup_accounts(client, &lookup_ids, accounts_buffer);
    const accounts = accounts_buffer[0..accounts_count];

    try std.testing.expectEqual(@as(usize, 2), accounts.len);
    try std.testing.expect(find_account(accounts, ids.debit_account) != null);
    try std.testing.expect(find_account(accounts, ids.credit_account) != null);
    try std.testing.expect(find_account(accounts, ids.missing_lookup_account) == null);
}

fn create_posted_transfer(client: *tigerbeetle.Client, ids: *const TestIds) !void {
    const transfer = make_transfer(
        ids.posted_transfer,
        ids.debit_account,
        ids.credit_account,
    );
    const results_input = &[_]tigerbeetle.Transfer{transfer};
    const results_buffer = try std.testing.allocator.alloc(
        tigerbeetle.CreateTransferResult,
        results_input.len,
    );
    defer std.testing.allocator.free(results_buffer);
    const results_count = try logged_create_transfers(client, results_input, results_buffer);
    const results = results_buffer[0..results_count];

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(transfer_created, results[0].status);
}

fn reject_missing_debit_transfer(
    client: *tigerbeetle.Client,
    ids: *const TestIds,
) !void {
    const transfer = make_transfer(
        ids.rejected_transfer,
        ids.missing_debit_account,
        ids.credit_account,
    );
    const results_input = &[_]tigerbeetle.Transfer{transfer};
    const results_buffer = try std.testing.allocator.alloc(
        tigerbeetle.CreateTransferResult,
        results_input.len,
    );
    defer std.testing.allocator.free(results_buffer);
    const results_count = try logged_create_transfers(client, results_input, results_buffer);
    const results = results_buffer[0..results_count];

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(debit_account_not_found, results[0].status);
}

fn create_linked_accounts_successfully(
    client: *tigerbeetle.Client,
    ids: *const TestIds,
) !void {
    var first_account = make_account(ids.committed_account_first);
    first_account.flags = account_linked_flag;
    const account_events = [_]tigerbeetle.Account{
        first_account,
        make_account(ids.committed_account_second),
    };
    const results_buffer = try std.testing.allocator.alloc(
        tigerbeetle.CreateAccountResult,
        account_events.len,
    );
    defer std.testing.allocator.free(results_buffer);
    const results_count = try logged_create_accounts(client, &account_events, results_buffer);
    const results = results_buffer[0..results_count];

    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqual(account_created, results[0].status);
    try std.testing.expectEqual(account_created, results[1].status);

    const lookup_ids = [_]u128{
        ids.committed_account_first,
        ids.committed_account_second,
    };
    const stored_accounts_buffer = try std.testing.allocator.alloc(
        tigerbeetle.Account,
        lookup_ids.len,
    );
    defer std.testing.allocator.free(stored_accounts_buffer);
    const stored_accounts_count = try logged_lookup_accounts(
        client,
        &lookup_ids,
        stored_accounts_buffer,
    );
    const stored_accounts = stored_accounts_buffer[0..stored_accounts_count];

    try std.testing.expectEqual(@as(usize, 2), stored_accounts.len);
    try std.testing.expect(find_account(stored_accounts, ids.committed_account_first) != null);
    try std.testing.expect(find_account(stored_accounts, ids.committed_account_second) != null);
}

fn roll_back_linked_accounts(
    client: *tigerbeetle.Client,
    ids: *const TestIds,
) !void {
    var first_account = make_account(ids.rolled_back_account);
    first_account.flags = account_linked_flag;
    var invalid_account = make_account(ids.invalid_ledger_account);
    invalid_account.ledger = 0;
    const accounts = [_]tigerbeetle.Account{ first_account, invalid_account };
    const results_buffer = try std.testing.allocator.alloc(
        tigerbeetle.CreateAccountResult,
        accounts.len,
    );
    defer std.testing.allocator.free(results_buffer);
    const results_count = try logged_create_accounts(client, &accounts, results_buffer);
    const results = results_buffer[0..results_count];

    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqual(account_linked_event_failed, results[0].status);
    try std.testing.expectEqual(account_ledger_must_not_be_zero, results[1].status);

    const lookup_ids = [_]u128{ ids.rolled_back_account, ids.invalid_ledger_account };
    const stored_accounts_buffer = try std.testing.allocator.alloc(
        tigerbeetle.Account,
        lookup_ids.len,
    );
    defer std.testing.allocator.free(stored_accounts_buffer);
    const stored_accounts_count = try logged_lookup_accounts(
        client,
        &lookup_ids,
        stored_accounts_buffer,
    );
    const stored_accounts = stored_accounts_buffer[0..stored_accounts_count];

    try std.testing.expectEqual(@as(usize, 0), stored_accounts.len);
    try std.testing.expect(find_account(stored_accounts, ids.rolled_back_account) == null);
    try std.testing.expect(find_account(stored_accounts, ids.invalid_ledger_account) == null);
}

fn reject_open_account_chain(
    client: *tigerbeetle.Client,
    ids: *const TestIds,
) !void {
    var account = make_account(ids.open_chain_account);
    account.flags = account_linked_flag;
    const results_input = &[_]tigerbeetle.Account{account};
    const results_buffer = try std.testing.allocator.alloc(
        tigerbeetle.CreateAccountResult,
        results_input.len,
    );
    defer std.testing.allocator.free(results_buffer);
    const results_count = try logged_create_accounts(client, results_input, results_buffer);
    const results = results_buffer[0..results_count];

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(account_linked_event_chain_open, results[0].status);

    const accounts_input = &[_]u128{ids.open_chain_account};
    const accounts_buffer = try std.testing.allocator.alloc(
        tigerbeetle.Account,
        accounts_input.len,
    );
    defer std.testing.allocator.free(accounts_buffer);
    const accounts_count = try logged_lookup_accounts(client, accounts_input, accounts_buffer);
    const accounts = accounts_buffer[0..accounts_count];

    try std.testing.expectEqual(@as(usize, 0), accounts.len);
    try std.testing.expect(find_account(accounts, ids.open_chain_account) == null);
}

fn create_linked_transfers_successfully(
    client: *tigerbeetle.Client,
    ids: *const TestIds,
) !void {
    var first_transfer = make_transfer(
        ids.committed_transfer_first,
        ids.linked_debit_account,
        ids.linked_credit_account,
    );
    first_transfer.flags = transfer_linked_flag;
    const transfers = [_]tigerbeetle.Transfer{
        first_transfer,
        make_transfer(
            ids.committed_transfer_second,
            ids.linked_debit_account,
            ids.linked_credit_account,
        ),
    };
    const results_buffer = try std.testing.allocator.alloc(
        tigerbeetle.CreateTransferResult,
        transfers.len,
    );
    defer std.testing.allocator.free(results_buffer);
    const results_count = try logged_create_transfers(client, &transfers, results_buffer);
    const results = results_buffer[0..results_count];

    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqual(transfer_created, results[0].status);
    try std.testing.expectEqual(transfer_created, results[1].status);
    try expect_posted_balances(
        client,
        ids.linked_debit_account,
        ids.linked_credit_account,
        linked_transfer_amount_total,
    );
}

fn roll_back_linked_transfers(
    client: *tigerbeetle.Client,
    ids: *const TestIds,
) !void {
    const balances_before = try lookup_account_balances(
        client,
        ids.linked_debit_account,
        ids.linked_credit_account,
    );
    var first_transfer = make_transfer(
        ids.rolled_back_transfer,
        ids.linked_debit_account,
        ids.linked_credit_account,
    );
    first_transfer.flags = transfer_linked_flag;
    const transfers = [_]tigerbeetle.Transfer{
        first_transfer,
        make_transfer(
            ids.invalid_debit_transfer,
            ids.linked_missing_debit_account,
            ids.linked_credit_account,
        ),
    };
    const results_buffer = try std.testing.allocator.alloc(
        tigerbeetle.CreateTransferResult,
        transfers.len,
    );
    defer std.testing.allocator.free(results_buffer);
    const results_count = try logged_create_transfers(client, &transfers, results_buffer);
    const results = results_buffer[0..results_count];

    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqual(transfer_linked_event_failed, results[0].status);
    try std.testing.expectEqual(debit_account_not_found, results[1].status);

    const balances_after = try lookup_account_balances(
        client,
        ids.linked_debit_account,
        ids.linked_credit_account,
    );
    try std.testing.expectEqualDeep(balances_before, balances_after);
}

fn reject_open_transfer_chain(
    client: *tigerbeetle.Client,
    ids: *const TestIds,
) !void {
    const balances_before = try lookup_account_balances(
        client,
        ids.linked_debit_account,
        ids.linked_credit_account,
    );
    var transfer = make_transfer(
        ids.open_chain_transfer,
        ids.linked_debit_account,
        ids.linked_credit_account,
    );
    transfer.flags = transfer_linked_flag;
    const results_input = &[_]tigerbeetle.Transfer{transfer};
    const results_buffer = try std.testing.allocator.alloc(
        tigerbeetle.CreateTransferResult,
        results_input.len,
    );
    defer std.testing.allocator.free(results_buffer);
    const results_count = try logged_create_transfers(client, results_input, results_buffer);
    const results = results_buffer[0..results_count];

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(transfer_linked_event_chain_open, results[0].status);

    const balances_after = try lookup_account_balances(
        client,
        ids.linked_debit_account,
        ids.linked_credit_account,
    );
    try std.testing.expectEqualDeep(balances_before, balances_after);
}

fn expect_posted_balances(
    client: *tigerbeetle.Client,
    debit_account_id: u128,
    credit_account_id: u128,
    posted_amount: u128,
) !void {
    const balances = try lookup_account_balances(
        client,
        debit_account_id,
        credit_account_id,
    );
    const expected: AccountBalancePair = .{
        .debit_account = .{
            .debits_pending = 0,
            .debits_posted = posted_amount,
            .credits_pending = 0,
            .credits_posted = 0,
        },
        .credit_account = .{
            .debits_pending = 0,
            .debits_posted = 0,
            .credits_pending = 0,
            .credits_posted = posted_amount,
        },
    };
    try std.testing.expectEqualDeep(expected, balances);
}

fn lookup_account_balances(
    client: *tigerbeetle.Client,
    debit_account_id: u128,
    credit_account_id: u128,
) !AccountBalancePair {
    assert(debit_account_id != 0);
    assert(credit_account_id != 0);
    assert(debit_account_id != credit_account_id);

    const lookup_ids = [_]u128{ credit_account_id, debit_account_id };
    const accounts_buffer = try std.testing.allocator.alloc(
        tigerbeetle.Account,
        lookup_ids.len,
    );
    defer std.testing.allocator.free(accounts_buffer);
    const accounts_count = try logged_lookup_accounts(client, &lookup_ids, accounts_buffer);
    const accounts = accounts_buffer[0..accounts_count];

    try std.testing.expectEqual(@as(usize, 2), accounts.len);
    const debit_account = find_account(accounts, debit_account_id) orelse {
        return error.DebitAccountMissing;
    };
    const credit_account = find_account(accounts, credit_account_id) orelse {
        return error.CreditAccountMissing;
    };

    return .{
        .debit_account = AccountBalance.from_account(debit_account),
        .credit_account = AccountBalance.from_account(credit_account),
    };
}

fn find_account(
    accounts: []const tigerbeetle.Account,
    id: u128,
) ?*const tigerbeetle.Account {
    for (accounts) |*account| {
        if (account.id == id) {
            return account;
        }
    }
    return null;
}

fn make_account(id: u128) tigerbeetle.Account {
    assert(id != 0);
    assert(id != std.math.maxInt(u128));
    return .{
        .id = id,
        .debits_pending = 0,
        .debits_posted = 0,
        .credits_pending = 0,
        .credits_posted = 0,
        .user_data_128 = 0,
        .user_data_64 = 0,
        .user_data_32 = 0,
        .reserved = 0,
        .ledger = ledger,
        .code = account_code,
        .flags = 0,
        .timestamp = 0,
    };
}

fn make_transfer(id: u128, debit_account_id: u128, credit_account_id: u128) tigerbeetle.Transfer {
    assert(id != 0);
    assert(id != std.math.maxInt(u128));
    assert(debit_account_id != 0);
    assert(debit_account_id != std.math.maxInt(u128));
    assert(credit_account_id != 0);
    assert(credit_account_id != std.math.maxInt(u128));
    assert(debit_account_id != credit_account_id);

    return .{
        .id = id,
        .debit_account_id = debit_account_id,
        .credit_account_id = credit_account_id,
        .amount = transfer_amount,
        .pending_id = 0,
        .user_data_128 = 0,
        .user_data_64 = 0,
        .user_data_32 = 0,
        .timeout = 0,
        .ledger = ledger,
        .code = transfer_code,
        .flags = 0,
        .timestamp = 0,
    };
}

fn expect_accounts(client: *tigerbeetle.Client, input: []const tigerbeetle.Account, statuses: []const u32) !void {
    assert(input.len > 0 and input.len <= 16);
    assert(input.len == statuses.len);
    var output: [16]tigerbeetle.CreateAccountResult = undefined;
    try std.testing.expectEqual(input.len, try logged_create_accounts(client, input, output[0..input.len]));
    for (statuses, output[0..input.len], 0..) |status, result, index| {
        errdefer std.debug.print("account id={d} index={d} expected={d} actual={d}\n", .{ input[index].id, index, status, result.status });
        try std.testing.expectEqual(status, result.status);
    }
}

fn expect_transfers(client: *tigerbeetle.Client, input: []const tigerbeetle.Transfer, statuses: []const u32) !void {
    assert(input.len > 0 and input.len <= 16);
    assert(input.len == statuses.len);
    var output: [16]tigerbeetle.CreateTransferResult = undefined;
    try std.testing.expectEqual(input.len, try logged_create_transfers(client, input, output[0..input.len]));
    for (statuses, output[0..input.len], 0..) |status, result, index| {
        errdefer std.debug.print("transfer id={d} index={d} expected={d} actual={d}\n", .{ input[index].id, index, status, result.status });
        try std.testing.expectEqual(status, result.status);
    }
}

fn observe(client: *tigerbeetle.Client, id: u128) !tigerbeetle.Account {
    var output: [1]tigerbeetle.Account = undefined;
    try std.testing.expectEqual(@as(usize, 1), try logged_lookup_accounts(client, &.{id}, &output));
    try std.testing.expectEqual(id, output[0].id);
    return output[0];
}

test "native immutable account chains duplicate regroup and reject different fields independently" {
    const ns = try TestNamespace.init();
    const client = try local_client();
    defer client.destroy();
    var chain = [_]tigerbeetle.Account{ make_account(ns.id(1001)), make_account(ns.id(1002)) };
    chain[0].flags |= account_linked_flag;
    const neighbor = make_account(ns.id(1003));
    try expect_accounts(client, &.{ chain[0], chain[1], chain[0], chain[1], neighbor }, &.{ account_created, account_created, account_exists, account_linked_event_failed, account_created });
    // Subset redelivery with changed neighbors retains each complete original chain.
    try expect_accounts(client, &.{ neighbor, chain[0], chain[1] }, &.{ account_exists, account_exists, account_linked_event_failed });
    var conflict = neighbor;
    conflict.code = 2;
    try expect_accounts(client, &.{ conflict, make_account(ns.id(1004)) }, &.{ c.TB_CREATE_ACCOUNT_EXISTS_WITH_DIFFERENT_CODE, account_created });
    var output: [5]tigerbeetle.Account = undefined;
    const n = try logged_lookup_accounts(client, &.{ ns.id(1002), ns.id(1099), ns.id(1001), ns.id(1002), ns.id(1003) }, &output);
    try std.testing.expectEqual(@as(usize, 4), n);
    var copies: usize = 0;
    for (output[0..n]) |*account| {
        try std.testing.expect(account.id == ns.id(1001) or account.id == ns.id(1002) or account.id == ns.id(1003));
        if (account.id == ns.id(1002)) {
            copies += 1;
            try std.testing.expectEqual(@as(u16, 1), account.code);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), copies);
    try std.testing.expectEqual(@as(u16, 1), (try observe(client, ns.id(1003))).code);
}

test "native linked transfers replay regroup shared accounts consumed IDs and fresh rejection reasons" {
    const ns = try TestNamespace.init();
    const client = try local_client();
    defer client.destroy();
    try expect_accounts(client, &.{ make_account(ns.id(2001)), make_account(ns.id(2002)) }, &.{ account_created, account_created });
    var chain = [_]tigerbeetle.Transfer{ make_transfer(ns.id(2011), ns.id(2001), ns.id(2002)), make_transfer(ns.id(2012), ns.id(2001), ns.id(2002)) };
    chain[0].flags |= transfer_linked_flag;
    const neighbor = make_transfer(ns.id(2013), ns.id(2001), ns.id(2002));
    try expect_transfers(client, &.{ chain[0], chain[1], chain[0], chain[1], neighbor }, &.{ transfer_created, transfer_created, transfer_exists, transfer_linked_event_failed, transfer_created });
    try expect_transfers(client, &.{ neighbor, chain[0], chain[1] }, &.{ transfer_exists, transfer_exists, transfer_linked_event_failed });
    try std.testing.expectEqual(@as(u128, 30), (try observe(client, ns.id(2001))).debits_posted);
    var conflict = neighbor;
    conflict.amount = 11;
    try expect_transfers(client, &.{conflict}, &.{c.TB_CREATE_TRANSFER_EXISTS_WITH_DIFFERENT_AMOUNT});
    var rejected = [_]tigerbeetle.Transfer{ make_transfer(ns.id(2021), ns.id(2001), ns.id(2002)), make_transfer(ns.id(2022), ns.id(2099), ns.id(2002)) };
    rejected[0].flags |= transfer_linked_flag;
    try expect_transfers(client, &rejected, &.{ transfer_linked_event_failed, debit_account_not_found });
    try expect_transfers(client, &rejected, &.{ transfer_linked_event_failed, c.TB_CREATE_TRANSFER_ID_ALREADY_FAILED });
    try std.testing.expectEqual(@as(u128, 30), (try observe(client, ns.id(2001))).debits_posted);
    // The linked-failed prefix was rolled back, not consumed: its failure remains at member 2.
    // Separate singleton rejection demonstrates that repairing a reference cannot revive its ID.
    const missing = make_transfer(ns.id(2031), ns.id(2098), ns.id(2002));
    try expect_transfers(client, &.{missing}, &.{debit_account_not_found});
    try expect_accounts(client, &.{make_account(ns.id(2098))}, &.{account_created});
    try expect_transfers(client, &.{missing}, &.{c.TB_CREATE_TRANSFER_ID_ALREADY_FAILED});
    const independent = make_transfer(ns.id(2032), ns.id(2001), ns.id(2002));
    try expect_transfers(client, &.{ missing, independent }, &.{ c.TB_CREATE_TRANSFER_ID_ALREADY_FAILED, transfer_created });
    try std.testing.expectEqual(@as(u128, 40), (try observe(client, ns.id(2001))).debits_posted);
}

fn post_transfer(id: u128, pending_id: u128, amount: u128) tigerbeetle.Transfer {
    var transfer = std.mem.zeroes(tigerbeetle.Transfer);
    transfer.id = id;
    transfer.pending_id = pending_id;
    transfer.flags = tigerbeetle.transfer_post_pending_transfer;
    transfer.amount = amount;
    return transfer;
}

test "native zero partial full post inheritance replay and native mismatch rejection" {
    const ns = try TestNamespace.init();
    const client = try local_client();
    defer client.destroy();
    try expect_accounts(client, &.{ make_account(ns.id(3001)), make_account(ns.id(3002)) }, &.{ account_created, account_created });
    const amounts = [_]u128{ 0, 4, std.math.maxInt(u128) };
    const posted = [_]u128{ 0, 4, 14 };
    for (amounts, 0..) |amount, index| {
        var pending = make_transfer(ns.id(3010) + index, ns.id(3001), ns.id(3002));
        pending.flags = tigerbeetle.transfer_pending;
        pending.timeout = 60;
        try expect_transfers(client, &.{pending}, &.{transfer_created});
        try std.testing.expectEqual(@as(u128, 10), (try observe(client, ns.id(3001))).debits_pending);
        var post = post_transfer(ns.id(3020) + index, pending.id, amount);
        if (index == 1) { // Explicit matching inheritance fields and zero defaults both work.
            post.debit_account_id = ns.id(3001);
            post.credit_account_id = ns.id(3002);
            post.ledger = ledger;
            post.code = transfer_code;
        }
        try expect_transfers(client, &.{post}, &.{transfer_created});
        try expect_transfers(client, &.{ pending, post }, &.{ transfer_exists, transfer_exists });
        const account = try observe(client, ns.id(3001));
        try std.testing.expectEqual(@as(u128, 0), account.debits_pending);
        try std.testing.expectEqual(posted[index], account.debits_posted);
    }
    var pending = make_transfer(ns.id(3030), ns.id(3001), ns.id(3002));
    pending.flags = tigerbeetle.transfer_pending;
    pending.timeout = 60;
    try expect_transfers(client, &.{pending}, &.{transfer_created});
    var mismatch = post_transfer(ns.id(3031), pending.id, 1);
    mismatch.ledger = ledger + 1;
    try expect_transfers(client, &.{mismatch}, &.{c.TB_CREATE_TRANSFER_PENDING_TRANSFER_HAS_DIFFERENT_LEDGER});
    const excessive = post_transfer(ns.id(3032), pending.id, 11);
    try expect_transfers(client, &.{excessive}, &.{c.TB_CREATE_TRANSFER_EXCEEDS_PENDING_TRANSFER_AMOUNT});
    // Distinct posts share the pending reference: only the first can resolve it.
    const first = post_transfer(ns.id(3033), pending.id, 1);
    const second = post_transfer(ns.id(3034), pending.id, 1);
    try expect_transfers(client, &.{ first, second }, &.{ transfer_created, c.TB_CREATE_TRANSFER_PENDING_TRANSFER_ALREADY_POSTED });
    try std.testing.expectEqual(@as(u128, 15), (try observe(client, ns.id(3001))).debits_posted);
}

fn wait_pending_cleanup(client: *tigerbeetle.Client, id: u128) !void {
    for (0..200) |_| {
        if ((try observe(client, id)).debits_pending == 0) return;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(100), .awake);
    }
    // A timeout supplies no semantic evidence that the server violated expiry.
    return error.IncompleteExpiryEvidence;
}

test "native pending expiry cleanup replay does not renew and first late post rejects" {
    const ns = try TestNamespace.init();
    const client = try local_client();
    defer client.destroy();
    try expect_accounts(client, &.{ make_account(ns.id(4001)), make_account(ns.id(4002)) }, &.{ account_created, account_created });
    var pending = make_transfer(ns.id(4011), ns.id(4001), ns.id(4002));
    pending.flags = tigerbeetle.transfer_pending;
    pending.timeout = 1;
    try expect_transfers(client, &.{pending}, &.{transfer_created});
    try std.testing.expectEqual(@as(u128, 10), (try observe(client, ns.id(4001))).debits_pending);
    try wait_pending_cleanup(client, ns.id(4001));
    try expect_transfers(client, &.{pending}, &.{transfer_exists});
    try std.testing.expectEqual(@as(u128, 0), (try observe(client, ns.id(4001))).debits_pending);
    const post = post_transfer(ns.id(4012), pending.id, 1);
    try expect_transfers(client, &.{post}, &.{c.TB_CREATE_TRANSFER_PENDING_TRANSFER_EXPIRED});
    // Expiry is nontransient in the pinned status table: it does not consume this post ID.
    try expect_transfers(client, &.{post}, &.{c.TB_CREATE_TRANSFER_PENDING_TRANSFER_EXPIRED});
    const account = try observe(client, ns.id(4001));
    try std.testing.expectEqual(@as(u128, 0), account.debits_pending);
    try std.testing.expectEqual(@as(u128, 0), account.debits_posted);
}

test "native fresh missing to found observations and discarded reply replay preserve effects" {
    const ns = try TestNamespace.init();
    const client = try local_client();
    defer client.destroy();
    var output: [1]tigerbeetle.Account = undefined;
    try std.testing.expectEqual(@as(usize, 0), try logged_lookup_accounts(client, &.{ns.id(5001)}, &output));
    try expect_accounts(client, &.{ make_account(ns.id(5001)), make_account(ns.id(5002)) }, &.{ account_created, account_created });
    try std.testing.expectEqual(@as(u128, 0), (try observe(client, ns.id(5001))).debits_posted);
    const transfer = make_transfer(ns.id(5011), ns.id(5001), ns.id(5002));
    var discarded: [1]tigerbeetle.CreateTransferResult = undefined;
    _ = try logged_create_transfers(client, &.{transfer}, &discarded); // Models a lost application reply, not process death.
    try std.testing.expectEqual(@as(u128, 10), (try observe(client, ns.id(5001))).debits_posted);
    const other = make_transfer(ns.id(5012), ns.id(5001), ns.id(5002));
    try expect_transfers(client, &.{ other, transfer }, &.{ transfer_created, transfer_exists });
    try std.testing.expectEqual(@as(u128, 20), (try observe(client, ns.id(5001))).debits_posted);
}

const ConcurrentDuplicate = struct {
    client: *tigerbeetle.Client,
    input: *const [2]tigerbeetle.Transfer,
    ready: *std.atomic.Value(u32),
    start: *std.Io.Event,
    output: [2]tigerbeetle.CreateTransferResult = undefined,
    failure: ?anyerror = null,

    fn run(self: *ConcurrentDuplicate) void {
        _ = self.ready.fetchAdd(1, .release);
        self.start.waitUncancelable(std.testing.io);
        const count = logged_create_transfers(self.client, self.input, &self.output) catch |err| {
            self.failure = err;
            return;
        };
        if (count != 2) self.failure = error.InvalidCount;
    }
};

test "native concurrent duplicate clients create one immutable chain effect" {
    const ns = try TestNamespace.init();
    const first = try local_client();
    defer first.destroy();
    const second = try local_client();
    defer second.destroy();
    try expect_accounts(first, &.{ make_account(ns.id(6001)), make_account(ns.id(6002)) }, &.{ account_created, account_created });
    var input = [_]tigerbeetle.Transfer{ make_transfer(ns.id(6011), ns.id(6001), ns.id(6002)), make_transfer(ns.id(6012), ns.id(6001), ns.id(6002)) };
    input[0].flags |= transfer_linked_flag;
    var ready: std.atomic.Value(u32) = .init(0);
    var start: std.Io.Event = .unset;
    var a: ConcurrentDuplicate = .{ .client = first, .input = &input, .ready = &ready, .start = &start };
    var b: ConcurrentDuplicate = .{ .client = second, .input = &input, .ready = &ready, .start = &start };
    const thread_a = try std.Thread.spawn(.{}, ConcurrentDuplicate.run, .{&a});
    var joined = false;
    defer if (!joined) thread_a.join();
    // Release any started worker even if the second thread cannot be allocated.
    const thread_b = std.Thread.spawn(.{}, ConcurrentDuplicate.run, .{&b}) catch |err| {
        start.set(std.testing.io);
        return err;
    };
    defer if (!joined) thread_b.join();
    defer start.set(std.testing.io);
    var both_ready = false;
    for (0..200) |_| {
        if (ready.load(.acquire) == 2) {
            both_ready = true;
            break;
        }
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    }
    try std.testing.expect(both_ready);
    start.set(std.testing.io);
    thread_a.join();
    thread_b.join();
    joined = true;
    if (a.failure) |err| return err;
    if (b.failure) |err| return err;
    const created_reply = if (a.output[0].status == transfer_created) &a.output else &b.output;
    const replay_reply = if (a.output[0].status == transfer_created) &b.output else &a.output;
    try std.testing.expectEqual(transfer_created, created_reply[0].status);
    try std.testing.expectEqual(transfer_created, created_reply[1].status);
    try std.testing.expectEqual(transfer_exists, replay_reply[0].status);
    try std.testing.expectEqual(transfer_linked_event_failed, replay_reply[1].status);
    try std.testing.expectEqual(@as(u128, 20), (try observe(first, ns.id(6001))).debits_posted);
}

test "native discarded shared account reply replays intact subset with new neighbor before transfers" {
    const ns = try TestNamespace.init();
    const client = try local_client();
    defer client.destroy();
    var first = [_]tigerbeetle.Account{ make_account(ns.id(7001)), make_account(ns.id(7002)), make_account(ns.id(7003)) };
    first[0].flags = account_linked_flag;
    var discarded: [3]tigerbeetle.CreateAccountResult = undefined;
    _ = try logged_create_accounts(client, &first, &discarded);
    // Deliberately discard the application reply, then inspect durable native facts.
    // This does not simulate process termination or establish that termination aborts a write.
    const before = try observe(client, ns.id(7001));
    try std.testing.expectEqual(@as(u128, 0), before.debits_posted);
    try expect_accounts(client, &.{ make_account(ns.id(7004)), first[0], first[1] }, &.{ account_created, account_exists, account_linked_event_failed });
    const after = try observe(client, ns.id(7001));
    try std.testing.expectEqualDeep(before, after);
    const transfer = make_transfer(ns.id(7010), ns.id(7001), ns.id(7002));
    try expect_transfers(client, &.{transfer}, &.{transfer_created});
    try std.testing.expectEqual(@as(u128, 10), (try observe(client, ns.id(7001))).debits_posted);
    try expect_accounts(client, first[0..2], &.{ account_exists, account_linked_event_failed });
    try expect_transfers(client, &.{transfer}, &.{transfer_exists});
    try std.testing.expectEqual(@as(u128, 10), (try observe(client, ns.id(7001))).debits_posted);
}

test "native account flags void balances and complete linked replay" {
    const ns = try TestNamespace.init();
    const client = try local_client();
    defer client.destroy();

    const flags = [_]u16{ 0, 2, 4, 8, 10, 12 };
    var accounts: [flags.len]tigerbeetle.Account = undefined;
    for (flags, 0..) |flag, index| {
        accounts[index] = make_account(ns.id(@intCast(8001 + index)));
        accounts[index].flags = flag;
    }
    try expect_accounts(client, &accounts, &.{ account_created, account_created, account_created, account_created, account_created, account_created });
    for (accounts) |item| {
        try std.testing.expectEqual(item.flags, (try observe(client, item.id)).flags);
    }

    const debit_id = accounts[0].id;
    const credit_id = ns.id(8007);
    try expect_accounts(client, &.{make_account(credit_id)}, &.{account_created});
    const initial = try lookup_account_balances(client, debit_id, credit_id);
    var pending = make_transfer(ns.id(8011), debit_id, credit_id);
    pending.flags = tigerbeetle.transfer_pending;
    pending.timeout = 60;
    try expect_transfers(client, &.{pending}, &.{transfer_created});
    const reserved = try lookup_account_balances(client, debit_id, credit_id);
    try std.testing.expectEqual(
        initial.debit_account.debits_pending + transfer_amount,
        reserved.debit_account.debits_pending,
    );
    try std.testing.expectEqual(
        initial.credit_account.credits_pending + transfer_amount,
        reserved.credit_account.credits_pending,
    );
    try std.testing.expectEqual(initial.debit_account.debits_posted, reserved.debit_account.debits_posted);
    try std.testing.expectEqual(initial.credit_account.credits_posted, reserved.credit_account.credits_posted);
    const voided = void_transfer(ns.id(8012), pending.id);
    try expect_transfers(client, &.{voided}, &.{transfer_created});
    try std.testing.expectEqualDeep(initial, try lookup_account_balances(client, debit_id, credit_id));

    pending.id = ns.id(8013);
    pending.flags |= tigerbeetle.transfer_linked;
    const linked_void = void_transfer(ns.id(8014), pending.id);
    const chain = [_]tigerbeetle.Transfer{ pending, linked_void };
    try expect_transfers(client, &chain, &.{ transfer_created, transfer_created });
    const committed = try lookup_account_balances(client, debit_id, credit_id);
    try std.testing.expectEqualDeep(initial, committed);
    try expect_transfers(client, &chain, &.{ transfer_exists, transfer_linked_event_failed });
    try std.testing.expectEqualDeep(committed, try lookup_account_balances(client, debit_id, credit_id));
}

test "Seat Event initialization funds class totals replays intact and enforces bounds" {
    const ns = try TestNamespace.init();
    const client = try local_client();
    defer client.destroy();
    var accounts = [_]tigerbeetle.Account{
        make_account(ns.id(8101)), make_account(ns.id(8102)),
        make_account(ns.id(8103)), make_account(ns.id(8104)),
    };
    accounts[0].code = 3;
    accounts[0].flags = @intCast(c.TB_ACCOUNT_CREDITS_MUST_NOT_EXCEED_DEBITS);
    accounts[1].code = 2;
    accounts[1].flags = @intCast(c.TB_ACCOUNT_DEBITS_MUST_NOT_EXCEED_CREDITS);
    for (accounts[2..]) |*account| {
        account.code = 1;
        account.flags = @intCast(c.TB_ACCOUNT_DEBITS_MUST_NOT_EXCEED_CREDITS);
    }
    for (accounts[0..3]) |*account| account.flags |= account_linked_flag;
    try expect_accounts(
        client,
        &accounts,
        &.{ account_created, account_created, account_created, account_created },
    );
    // Account and transfer IDs intentionally share values in separate namespaces.
    var funding = [_]tigerbeetle.Transfer{
        make_transfer(accounts[2].id, accounts[0].id, accounts[2].id),
        make_transfer(accounts[3].id, accounts[0].id, accounts[3].id),
    };
    for (&funding) |*transfer| transfer.amount = std.math.maxInt(u32);
    funding[0].flags = transfer_linked_flag;
    try expect_transfers(client, &funding, &.{ transfer_created, transfer_created });
    const before = try observe(client, accounts[0].id);
    try std.testing.expectEqual(@as(u128, 8_589_934_590), before.debits_posted);
    try std.testing.expectEqual(
        @as(u128, 4_294_967_295),
        (try observe(client, accounts[2].id)).credits_posted,
    );
    try expect_accounts(
        client,
        &accounts,
        &.{
            account_exists,              account_linked_event_failed,
            account_linked_event_failed, account_linked_event_failed,
        },
    );
    try expect_transfers(client, &funding, &.{ transfer_exists, transfer_linked_event_failed });
    try std.testing.expectEqualDeep(before, try observe(client, accounts[0].id));
    var overdraw = make_transfer(ns.id(8110), accounts[2].id, accounts[1].id);
    overdraw.amount = 4_294_967_296;
    try expect_transfers(client, &.{overdraw}, &.{c.TB_CREATE_TRANSFER_EXCEEDS_CREDITS});
    var allocation_debit = make_transfer(ns.id(8111), accounts[1].id, accounts[2].id);
    allocation_debit.amount = 1;
    try expect_transfers(client, &.{allocation_debit}, &.{c.TB_CREATE_TRANSFER_EXCEEDS_CREDITS});
    const source = make_account(ns.id(8112));
    try expect_accounts(client, &.{source}, &.{account_created});
    var capacity_credit = make_transfer(ns.id(8113), source.id, accounts[0].id);
    capacity_credit.amount = 8_589_934_591;
    try expect_transfers(client, &.{capacity_credit}, &.{c.TB_CREATE_TRANSFER_EXCEEDS_DEBITS});
    try std.testing.expectEqualDeep(before, try observe(client, accounts[0].id));
    try std.testing.expectEqual(@as(u128, 0), (try observe(client, accounts[1].id)).credits_posted);
}

const SeatObservation = struct {
    client: *tigerbeetle.Client,
    output: ?[]const u8 = null,

    pub fn createAccounts(
        self: *SeatObservation,
        input: []const tigerbeetle.Account,
        output: []tigerbeetle.CreateAccountResult,
    ) !usize {
        return self.client.createAccounts(input, output);
    }

    pub fn createTransfers(
        self: *SeatObservation,
        input: []const tigerbeetle.Transfer,
        output: []tigerbeetle.CreateTransferResult,
    ) !usize {
        return self.client.createTransfers(input, output);
    }

    pub fn lookupAccounts(
        self: *SeatObservation,
        input: []const u128,
        output: []tigerbeetle.Account,
    ) !usize {
        return self.client.lookupAccounts(input, output);
    }

    pub fn send_completions(
        self: *SeatObservation,
        arena: std.mem.Allocator,
        batch: *native.test_support.CompletionBatch,
        _: native.test_support.Logger,
        result: *native.test_support.CompletionBatch.Result,
    ) !void {
        try std.testing.expectEqual(1, batch.count);
        self.output = try arena.dupe(u8, batch.bodies[0..batch.body_bytes]);
        result.* = .{ .count = 1, .accepted = 1 };
        result.entries[0] = .{ .source = batch.slots[0].source, .accepted = true };
        batch.reset();
    }
};

fn observe_seats(
    arena: std.mem.Allocator,
    client: *tigerbeetle.Client,
    event: *const seat.Event,
) !seat.Availability {
    const command: seat.Command = .{ .check_seats = event.event_id };
    const message = try native_seat_result(arena, client, event, &command, 0);
    const result = try seat.availability_result(arena, &message.body, event);
    return result.success.check_seats.classes[0];
}

fn native_seat_result(
    arena: std.mem.Allocator,
    client: *tigerbeetle.Client,
    event: *const seat.Event,
    command: *const seat.Command,
    attempt_id: u128,
) !messages.Message {
    const body = try seat.encode_native_body(arena, &.{
        .command = command,
        .event = event,
        .attempt_id = attempt_id,
    });
    const input = try messages.encode(arena, &.{
        .operation_id = 1,
        .tenant = event.tenant,
        .body = try seat.parse_value(arena, body, messages.body_size_max),
        .context = try seat.parse_value(
            arena,
            try seat.encode_context(
                arena,
                command,
                switch (command.*) {
                    .reserve_seats, .confirm_seats => attempt_id,
                    else => null,
                },
            ),
            messages.context_size_max,
        ),
    });
    var effects: SeatObservation = .{ .client = client };
    const event_json = try std.json.Stringify.valueAlloc(arena, .{
        .Records = &.{.{
            .messageId = "native-seat-observation",
            .receiptHandle = "receipt",
            .body = input,
            .attributes = std.json.Value{ .object = .empty },
            .messageAttributes = std.json.Value{ .object = .empty },
            .md5OfBody = "md5",
            .eventSource = "aws:sqs",
            .eventSourceARN = "arn",
            .awsRegion = "ca-central-1",
        }},
    }, .{});
    const response = try native.test_support.invoke(arena, event_json, &effects);
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    const output = effects.output orelse return error.MissingObservation;
    return messages.decode(arena, output);
}

test "Seat availability observes native funding holds posting and eventual expiry cleanup" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const ns = try TestNamespace.init();
    const client = try local_client();
    defer client.destroy();
    var accounts = [_]tigerbeetle.Account{
        make_account(ns.id(8201)), make_account(ns.id(8202)), make_account(ns.id(8203)),
    };
    accounts[0].code = 3;
    accounts[0].flags = c.TB_ACCOUNT_CREDITS_MUST_NOT_EXCEED_DEBITS | account_linked_flag;
    accounts[1].code = 2;
    accounts[1].flags = c.TB_ACCOUNT_DEBITS_MUST_NOT_EXCEED_CREDITS | account_linked_flag;
    accounts[2].flags = c.TB_ACCOUNT_DEBITS_MUST_NOT_EXCEED_CREDITS;
    try expect_accounts(client, &accounts, &.{ account_created, account_created, account_created });
    const event: seat.Event = .{
        .tenant = "native-theatre",
        .event_id = 2,
        .ledger = ledger,
        .capacity_account_id = accounts[0].id,
        .allocation_account_id = accounts[1].id,
        .timeout_seconds = 1,
        .description = "Native matinée",
        .created_at = 0,
        .sale_window = .{ .starts_at = 0, .ends_at = 4_500_000_000 },
        .classes = &.{.{
            .tag = try seat.Tag.init("general"),
            .total = 10,
            .tb_account_id = accounts[2].id,
        }},
        .state = .ready,
    };
    const funding = make_transfer(accounts[2].id, accounts[0].id, accounts[2].id);
    try expect_transfers(client, &.{funding}, &.{transfer_created});
    try std.testing.expectEqual(@as(u32, 10), (try observe_seats(arena, client, &event)).available);
    var hold = make_transfer(ns.id(8210), accounts[2].id, accounts[1].id);
    hold.amount = 4;
    hold.code = 2;
    hold.flags = tigerbeetle.transfer_pending;
    hold.timeout = 60;
    try expect_transfers(client, &.{hold}, &.{transfer_created});
    try std.testing.expectEqual(@as(u32, 6), (try observe_seats(arena, client, &event)).available);
    const post = post_transfer(ns.id(8211), hold.id, std.math.maxInt(u128));
    try expect_transfers(client, &.{post}, &.{transfer_created});
    try std.testing.expectEqual(@as(u32, 6), (try observe_seats(arena, client, &event)).available);
    hold.id = ns.id(8212);
    hold.amount = 2;
    hold.timeout = 1;
    try expect_transfers(client, &.{hold}, &.{transfer_created});
    try std.testing.expectEqual(@as(u32, 4), (try observe_seats(arena, client, &event)).available);
    try std.Io.sleep(std.testing.io, .fromMilliseconds(1500), .awake);
    const delayed = try observe_seats(arena, client, &event);
    // The deadline does not promise that lookup has already reclaimed the supply.
    try std.testing.expect(delayed.available == 4 or delayed.available == 6);
    try std.testing.expectEqual(@as(u32, 10), delayed.total);
    try wait_pending_cleanup(client, accounts[2].id);
    try std.testing.expectEqual(@as(u32, 6), (try observe_seats(arena, client, &event)).available);
}

fn void_transfer(id: u128, pending_id: u128) tigerbeetle.Transfer {
    var transfer = std.mem.zeroes(tigerbeetle.Transfer);
    transfer.id = id;
    transfer.pending_id = pending_id;
    transfer.flags = tigerbeetle.transfer_void_pending_transfer;
    return transfer;
}

fn reservation_event(
    arena: std.mem.Allocator,
    client: *tigerbeetle.Client,
    ns: *const TestNamespace,
    timeout_seconds: u32,
) !seat.Event {
    const classes = try arena.dupe(seat.EventClass, &.{
        .{ .tag = try seat.Tag.init("general"), .total = 10, .tb_account_id = ns.id(8303) },
        .{ .tag = try seat.Tag.init("premium"), .total = 3, .tb_account_id = ns.id(8304) },
    });
    var event: seat.Event = .{
        .tenant = "native-theatre",
        .event_id = 2,
        .ledger = ledger,
        .capacity_account_id = ns.id(8301),
        .allocation_account_id = ns.id(8302),
        .timeout_seconds = timeout_seconds,
        .description = "Native matinée",
        .created_at = 0,
        .sale_window = .{ .starts_at = 0, .ends_at = 4_500_000_000 },
        .classes = classes,
        .state = .creating,
    };
    const command: seat.Command = .{ .create_event = .{
        .classes = &.{
            .{ .tag = classes[0].tag, .total = 10 },
            .{ .tag = classes[1].tag, .total = 3 },
        },
        .timeout_seconds = timeout_seconds,
        .description = event.description,
        .sale_window = event.sale_window,
    } };
    const message = try native_seat_result(arena, client, &event, &command, 0);
    try std.testing.expect(try seat.creation_result(arena, &message.body, &event) == .success);
    event.state = .ready;
    return event;
}

fn confirm_native(
    arena: std.mem.Allocator,
    client: *tigerbeetle.Client,
    event: *const seat.Event,
    options: struct { reservation_id: u128, posting_id: u128, status: []const u8 },
) !seat.Result {
    const command: seat.Command = .{ .confirm_seats = .{
        .event_id = event.event_id,
        .reservation_id = options.reservation_id,
    } };
    const message = try native_seat_result(arena, client, event, &command, options.posting_id);
    const transfers = message.body.object.get("create_transfers").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), transfers.len);
    try std.testing.expectEqualStrings(
        options.status,
        transfers[0].object.get("error_code").?.string,
    );
    const context = try seat.decode_context(
        arena,
        try seat.encode_bounded(arena, message.context, messages.context_size_max),
    );
    return seat.confirmation_result(&message.body, event, &context);
}

fn confirmation_hold(event: *const seat.Event, id: u128) tigerbeetle.Transfer {
    var hold = make_transfer(id, event.classes[0].tb_account_id, event.allocation_account_id);
    hold.ledger = event.ledger;
    hold.code = 2;
    hold.amount = 1;
    hold.flags = tigerbeetle.transfer_pending;
    hold.timeout = event.timeout_seconds;
    return hold;
}

test "Seat confirmation inherits each class posts fully and accepts replay or already posted" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const ns = try TestNamespace.init();
    const client = try local_client();
    defer client.destroy();
    const event = try reservation_event(arena, client, &ns, 60);
    const statuses = [_][]const u8{ "created", "exists", "pending_transfer_already_posted" };
    var posted_total: u128 = 0;
    for (event.classes, 0..) |class, class_index| {
        const offset: u16 = @intCast(class_index * 10);
        var hold = confirmation_hold(&event, ns.id(8400 + offset));
        hold.debit_account_id = class.tb_account_id;
        hold.amount = if (class_index == 0) 4 else 2;
        try expect_transfers(client, &.{hold}, &.{transfer_created});
        for (statuses, [_]u16{ 8401, 8401, 8402 }) |status, posting_offset| {
            const result = try confirm_native(arena, client, &event, .{
                .reservation_id = hold.id,
                .posting_id = ns.id(posting_offset + offset),
                .status = status,
            });
            try std.testing.expectEqual(ns.id(posting_offset + offset), result.success.confirm_seats.confirmation_id);
            const debit = try observe(client, hold.debit_account_id);
            const credit = try observe(client, hold.credit_account_id);
            try std.testing.expectEqual(@as(u128, 0), debit.debits_pending);
            try std.testing.expectEqual(hold.amount, debit.debits_posted);
            try std.testing.expectEqual(@as(u128, 0), credit.credits_pending);
            try std.testing.expectEqual(posted_total + hold.amount, credit.credits_posted);
        }
        posted_total += hold.amount;
    }
}

test "Seat confirmation checks tenant event credit ledger and code before and after posting" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const ns = try TestNamespace.init();
    const foreign_ns = try TestNamespace.init();
    const sibling_ns = try TestNamespace.init();
    const client = try local_client();
    defer client.destroy();
    const event = try reservation_event(arena, client, &ns, 60);
    var foreign = try reservation_event(arena, client, &foreign_ns, 60);
    foreign.tenant = "other-theatre";
    var sibling = try reservation_event(arena, client, &sibling_ns, 60);
    sibling.event_id = 3;
    var wrong_ledger = event;
    wrong_ledger.ledger += 1;
    var holds = [_]tigerbeetle.Transfer{
        confirmation_hold(&foreign, ns.id(8410)),
        confirmation_hold(&sibling, ns.id(8411)),
        confirmation_hold(&event, ns.id(8413)),
        confirmation_hold(&event, ns.id(8414)),
        confirmation_hold(&event, ns.id(8415)),
    };
    holds[2].credit_account_id = foreign.allocation_account_id;
    holds[3].code = 3;
    try expect_transfers(client, &holds, &(@as([5]u32, @splat(transfer_created))));
    const statuses = [_][]const u8{
        "pending_transfer_has_different_credit_account_id",
        "pending_transfer_has_different_credit_account_id",
        "pending_transfer_has_different_credit_account_id",
        "pending_transfer_has_different_code",
        "pending_transfer_has_different_ledger",
    };
    for (holds, statuses, 0..) |hold, status, index| {
        const selected = if (index == 4) &wrong_ledger else &event;
        for ([_]bool{ false, true }) |posted| {
            if (posted) {
                var post = post_transfer(ns.id(8430) + index, hold.id, std.math.maxInt(u128));
                post.debit_account_id = hold.debit_account_id;
                post.credit_account_id = hold.credit_account_id;
                post.ledger = hold.ledger;
                post.code = hold.code;
                try expect_transfers(client, &.{post}, &.{transfer_created});
            }
            const before = try observe(client, hold.debit_account_id);
            const result = try confirm_native(arena, client, selected, .{
                .reservation_id = hold.id,
                .posting_id = ns.id(8450) + index * 2 + @intFromBool(posted),
                .status = status,
            });
            try std.testing.expectEqual(seat.FailureCode.invalid_reservation, result.failure);
            try std.testing.expectEqualDeep(before, try observe(client, hold.debit_account_id));
        }
    }
}

test "Seat confirmation maps native expired missing nonpending and voided references" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const ns = try TestNamespace.init();
    const client = try local_client();
    defer client.destroy();
    const event = try reservation_event(arena, client, &ns, 1);
    const hold = confirmation_hold(&event, ns.id(8470));
    try expect_transfers(client, &.{hold}, &.{transfer_created});
    try wait_pending_cleanup(client, hold.debit_account_id);
    const expired = try confirm_native(arena, client, &event, .{
        .reservation_id = hold.id,
        .posting_id = ns.id(8471),
        .status = "pending_transfer_expired",
    });
    try std.testing.expectEqual(seat.FailureCode.reservation_expired, expired.failure);
    const missing = try confirm_native(arena, client, &event, .{
        .reservation_id = ns.id(8472),
        .posting_id = ns.id(8473),
        .status = "pending_transfer_not_found",
    });
    try std.testing.expectEqual(seat.FailureCode.invalid_reservation, missing.failure);
    const nonpending = try confirm_native(arena, client, &event, .{
        .reservation_id = event.classes[0].tb_account_id,
        .posting_id = ns.id(8474),
        .status = "pending_transfer_not_pending",
    });
    try std.testing.expectEqual(seat.FailureCode.invalid_reservation, nonpending.failure);
    var voided_hold = hold;
    voided_hold.id = ns.id(8475);
    voided_hold.timeout = 60;
    try expect_transfers(client, &.{voided_hold}, &.{transfer_created});
    try expect_transfers(
        client,
        &.{void_transfer(ns.id(8476), voided_hold.id)},
        &.{transfer_created},
    );
    const voided = try confirm_native(arena, client, &event, .{
        .reservation_id = voided_hold.id,
        .posting_id = ns.id(8477),
        .status = "pending_transfer_already_voided",
    });
    try std.testing.expectEqual(seat.FailureCode.operation_rejected, voided.failure);
}

const ConcurrentReservation = struct {
    client: *tigerbeetle.Client,
    hold: tigerbeetle.Transfer,
    ready: *std.atomic.Value(u32),
    start: *std.Io.Event,
    status: u32 = 0,
    failure: ?anyerror = null,

    fn run(self: *ConcurrentReservation) void {
        _ = self.ready.fetchAdd(1, .release);
        self.start.waitUncancelable(std.testing.io);
        var output: [1]tigerbeetle.CreateTransferResult = undefined;
        const count = logged_create_transfers(self.client, &.{self.hold}, &output) catch |err| {
            self.failure = err;
            return;
        };
        if (count != 1) {
            self.failure = error.InvalidCount;
            return;
        }
        self.status = output[0].status;
    }
};

fn compete_reservations(first: *ConcurrentReservation, second: *ConcurrentReservation) !void {
    assert(first.start == second.start);
    assert(first.ready == second.ready);
    const thread_a = try std.Thread.spawn(.{}, ConcurrentReservation.run, .{first});
    var joined = false;
    defer if (!joined) thread_a.join();
    const thread_b = std.Thread.spawn(.{}, ConcurrentReservation.run, .{second}) catch |err| {
        first.start.set(std.testing.io);
        return err;
    };
    defer if (!joined) thread_b.join();
    defer first.start.set(std.testing.io);
    for (0..200) |_| {
        if (first.ready.load(.acquire) == 2) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    }
    try std.testing.expectEqual(@as(u32, 2), first.ready.load(.acquire));
    first.start.set(std.testing.io);
    thread_a.join();
    thread_b.join();
    joined = true;
    if (first.failure) |err| return err;
    if (second.failure) |err| return err;
}

test "Seat reservations concurrently enforce all or nothing bounds independently per class" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const ns = try TestNamespace.init();
    const first = try local_client();
    defer first.destroy();
    const second = try local_client();
    defer second.destroy();
    const event = try reservation_event(arena, first, &ns, 60);
    var hold = make_transfer(
        ns.id(8310),
        event.classes[0].tb_account_id,
        event.allocation_account_id,
    );
    hold.code = 2;
    hold.amount = 7;
    hold.flags = tigerbeetle.transfer_pending;
    hold.timeout = event.timeout_seconds;
    var ready: std.atomic.Value(u32) = .init(0);
    var start: std.Io.Event = .unset;
    var a: ConcurrentReservation = .{
        .client = first,
        .hold = hold,
        .ready = &ready,
        .start = &start,
    };
    hold.id = ns.id(8311);
    var b: ConcurrentReservation = .{
        .client = second,
        .hold = hold,
        .ready = &ready,
        .start = &start,
    };
    try compete_reservations(&a, &b);
    const winner = if (a.status == transfer_created) &a else &b;
    const loser = if (a.status == transfer_created) &b else &a;
    try std.testing.expectEqual(transfer_created, winner.status);
    try std.testing.expectEqual(@as(u32, c.TB_CREATE_TRANSFER_EXCEEDS_CREDITS), loser.status);
    try std.testing.expectEqual(@as(u32, 3), (try observe_seats(arena, first, &event)).available);
    try std.testing.expectEqual(
        @as(u128, 7),
        (try observe(first, event.allocation_account_id)).credits_pending,
    );
    const premium: seat.Command = .{ .reserve_seats = .{
        .event_id = event.event_id,
        .class = event.classes[1].tag,
        .quantity = 3,
    } };
    const message = try native_seat_result(arena, first, &event, &premium, ns.id(8312));
    const context: seat.Context = .{ .command = premium, .attempt_id = ns.id(8312) };
    const projected = try seat.reservation_result(&message.body, &event, &context);
    try std.testing.expect(projected == .success);
    try std.testing.expectEqual(
        @as(u128, 3),
        (try observe(first, event.classes[1].tb_account_id)).debits_pending,
    );
    try std.testing.expectEqual(@as(u32, 3), (try observe_seats(arena, first, &event)).available);
    try expect_transfers(first, &.{winner.hold}, &.{transfer_exists});
    try std.testing.expectEqual(
        @as(u128, 7),
        (try observe(first, event.classes[0].tb_account_id)).debits_pending,
    );
    const release_general = void_transfer(ns.id(8313), winner.hold.id);
    try expect_transfers(first, &.{release_general}, &.{transfer_created});
    try expect_transfers(first, &.{void_transfer(ns.id(8314), ns.id(8312))}, &.{transfer_created});
}

test "Seat reservation deadline starts at creation and replay permits delayed expired success" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const ns = try TestNamespace.init();
    const client = try local_client();
    defer client.destroy();
    const event = try reservation_event(arena, client, &ns, 2);
    const command: seat.Command = .{ .reserve_seats = .{
        .event_id = event.event_id,
        .class = event.classes[0].tag,
        .quantity = 2,
    } };
    const context: seat.Context = .{ .command = command, .attempt_id = ns.id(8320) };
    // Waiting longer than the timeout before dispatch cannot age an uncreated hold.
    _ = try seat.encode_native_body(arena, &.{
        .command = &command,
        .event = &event,
        .attempt_id = ns.id(8320),
    });
    try std.Io.sleep(std.testing.io, .fromMilliseconds(2500), .awake);
    const delayed = try native_seat_result(arena, client, &event, &command, ns.id(8320));
    try std.testing.expectEqual(
        @as(u128, 2),
        (try observe(client, event.classes[0].tb_account_id)).debits_pending,
    );
    try std.Io.sleep(std.testing.io, .fromMilliseconds(1200), .awake);
    const replay = try native_seat_result(arena, client, &event, &command, ns.id(8320));
    try std.testing.expectEqualStrings(
        "exists",
        replay.body.object.get("create_transfers").?.array.items[0]
            .object.get("error_code").?.string,
    );
    try std.Io.sleep(std.testing.io, .fromMilliseconds(1100), .awake);
    // Logical expiry rejects posting even if asynchronous balance cleanup lags.
    const late_post = post_transfer(ns.id(8321), ns.id(8320), std.math.maxInt(u128));
    try expect_transfers(client, &.{late_post}, &.{
        c.TB_CREATE_TRANSFER_PENDING_TRANSFER_EXPIRED,
    });
    try wait_pending_cleanup(client, event.classes[0].tb_account_id);
    const result = try seat.reservation_result(&delayed.body, &event, &context);
    try std.testing.expectEqual(ns.id(8320), result.success.reserve_seats.reservation_id);
    const expired_replay = try native_seat_result(arena, client, &event, &command, ns.id(8320));
    const replay_result = try seat.reservation_result(&expired_replay.body, &event, &context);
    try std.testing.expect(replay_result == .success);
    try std.testing.expectEqual(
        @as(u128, 0),
        (try observe(client, event.classes[0].tb_account_id)).debits_pending,
    );
}
