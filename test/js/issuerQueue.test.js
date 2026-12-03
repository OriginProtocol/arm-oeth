const assert = require("assert");

const { claimableShares } = require("../../src/js/tasks/issuerQueue");

// Paxos settles 1:1 with no fee: the settled balance is claimable up to the
// settling shares.
assert.strictEqual(
  claimableShares({
    settlingShares: 10_000_000000n,
    settledBalance: 4_000_000000n,
    decimals: 6,
    liquidityDecimals: 6,
  }),
  4_000_000000n,
);
assert.strictEqual(
  claimableShares({
    settlingShares: 10_000_000000n,
    settledBalance: 12_000_000000n,
    settlementFee: 0n,
    decimals: 6,
    liquidityDecimals: 6,
  }),
  10_000_000000n,
);

// Bridge with a 10 (0.1%) fee: 9,990 USDC settled covers all 10,000 Open USD
// shares, so nothing is left settling.
assert.strictEqual(
  claimableShares({
    settlingShares: 10_000_000000n,
    settledBalance: 9_990_000000n,
    settlementFee: 10n,
    decimals: 6,
    liquidityDecimals: 6,
  }),
  10_000_000000n,
);

// A partial Bridge settlement is grossed up by the fee and the adapter can
// pay out the claimed shares from the settled balance.
const partial = claimableShares({
  settlingShares: 10_000_000000n,
  settledBalance: 4_995_000000n,
  settlementFee: 10n,
  decimals: 6,
  liquidityDecimals: 6,
});
assert.strictEqual(partial, 5_000_000000n);

// Rounding: the claimed shares never need more than the settled balance,
// mirroring the adapter's floored shares * (10,000 - fee) / 10,000.
for (const settledBalance of [1n, 999n, 1_234_567n, 9_990_000001n]) {
  const shares = claimableShares({
    settlingShares: 10n ** 18n,
    settledBalance,
    settlementFee: 10n,
    decimals: 6,
    liquidityDecimals: 6,
  });
  assert.ok((shares * 9990n) / 10000n <= settledBalance, `${settledBalance}`);
}

// Decimals are scaled before applying the fee.
assert.strictEqual(
  claimableShares({
    settlingShares: 10n ** 30n,
    settledBalance: 999_000000n,
    settlementFee: 10n,
    decimals: 18,
    liquidityDecimals: 6,
  }),
  1_000n * 10n ** 18n,
);

console.log("issuerQueue tests passed");
