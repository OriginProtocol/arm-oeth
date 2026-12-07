const assert = require("node:assert/strict");
const { test } = require("node:test");
const fs = require("node:fs");
const path = require("node:path");
const Module = require("node:module");
const ts = require("typescript");
const ethers = require("ethers");
const { parseUnits, formatUnits } = ethers;
const { mainnet } = require("../../src/js/utils/addresses");
const armUtils = require("../../src/js/utils/arm");
const { resolveARMTranche } = require("../../src/js/utils/armTranchePricing");

const usdc = (value) => parseUnits(String(value), 6);
const price = (value) => parseUnits(String(value), 36);
const adapterAddress = "0x0000000000000000000000000000000000000123";
const bases = {
  PYUSD: [mainnet.PYUSD, 6],
  USDG: [mainnet.USDG, 6],
  USDE: [mainnet.USDe, 18],
  SUSDE: [mainnet.sUSDe, 18],
};
const trancheDefaults = {
  tranchePctBps: 3500,
  trancheStepWei: usdc(25000),
  trancheMinWei: usdc(25000),
  ladder: "50:2.5,70:3.5,85:5",
  ladderStepBps100: 25,
};

const fixture = (
  base = "SUSDE",
  {
    liquid = 200000,
    total = 1000000,
    outstanding = 0,
    rate = base === "SUSDE" ? "1.25" : "1",
  } = {},
) => {
  const calls = [];
  const [baseAddress, baseDecimals] = bases[base];
  const exchangeRate = parseUnits(rate, 18);
  const atBlock = (method, opts) =>
    calls.push({ method, blockTag: opts.blockTag });
  const arm = {
    runner: "runner",
    getReserves: async (address, opts) => {
      assert.equal(address, baseAddress);
      atBlock("getReserves", opts);
      return [usdc(liquid), parseUnits("1000000", baseDecimals)];
    },
    totalAssets: async (opts) => {
      atBlock("totalAssets", opts);
      return usdc(total);
    },
    reservedWithdrawLiquidity: async (opts) => {
      atBlock("reservedWithdrawLiquidity", opts);
      return usdc(outstanding);
    },
  };
  const context = {
    version: "multiBase",
    arm,
    armName: "USDC",
    baseSymbol: base,
    baseAddress,
    liquidityAddress: mainnet.USDC,
    config: {
      adapter: adapterAddress,
      baseAssetDecimals: baseDecimals,
      peggedToLiquidityAsset: base !== "SUSDE",
      crossPrice: price(1),
      buyPrice: price("0.99955"),
      sellPrice: price(1),
      buyLiquidityRemaining: usdc(75000),
      sellLiquidityRemaining: armUtils.MAX_SWAP_LIQUIDITY,
    },
  };
  const adapter = {
    convertToShares: async (assets, opts) => {
      atBlock("convertToShares", opts);
      calls.push({ quoteAssets: assets });
      return (
        (assets * 10n ** BigInt(baseDecimals) * 10n ** 18n) /
        (10n ** 6n * exchangeRate)
      );
    },
    convertToAssets: async (shares, opts) => {
      atBlock("convertToAssets", opts);
      return (
        (shares * exchangeRate * 10n ** 6n) /
        (10n ** BigInt(baseDecimals) * 10n ** 18n)
      );
    },
  };
  const resolveArmBaseFn = async (options) => {
    atBlock("resolveArmBase", options);
    return context;
  };
  const tokenDecimalsFn = async (address, runner, blockTag) => {
    assert.equal(runner, "runner");
    calls.push({ method: "decimals", blockTag });
    return address === mainnet.USDC ? 6 : baseDecimals;
  };
  const options = {
    arm,
    armName: "USDC",
    base,
    blockTag: 321,
    ...trancheDefaults,
    resolveArmBaseFn,
    adapterContractFn: async () => adapter,
    tokenDecimalsFn,
  };
  return { options, arm, context, adapter, calls, baseDecimals, exchangeRate };
};

