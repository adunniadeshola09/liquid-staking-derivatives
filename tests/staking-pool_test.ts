import { Clarinet, Tx, Chain, Account, types } from 'https://deno.land/x/clarinet@v1.0.0/index.ts';
import { assertEquals } from 'https://deno.land/std@0.90.0/testing/asserts.ts';

Clarinet.test({
  name: "Staking pool - admin functions work correctly",
  async fn(chain: Chain, accounts: Map<string, Account>) {
    const deployer = accounts.get("deployer")!;
    const admin = accounts.get("wallet_1")!;
    const user = accounts.get("wallet_2")!;

    let block = chain.mineBlock([
      Tx.contractCall("staking-pool", "set-contract-admin", [
        types.principal(admin.address)
      ], deployer.address),
    ]);

    assertEquals(block.receipts.length, 1);
    assertEquals(block.receipts[0].result.expectOk(), true);

    // Test admin can pause pool
    block = chain.mineBlock([
      Tx.contractCall("staking-pool", "pause-pool", [], admin.address),
    ]);

    assertEquals(block.receipts[0].result.expectOk(), true);

    // Test pool stats reflect paused state
    let poolStats = chain.callReadOnlyFn(
      "staking-pool",
      "get-pool-stats",
      [],
      deployer.address
    );

    let stats = poolStats.result.expectOk().expectTuple();
    assertEquals(stats["pool-active"], types.bool(false));
  },
});

Clarinet.test({
  name: "Staking pool - validator management functions",
  async fn(chain: Chain, accounts: Map<string, Account>) {
    const deployer = accounts.get("deployer")!;
    const validator1 = accounts.get("wallet_1")!;
    const validator2 = accounts.get("wallet_2")!;

    // Add validator with valid parameters
    let block = chain.mineBlock([
      Tx.contractCall("staking-pool", "add-validator", [
        types.principal(validator1.address),
        types.uint(500), // 5% commission
        types.uint(5000000), // 5 STX initial delegation
      ], deployer.address),
    ]);

    assertEquals(block.receipts[0].result.expectOk(), true);

    // Verify validator was added
    let validatorInfo = chain.callReadOnlyFn(
      "staking-pool",
      "get-validator-info",
      [types.principal(validator1.address)],
      deployer.address
    );

    let info = validatorInfo.result.expectSome().expectTuple();
    assertEquals(info["delegated-amount"], types.uint(5000000));
    assertEquals(info["commission-rate"], types.uint(500));
    assertEquals(info["is-active"], types.bool(true));

    // Test adding validator with invalid commission rate (>10%)
    block = chain.mineBlock([
      Tx.contractCall("staking-pool", "add-validator", [
        types.principal(validator2.address),
        types.uint(1500), // 15% commission (invalid)
        types.uint(5000000),
      ], deployer.address),
    ]);

    assertEquals(block.receipts[0].result.expectErr(), types.uint(801)); // ERR_INVALID_AMOUNT
  },
});

Clarinet.test({
  name: "Staking pool - staking and unstaking functions",
  async fn(chain: Chain, accounts: Map<string, Account>) {
    const deployer = accounts.get("deployer")!;
    const user1 = accounts.get("wallet_1")!;
    const user2 = accounts.get("wallet_2")!;

    // Test staking STX
    let block = chain.mineBlock([
      Tx.contractCall("staking-pool", "stake-stx", [
        types.uint(10000000), // 10 STX
      ], user1.address),
    ]);

    assertEquals(block.receipts[0].result.expectOk(), true);

    // Verify pool stats updated
    let poolStats = chain.callReadOnlyFn(
      "staking-pool",
      "get-pool-stats",
      [],
      deployer.address
    );

    let stats = poolStats.result.expectOk().expectTuple();
    assertEquals(stats["total-pool-stx"], types.uint(10000000));

    // Verify participant info
    let participantInfo = chain.callReadOnlyFn(
      "staking-pool",
      "get-participant-info",
      [types.principal(user1.address)],
      deployer.address
    );

    let info = participantInfo.result.expectSome().expectTuple();
    assertEquals(info["stx-contributed"], types.uint(10000000));
    assertEquals(info["share-percentage"], types.uint(10000)); // 100% for first staker

    // Test second user staking
    block = chain.mineBlock([
      Tx.contractCall("staking-pool", "stake-stx", [
        types.uint(5000000), // 5 STX
      ], user2.address),
    ]);

    assertEquals(block.receipts[0].result.expectOk(), true);

    // Test unstaking
    block = chain.mineBlock([
      Tx.contractCall("staking-pool", "unstake-stx", [
        types.uint(2000000), // 2 STX
      ], user1.address),
    ]);

    assertEquals(block.receipts[0].result.expectOk(), types.uint(2000000));

    // Verify updated participant info
    participantInfo = chain.callReadOnlyFn(
      "staking-pool",
      "get-participant-info",
      [types.principal(user1.address)],
      deployer.address
    );

    info = participantInfo.result.expectSome().expectTuple();
    assertEquals(info["stx-contributed"], types.uint(8000000)); // 10 - 2 = 8
  },
});

