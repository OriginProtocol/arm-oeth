const assert = require("node:assert/strict");
const { test } = require("node:test");
const ethers = require("ethers");
const loadWith = require("./loadWith");
const { resolveARMTranche } = require("../../src/js/utils/armTranchePricing");

const armUtils = require("../../src/js/utils/arm");
const { mainnet } = require("../../src/js/utils/addresses");
const { MAX_SWAP_LIQUIDITY } = armUtils;
const weth = ethers.parseEther;
const price = (value) => ethers.parseUnits(value, 36);

function fixture(liquid = "40", engine) {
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
    "../armPrices": engine ?? { setPrices: (options) => prices.push(options) },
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

// Exercise the action, DEX clients, price engine and setArmPrices together.
// Only the HTTP and contract calls are simulated.
function integration(base = "EETH", dexSell = "0.999699") {
  const wrapped = base === "WSTETH" || base === "WEETH";
  const token = {
    WSTETH: mainnet.wstETH,
    WEETH: mainnet.weETH,
    EETH: mainnet.eETH,
  }[base];
  const config = {
    baseAssetDecimals: 18,
    peggedToLiquidityAsset: !wrapped,
    adapter: "adapter",
    crossPrice: price("0.99996"),
    buyPrice: price(dexSell),
    sellPrice: price("0.99996"),
    buyLiquidityRemaining: weth("14"),
    sellLiquidityRemaining: MAX_SWAP_LIQUIDITY,
  };
  const sent = [];
  const quotes = [];
  const arm = {
    connect: () => arm,
    setPrices: async (address, buyPrice, sellPrice, buyAmount, sellAmount) => {
      assert.equal(address, token);
      sent.push({ buyPrice, sellPrice, buyAmount, sellAmount });
      Object.assign(config, {
        buyPrice,
        sellPrice,
        buyLiquidityRemaining: buyAmount,
        sellLiquidityRemaining: sellAmount,
      });
      return {};
    },
  };
  const mocks = {
    axios: {
      get: async (_, { params }) => {
        const source = params.tokenIn ?? params.src;
        const input = BigInt(params.amountIn ?? params.amount);
        quotes.push([source, input]);
        const assets = wrapped ? (input * 5n) / 4n : input;
        const output =
          source === mainnet.WETH
            ? wrapped
              ? (input * 4n) / 5n
              : input
            : (assets * weth(dexSell)) / weth("1");
        return {
          data: {
            dstAmount: String(output),
            data: { routeSummary: { amountOut: String(output) } },
          },
        };
      },
    },
    "./time": { sleep: async () => {} },
    "../utils/time": { sleep: async () => {} },
  };
  const engine = loadWith("../../src/js/tasks/armPrices.js", {
    ethers: {
      ...ethers,
      Contract: class {
        async decimals() {
          return 18;
        }
      },
    },
    "../utils/arm": {
      ...armUtils,
      resolveArmBase: async () => ({
        version: "multiBase",
        arm,
        baseSymbol: base,
        baseAddress: token,
        liquidityAddress: mainnet.WETH,
        config,
      }),
      adapterContract: () => ({
        convertToAssets: async (shares) => (shares * 5n) / 4n,
      }),
    },
    "../utils/kyber": loadWith("../../src/js/utils/kyber.js", mocks),
    "../utils/1Inch": loadWith("../../src/js/utils/1Inch.js", mocks),
    "../utils/txLogger": { logTxDetails: async () => {} },
  });
  const action = fixture("40", engine);
  const run = (args = {}) =>
    action.run({ bases: base, tranche: true, fee: 0.6, offset: 0, ...args });
  return { config, run, sent, quotes };
}

test("an on-chain price above the ladder ceiling bypasses tolerance even when the DEX target is below it", async () => {
  const { config, run, sent } = integration();
  config.buyPrice = price("0.999705");
  await run();
  assert.equal(sent.length, 1);
  assert.equal(sent[0].buyPrice, price("0.999699"));
  config.buyPrice = price("0.9997");
  await run();
  assert.equal(sent.length, 1);
});

test("a tighter guard overrides tolerance only for automatic tranche pricing", async () => {
  const { config, run, sent } = integration("EETH", "0.999649");
  config.buyPrice = price("0.999655");
  const guard = { maxBuyPrice: 0.99965 };
  await run({ ...guard, buyPrice: 0.999654, sellPrice: 0.99996 });
  assert.equal(sent.length, 0);
  await run(guard);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].buyPrice, price("0.999649"));
});

test("refresh the tranche only after consumption exceeds tolerance, respecting dry runs", async () => {
  const { config, run, sent } = integration();
  config.buyLiquidityRemaining = weth("10.5");
  await run();
  assert.equal(sent.length, 0);
  config.buyLiquidityRemaining--;
  await run({ dryrun: true });
  assert.equal(sent.length, 0);
  await run();
  assert.equal(sent.length, 1);
  assert.equal(sent[0].buyAmount, weth("14"));
});

test("one-time restoration reopens exhausted buys without resetting the sell cap", async () => {
  const { config, run, sent } = integration();
  config.buyLiquidityRemaining = 0n;
  config.sellLiquidityRemaining = weth("3");
  const restore = { tranche: false, amount: 30, restoreBuyCap: true };
  await run({ ...restore, dryrun: true });
  assert.equal(sent.length, 0);
  await run(restore);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].buyAmount, MAX_SWAP_LIQUIDITY);
  assert.equal(sent[0].sellAmount, weth("3"));
  await run(restore);
  config.buyLiquidityRemaining -= weth("10");
  await run({ tranche: false, amount: 30 });
  assert.equal(sent.length, 1);
});

test("restoration rejects conflicting buy limits", async () => {
  const { run, sent } = integration();
  await assert.rejects(run({ restoreBuyCap: true }), /restore-buy-cap/);
  await assert.rejects(
    run({ tranche: false, restoreBuyCap: true, buyAmount: 0, amount: 30 }),
    /restore-buy-cap/,
  );
  assert.equal(sent.length, 0);
});

for (const base of ["WSTETH", "WEETH"]) {
  for (const aggregator of ["inch", "kyber"]) {
    test(`${base} via ${aggregator} uses adapter-sized quotes and normalized prices`, async (t) => {
      const previous = process.env.ONEINCH_API_KEY;
      process.env.ONEINCH_API_KEY = "test";
      t.after(() => {
        if (previous === undefined) delete process.env.ONEINCH_API_KEY;
        else process.env.ONEINCH_API_KEY = previous;
      });
      const { config, run, quotes, sent } = integration(
        base,
        base === "WEETH" ? "0.996" : "0.998",
      );
      config.buyLiquidityRemaining = 0n;
      await run({ [aggregator]: true });
      assert.deepEqual(quotes, [
        [mainnet.WETH, weth("14")],
        [base === "WSTETH" ? mainnet.wstETH : mainnet.weETH, weth("11.2")],
      ]);
      // 1inch adds back the 10 bps Lido or 30 bps Ether.fi fee.
      const expected = {
        WSTETH: { kyber: "0.998", inch: "0.998998" },
        WEETH: { kyber: "0.996", inch: "0.998988" },
      }[base][aggregator];
      assert.equal(sent[0].buyPrice, price(expected));
      assert.equal(sent[0].buyAmount, weth("14"));
    });
  }
}