for (const base of Object.keys(bases)) {
  test(`${base}: tranche is USDC-denominated and DEX quotes use correctly converted base shares`, async () => {
    const { options, calls, baseDecimals, exchangeRate } = fixture(base);
    const result = await resolveARMTranche(options);
    assert.equal(result.buyAmount, usdc(75000));
    assert.equal(
      result.amount,
      formatUnits(
        (usdc(75000) * 10n ** BigInt(baseDecimals) * 10n ** 18n) /
          (10n ** 6n * exchangeRate),
        baseDecimals,
      ),
    );
    assert.equal(result.utilisationBps, 8000);
    assert.equal(result.maxBuyPrice, "0.99955");
    for (const call of calls.filter((call) => call.method))
      assert.equal(call.blockTag, 321, call.method);
  });
}

test("tranche maths and ladder results are identical for equivalent 6- and 18-decimal liquidity", async () => {
  const { options } = fixture("USDE");
  const six = await resolveARMTranche(options);
  const scale = 10n ** 12n;
  const eighteen = await resolveARMTranche({
    ...options,
    liquidityDecimals: 18,
    trancheStepWei: trancheDefaults.trancheStepWei * scale,
    trancheMinWei: trancheDefaults.trancheMinWei * scale,
    arm: {
      runner: "runner",
      getReserves: async () => [usdc(200000) * scale, 0n],
      totalAssets: async () => usdc(1000000) * scale,
      reservedWithdrawLiquidity: async () => 0n,
    },
    adapterContractFn: async () => ({
      convertToShares: async (assets) => assets,
    }),
  });
  assert.equal(six.buyAmount * scale, eighteen.buyAmount);
  assert.equal(six.amount, eighteen.amount);
  assert.equal(six.utilisationBps, eighteen.utilisationBps);
  assert.equal(six.maxBuyPrice, eighteen.maxBuyPrice);
});

test("LP withdrawal reserves are excluded from both sides of utilisation", async () => {
  const { options } = fixture("PYUSD", {
    liquid: 500000,
    total: 1000000,
    outstanding: 500000,
  });
  const result = await resolveARMTranche(options);
  assert.equal(result.utilisationBps, 0);
  assert.equal(result.buyAmount, usdc(175000));
  assert.equal(result.maxBuyPrice, "0.99975");
});

test("ladder interpolates and quantises while a tighter absolute price guard wins", async () => {
  const { options } = fixture("USDG", { outstanding: 100000 });
  const result = await resolveARMTranche(options);
  assert.equal(result.utilisationBps, 7778);
  assert.equal(result.ladderBps100, 425);
  assert.equal(result.maxBuyPrice, "0.999575");
  assert.equal(
    (await resolveARMTranche({ ...options, maxBuyPrice: "0.9994" }))
      .maxBuyPrice,
    "0.9994",
  );
});

for (const liquid of [0, 500, 20000]) {
  test(`low liquidity (${liquid} USDC): cap stays liquid and quote is floored at 1,000 USDC`, async () => {
    const { options, calls } = fixture("SUSDE", { liquid });
    const result = await resolveARMTranche(options);
    assert.equal(result.buyAmount, usdc(liquid));
    assert.equal(
      calls.find((call) => call.quoteAssets !== undefined).quoteAssets,
      usdc(Math.max(liquid, 1000)),
    );
  });
}

test("base decimals fall back to the token at the pinned block when absent from the config", async () => {
  const { options, context, calls } = fixture("PYUSD");
  delete context.config.baseAssetDecimals;
  const result = await resolveARMTranche(options);
  assert.equal(result.amount, "75000.0");
  assert.equal(calls.filter((call) => call.method === "decimals").length, 2);
});

// Load the real action/core pricing code with chain and DEX boundaries replaced.
// No tasks are registered globally, and no network requests or transactions are sent.
const loadWith = (relativePath, mocks) => {
  const filename = path.resolve(__dirname, relativePath);
  const mod = new Module(filename, module);
  mod.filename = filename;
  mod.paths = Module._nodeModulePaths(path.dirname(filename));
  const requireOriginal = mod.require.bind(mod);
  mod.require = (name) =>
    Object.hasOwn(mocks, name) ? mocks[name] : requireOriginal(name);
  const source = fs.readFileSync(filename, "utf8");
  mod._compile(
    filename.endsWith(".ts")
      ? ts.transpileModule(source, {
          compilerOptions: {
            module: ts.ModuleKind.CommonJS,
            target: ts.ScriptTarget.ES2022,
          },
        }).outputText
      : source,
    filename,
  );
  return mod.exports;
};