Clarinet.test({
  name: "Staking pool - emergency functions work correctly",
  async fn(chain: Chain, accounts: Map<string, Account>) {
    const deployer = accounts.get("deployer")!;
    const user = accounts.get("wallet_1")!;

    // First stake some STX
    let block = chain.mineBlock([
      Tx.contractCall("staking-pool", "stake-stx", [
        types.uint(10000000), // 10 STX
      ], user.address),
    ]);

    assertEquals(block.receipts[0].result.expectOk(), true);

    // Test emergency stop
    block = chain.mineBlock([
      Tx.contractCall("staking-pool", "emergency-stop-pool", [], deployer.address),
    ]);

    assertEquals(block.receipts[0].result.expectOk(), true);

    // Verify emergency stop is active
    let poolStats = chain.callReadOnlyFn(
      "staking-pool",
      "get-pool-stats",
      [],
      deployer.address
    );

    let stats = poolStats.result.expectOk().expectTuple();
    assertEquals(stats["emergency-stop"], types.bool(true));

    // Test emergency unstaking with penalty
    block = chain.mineBlock([
      Tx.contractCall("staking-pool", "emergency-unstake", [
        types.uint(5000000), // 5 STX
      ], user.address),
    ]);

    // Should fail because emergency stop is active
    assertEquals(block.receipts[0].result.expectErr(), types.uint(809)); // ERR_EMERGENCY_STOP
  },
});

Clarinet.test({
  name: "Staking pool - reward management functions",
  async fn(chain: Chain, accounts: Map<string, Account>) {
    const deployer = accounts.get("deployer")!;
    const validator = accounts.get("wallet_1")!;

    // Add a validator first
    let block = chain.mineBlock([
      Tx.contractCall("staking-pool", "add-validator", [
        types.principal(validator.address),
        types.uint(500),
        types.uint(5000000),
      ], deployer.address),
    ]);

    assertEquals(block.receipts[0].result.expectOk(), true);

    // Test updating validator performance
    block = chain.mineBlock([
      Tx.contractCall("staking-pool", "update-validator-performance", [
        types.principal(validator.address),
        types.uint(1), // cycle 1
        types.uint(95), // blocks produced
        types.uint(100), // blocks expected
        types.uint(1000000), // rewards earned (1 STX)
      ], deployer.address),
    ]);

    assertEquals(block.receipts[0].result.expectOk(), true);

    // Verify performance data was recorded
    let perfData = chain.callReadOnlyFn(
      "staking-pool",
      "get-validator-performance-data",
      [
        types.principal(validator.address),
        types.uint(1),
      ],
      deployer.address
    );

    let perf = perfData.result.expectSome().expectTuple();
    assertEquals(perf["blocks-produced"], types.uint(95));
    assertEquals(perf["blocks-expected"], types.uint(100));
    assertEquals(perf["uptime-percentage"], types.uint(95));
    assertEquals(perf["rewards-earned"], types.uint(1000000));
  },
});

