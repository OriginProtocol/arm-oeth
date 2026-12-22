const assert = require("node:assert/strict");
const { test } = require("node:test");
const ethers = require("ethers");
const loadWith = require("./loadWith");
const { resolveARMTranche } = require("../../src/js/utils/armTranchePricing");

const weth = ethers.parseEther;
function fixture(liquid = "40") {
  const prices = [];
  let config;
  let blocks = 0;
  const arm = {
    getReserves: async (_, { blockTag }) => {
      assert.equal(blockTag, 123);
      return [weth(liquid), 0n];
    },
    totalAssets: async () => weth("110"),
    reservedWithdrawLiquidity: async () => weth("10"),
  };
  loadWith("../../src/js/tasks/actions/setPricesWETH.ts", {
    ethers: {
      ethers: {
        ...ethers,
        Contract: class {
          constructor() {
            return arm;
          }
        },
      },
    },
    "hardhat/config": { types: {} },
    "../lib/action": {
      action: (action) => {
        config = action;
      },
    },
    "../armPrices": { setPrices: (options) => prices.push(options) },
    "../../utils/armTranchePricing": {
      resolveARMTranche: (options) =>
        resolveARMTranche({
          ...options,
          liquidityDecimals: 18,
          baseDecimals: 18,
          resolveArmBaseFn: async ({ base }) => ({
            version: "multiBase",
            baseAddress: base,
            config: { adapter: base, crossPrice: ethers.parseUnits("1", 36) },
          }),
          adapterContractFn: (base) => ({
            convertToShares: async (assets) =>
              base.startsWith("W") ? (assets * 4n) / 5n : assets,
          }),
        }),
    },
  });
  const defaults = {};
  config.params({
    addOptionalParam(name, _, value) {
      defaults[name] = value;
      return this;
    },
  });
  const run = (args) =>
    config.run({
      signer: {
        provider: {
          getBlockNumber: async () => {
            blocks++;
            return 123;
          },
        },
      },
      log: { info() {}, warn() {} },
      args: { ...defaults, ...args },
    });
  return { run, prices, blocks: () => blocks };
}

test("WETH profiles override shared settings at the same 60% utilisation", async () => {
  const { run, prices, blocks } = fixture();
  await run({
    tranche: true,
    dryrun: true,
    amount: 30,
    buyAmount: 5,
    lidoLadder: "50:2,70:4",
    etherfiLadder: "50:4,70:6",
    etherfiTranchePct: 25,
    lidoCapTolerance: 0.1,
  });
  assert.equal(blocks(), 1);
  assert.deepEqual(
    prices.map((p) => [
      p.base,
      p.maxBuyPrice,
      p.buyAmount,
      p.liquidityQuoteAmount,
      p.amount,
      p.buyCapToleranceBps,
    ]),
    [
      ["STETH", "0.9997", weth("14"), "14.0", "14.0", 1000],
      ["WSTETH", "0.9997", weth("14"), "14.0", "11.2", 1000],
      ["EETH", "0.9995", weth("10"), "10.0", "10.0", 2500],
      ["WEETH", "0.9995", weth("10"), "10.0", "8.0", 2500],
    ],
  );
  assert.ok(prices.every((p) => p.blockTag === 123 && p.dryrun));
});

test("WETH quote minimum never raises the cap above available WETH", async () => {
  const { run, prices } = fixture("0.125");
  await run({ tranche: true, bases: "weETH", maxBuyPrice: 0.9993 });
  assert.equal(prices[0].buyAmount, weth("0.125"));
  assert.equal(prices[0].amount, "0.8");
  assert.equal(prices[0].liquidityQuoteAmount, "1.0");
  assert.equal(prices[0].maxBuyPrice, "0.9993");
});

test("invalid second profile stops all price submissions", async () => {
  const { run, prices } = fixture();
  await assert.rejects(
    run({ tranche: true, etherfiLadder: "50:101" }),
    /below --min-buy-price.*EETH/,
  );
  await assert.rejects(
    run({ tranche: true, etherfiCapTolerance: 1 }),
    /Cap tolerance/,
  );
  assert.equal(prices.length, 0);
});

test("WETH schedules retain fixed amounts and aggregator defaults without opt-in", async () => {
  const { run, prices, blocks } = fixture();
  await run({ amount: 30, buyAmount: 10, bases: "stETH,eETH" });
  assert.equal(blocks(), 0);
  assert.deepEqual(
    prices.map((p) => [
      p.amount,
      p.buyAmount,
      p.inch,
      p.kyber,
      p.maxBuyPrice,
      p.blockTag,
    ]),
    [
      [30, 10, true, false, 0.9999, "latest"],
      [30, 10, false, true, 0.9998, "latest"],
    ],
  );
});