const actionFixture = (base, setup = {}) => {
  const f = fixture(base, { liquid: setup.liquid, rate: setup.rate });
  const sent = [];
  const dex = [];
  const warnings = [];
  const quoteRequests = [];
  const aggregatorMocks = {
    axios: {
      get: async (_url, { params }) => {
        quoteRequests.push(params);
        const isBuy = (params.tokenIn ?? params.src) === mainnet.USDC;
        const input = BigInt(params.amountIn ?? params.amount);
        const output = isBuy
          ? (input * 10n ** BigInt(f.baseDecimals) * 10n ** 18n) /
            (10n ** 6n * f.exchangeRate)
          : (input * f.exchangeRate * 10n ** 6n) /
            (10n ** BigInt(f.baseDecimals) * 10n ** 18n);
        return {
          data: {
            data: {
              routeSummary: { amountOut: output.toString(), gas: "100000" },
            },
            dstAmount: output.toString(),
            gas: "100000",
          },
        };
      },
    },
    "./time": { sleep: async () => {} },
    "../utils/time": { sleep: async () => {} },
  };
  const realAggregator = setup.realAggregator
    ? loadWith(
        `../../src/js/utils/${setup.realAggregator === "inch" ? "1Inch" : "kyber"}.js`,
        aggregatorMocks,
      )
    : undefined;
  const tokenContract = class {
    constructor(address) {
      return {
        decimals: async (opts) => {
          f.calls.push({ method: "coreDecimals", blockTag: opts.blockTag });
          return address === mainnet.USDC ? 6 : f.baseDecimals;
        },
      };
    }
  };
  const core = loadWith("../../src/js/tasks/armPrices.js", {
    ethers: { ...ethers, Contract: tokenContract },
    "../utils/arm": {
      ...armUtils,
      resolveArmBase: f.options.resolveArmBaseFn,
      adapterContract: f.options.adapterContractFn,
      setArmPrices: async (options) => {
        sent.push(options);
        return {};
      },
    },
    "../utils/kyber":
      setup.realAggregator === "kyber"
        ? realAggregator
        : {
            getKyberPrices: async (...args) => {
              dex.push(args);
              const rate = f.exchangeRate;
              return {
                sellPrice:
                  (parseUnits(setup.dexSell ?? "0.9999", 18) * rate) /
                  10n ** 18n,
                buyPrice: (parseUnits("1.0001", 18) * rate) / 10n ** 18n,
                midPrice: rate,
              };
            },
          },
    ...(setup.realAggregator === "inch"
      ? { "../utils/1Inch": realAggregator }
      : {}),
    "../utils/txLogger": { logTxDetails: async () => {} },
  });
  const configs = [];
  loadWith("../../src/js/tasks/actions/setPricesUSDC.ts", {
    ethers: {
      ethers: {
        ...ethers,
        Contract: class {
          constructor() {
            return f.arm;
          }
        },
      },
    },
    "hardhat/config": {
      types: { float: "float", boolean: "boolean", string: "string" },
    },
    "../lib/action": { action: (config) => configs.push(config) },
    "../armPrices": core,
    "../../utils/armTranchePricing": {
      resolveARMTranche: (options) =>
        resolveARMTranche({ ...f.options, ...options }),
    },
  });
  const config = configs.find(
    (config) => config.name === `setPricesUSDC${base}`,
  );
  const defaults = {};
  const builder = {
    addOptionalParam: (name, description, value) => {
      defaults[name] = value;
      return builder;
    },
  };
  config.params(builder);
  const run = (args = {}) =>
    config.run({
      signer: { provider: { getBlockNumber: async () => 321 } },
      log: { info: () => {}, warn: (message) => warnings.push(message) },
      args: { ...defaults, ...args },
    });
  return {
    ...f,
    sent,
    dex,
    warnings,
    defaults,
    configs,
    run,
    quoteRequests,
    realAggregator,
  };
};