Clarinet.test({
  name: "Staking pool - read-only functions return correct data",
  async fn(chain: Chain, accounts: Map<string, Account>) {
    const deployer = accounts.get("deployer")!;
    const user = accounts.get("wallet_1")!;

    // Test initial pool stats
    let poolStats = chain.callReadOnlyFn(
      "staking-pool",
      "get-pool-stats",
      [],
      deployer.address
    );

    let stats = poolStats.result.expectOk().expectTuple();
    assertEquals(stats["total-pool-stx"], types.uint(0));
    assertEquals(stats["total-delegated-stx"], types.uint(0));
    assertEquals(stats["pool-active"], types.bool(true));
    assertEquals(stats["emergency-stop"], types.bool(false));

    // Test contract admin
    let adminResult = chain.callReadOnlyFn(
      "staking-pool",
      "get-contract-admin",
      [],
      deployer.address
    );

    assertEquals(adminResult.result, types.principal(deployer.address));

    // Test available for delegation (should be 0 initially)
    let availableResult = chain.callReadOnlyFn(
      "staking-pool",
      "get-available-for-delegation",
      [],
      deployer.address
    );

    assertEquals(availableResult.result, types.uint(0));

    // Test user rewards calculation (should be 0 for non-participant)
    let rewardsResult = chain.callReadOnlyFn(
      "staking-pool",
      "calculate-user-rewards",
      [types.principal(user.address)],
      deployer.address
    );

    assertEquals(rewardsResult.result, types.uint(0));
  },
});

Clarinet.test({
  name: "Staking pool - error handling works correctly",
  async fn(chain: Chain, accounts: Map<string, Account>) {
    const deployer = accounts.get("deployer")!;
    const unauthorized = accounts.get("wallet_1")!;
    const user = accounts.get("wallet_2")!;

    // Test unauthorized admin functions
    let block = chain.mineBlock([
      Tx.contractCall("staking-pool", "pause-pool", [], unauthorized.address),
    ]);

    assertEquals(block.receipts[0].result.expectErr(), types.uint(800)); // ERR_UNAUTHORIZED

    // Test staking with insufficient amount
    block = chain.mineBlock([
      Tx.contractCall("staking-pool", "stake-stx", [
        types.uint(500000), // 0.5 STX (below minimum)
      ], user.address),
    ]);

    assertEquals(block.receipts[0].result.expectErr(), types.uint(801)); // ERR_INVALID_AMOUNT

    // Test unstaking without staking first
    block = chain.mineBlock([
      Tx.contractCall("staking-pool", "unstake-stx", [
        types.uint(1000000),
      ], user.address),
    ]);

    assertEquals(block.receipts[0].result.expectErr(), types.uint(800)); // ERR_UNAUTHORIZED (no participant record)

    // Test removing non-existent validator
    block = chain.mineBlock([
      Tx.contractCall("staking-pool", "remove-validator", [
        types.principal(user.address),
      ], deployer.address),
    ]);

    assertEquals(block.receipts[0].result.expectErr(), types.uint(804)); // ERR_VALIDATOR_NOT_FOUND
  },
});

Clarinet.test({
  name: "Staking pool - integration with rebalancing",
  async fn(chain: Chain, accounts: Map<string, Account>) {
    const deployer = accounts.get("deployer")!;
    const validator = accounts.get("wallet_1")!;
    const user = accounts.get("wallet_2")!;

    // Add a validator
    let block = chain.mineBlock([
      Tx.contractCall("staking-pool", "add-validator", [
        types.principal(validator.address),
        types.uint(500),
        types.uint(1000000), // 1 STX
      ], deployer.address),
    ]);

    assertEquals(block.receipts[0].result.expectOk(), true);

    // Stake enough to trigger rebalancing (> 5 STX threshold)
    block = chain.mineBlock([
      Tx.contractCall("staking-pool", "stake-stx", [
        types.uint(10000000), // 10 STX
      ], user.address),
    ]);

    assertEquals(block.receipts[0].result.expectOk(), true);

    // Check that pool stats are updated correctly
    let poolStats = chain.callReadOnlyFn(
      "staking-pool",
      "get-pool-stats",
      [],
      deployer.address
    );

    let stats = poolStats.result.expectOk().expectTuple();
    assertEquals(stats["total-pool-stx"], types.uint(10000000));

    // Check available for delegation
    let availableResult = chain.callReadOnlyFn(
      "staking-pool",
      "get-available-for-delegation",
      [],
      deployer.address
    );

    // Should be total pool minus already delegated (1 STX to validator initially)
    assertEquals(availableResult.result, types.uint(9000000)); // 10 - 1 = 9 STX
  },
});