for (const base of Object.keys(bases)) {
  test(`${base} action: opt-in tranche controls the real pricing path and preserves pinned reads`, async () => {
    const { run, sent, dex, defaults, calls, baseDecimals, context } =
      actionFixture(base);
    assert.equal(defaults.tranche, false);
    assert.equal(defaults.tranchePct, 35);
    assert.equal(defaults.trancheStep, 25000);
    assert.equal(defaults.trancheMin, 25000);
    assert.equal(defaults.ladder, "50:2.5,70:3.5,85:5");
    assert.equal(defaults.ladderStep, 0.25);
    assert.equal(defaults.capTolerance, 0.25);
    // Force a refresh so the exact target reaches the transaction boundary.
    context.config.buyLiquidityRemaining = 0n;
    await run({
      tranche: true,
      buyPrice: undefined,
      sellPrice: undefined,
      tranchePct: 50,
    });
    assert.equal(sent.length, 1);
    assert.equal(sent[0].buyAmount, usdc(100000));
    assert.equal(sent[0].buyPrice, price("0.99955"));
    assert.equal(sent[0].sellPrice, price(1));
    assert.equal(dex[0][0], base === "SUSDE" ? "80000.0" : "100000.0");
    assert.equal(dex[0][2], baseDecimals);
    assert.equal(dex[0][3], 6);
    assert.equal(dex[0][4], "100000.0");
    for (const call of calls.filter((call) => call.method))
      assert.equal(call.blockTag, 321, call.method);
  });
}

test("tranche mode warns and replaces explicit cap/quote sizes; dry-run sends nothing", async () => {
  const { run, sent, warnings, dex } = actionFixture("SUSDE");
  await run({ tranche: true, buyAmount: 123, amount: 456, dryrun: true });
  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /ignored/);
  assert.equal(dex[0][0], "60000.0");
  assert.equal(sent.length, 0);
});

test("non-tranche pricing retains explicit limits and amounts", async () => {
  const { run, sent, dex } = actionFixture("PYUSD");
  await run({ buyAmount: 12345, amount: 1234 });
  assert.equal(sent[0].buyAmount, usdc(12345));
  assert.equal(sent[0].buyPrice, price("0.99992"));
  assert.equal(dex[0][0], "1234");
});

test("manual price pairs bypass DEX/ladder prices while tranche sizing still applies", async () => {
  const { run, sent, dex } = actionFixture("SUSDE");
  await run({ tranche: true, ladder: "50:30", buyPrice: 0.9998, sellPrice: 1 });
  assert.equal(sent[0].buyPrice, price("0.9998"));
  assert.equal(sent[0].buyAmount, usdc(75000));
  assert.deepEqual(dex, []);
});

test("DEX prices can widen the discount beyond the ladder and tighter max guards win", async () => {
  const widened = actionFixture("SUSDE", { dexSell: "0.999" });
  await widened.run({ tranche: true });
  assert.equal(widened.sent[0].buyPrice, price("0.99902"));
  const guarded = actionFixture("USDE");
  await guarded.run({ tranche: true, maxBuyPrice: 0.9994 });
  assert.equal(guarded.sent[0].buyPrice, price("0.9994"));
});

test("automatic tranche pricing rejects a buy ceiling below the floor", async () => {
  const { run, sent } = actionFixture("USDE", {
    liquid: 100000,
    realAggregator: "kyber",
  });
  await assert.rejects(
    run({ tranche: true, ladder: "50:30" }),
    /buy ceiling 0\.997 is below --min-buy-price 0\.998/,
  );
  assert.equal(sent.length, 0);

  await run({ tranche: true, ladder: "50:30", minBuyPrice: 0.997 });
  assert.equal(sent.length, 1);
  assert.equal(sent[0].buyPrice, price("0.997"));
});

test("buy caps refresh only past 25% consumption, or when the computed tranche shrinks", async () => {
  for (const [remaining, shouldSend] of [
    [75000, false],
    [56250, false],
    [56249, true],
    [100000, true],
  ]) {
    const { run, context, sent } = actionFixture("USDG");
    context.config.buyLiquidityRemaining = usdc(remaining);
    await run({ tranche: true });
    assert.equal(
      sent.length,
      shouldSend ? 1 : 0,
      `${remaining} USDC remaining`,
    );
  }
});

test("independent actions support different tranche percentages and leave unlimited sell caps alone", async () => {
  const a = actionFixture("USDE");
  const b = actionFixture("USDG");
  b.context.config.buyLiquidityRemaining = 0n;
  await a.run({ tranche: true, tranchePct: 25 });
  await b.run({ tranche: true, tranchePct: 50 });
  assert.equal(a.sent[0].buyAmount, usdc(50000));
  assert.equal(b.sent[0].buyAmount, usdc(100000));
  assert.equal(a.sent[0].sellAmount, armUtils.MAX_SWAP_LIQUIDITY);
});

const withTestAPIKey = async (run) => {
  const previous = process.env.ONEINCH_API_KEY;
  process.env.ONEINCH_API_KEY = "test-key-http-is-mocked";
  try {
    await run();
  } finally {
    if (previous === undefined) delete process.env.ONEINCH_API_KEY;
    else process.env.ONEINCH_API_KEY = previous;
  }
};

for (const aggregator of ["kyber", "inch"]) {
  test(`${aggregator}: real pricing path handles a non-round sUSDe exchange rate without losing precision`, async () => {
    await withTestAPIKey(async () => {
      const f = actionFixture("SUSDE", {
        realAggregator: aggregator,
        rate: "1.234567890123456789",
      });
      f.context.config.buyLiquidityRemaining = 0n;
      await f.run({ tranche: true, inch: aggregator === "inch" });
      assert.equal(f.quoteRequests.length, 2);
      assert.equal(
        f.quoteRequests[0].amountIn ?? f.quoteRequests[0].amount,
        "75000000000",
      );
      assert.equal(
        f.quoteRequests[1].amountIn ?? f.quoteRequests[1].amount,
        "60750000546750004976032",
      );
      assert.equal(f.sent.length, 1);
      assert.equal(f.sent[0].buyAmount, usdc(75000));
      assert.equal(f.sent[0].buyPrice, price("0.99955"));
    });
  });

  test(`${aggregator}: deployed sUSDe conversion regression preserves each direction's exact atomic amount`, async () => {
    await withTestAPIKey(async () => {
      const f = actionFixture("SUSDE", { realAggregator: aggregator });
      // convertToShares(75,000e18) on mainnet sUSDe at block 26,531,928.
      const amount = "59475.625177804244112335";
      const assets = { liquid: mainnet.USDC, base: mainnet.sUSDe };
      if (aggregator === "kyber") {
        await f.realAggregator.getKyberPrices(amount, assets, 18, 6, "75000");
      } else {
        await f.realAggregator.get1InchPrices(
          amount,
          assets,
          0n,
          1,
          18,
          6,
          "75000",
        );
      }
      assert.equal(
        f.quoteRequests[0].amountIn ?? f.quoteRequests[0].amount,
        "75000000000",
      );
      assert.equal(
        f.quoteRequests[1].amountIn ?? f.quoteRequests[1].amount,
        "59475625177804244112335",
      );
    });
  });

  test(`${aggregator}: callers omitting the new liquidity amount retain scalar quote behaviour`, async () => {
    await withTestAPIKey(async () => {
      const f = actionFixture("USDE", { realAggregator: aggregator });
      const assets = { liquid: mainnet.USDC, base: mainnet.USDe };
      if (aggregator === "kyber") {
        await f.realAggregator.getKyberPrices("123.456789", assets, 18, 6);
      } else {
        await f.realAggregator.get1InchPrices(
          "123.456789",
          assets,
          0n,
          1,
          18,
          6,
        );
      }
      assert.equal(
        f.quoteRequests[0].amountIn ?? f.quoteRequests[0].amount,
        "123456789",
      );
      assert.equal(
        f.quoteRequests[1].amountIn ?? f.quoteRequests[1].amount,
        "123456789000000000000",
      );
    });
  });
}
