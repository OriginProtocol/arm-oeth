const assert = require("node:assert/strict");
const { test } = require("node:test");
const { Interface } = require("ethers");

const { collectMorphoRewards } = require("../../src/js/tasks/rewards");

const armAddress = "0x0000000000000000000000000000000000000001";
const activeMarket = "0x0000000000000000000000000000000000000002";
const wrapper = "0x0000000000000000000000000000000000000003";
const token = "0x0000000000000000000000000000000000000004";
const otherArm = "0x0000000000000000000000000000000000000005";
const harvester = "0x0000000000000000000000000000000000000006";
const marketId = async () => `0x${"11".repeat(32)}`;

function sendingCollectRewards(t) {
  const collectRewards = t.mock.fn(async () => ({
    wait: async () => ({ status: 1, gasUsed: 0n }),
  }));
  collectRewards.staticCall = t.mock.fn(async () => [0n]);
  return collectRewards;
}

function mockMarkets(t, markets, armName = "USDC") {
  const signer = {};
  const arm = {
    activeMarket: t.mock.fn(async () => activeMarket),
    getAddress: async () => armAddress,
  };
  const previousEthers = globalThis.ethers;
  globalThis.ethers = {
    provider: { getNetwork: async () => ({ chainId: 1n }) },
    getContractAt: async (_abi, address, runner) => {
      if (runner === undefined) return arm;
      assert.equal(runner, signer);
      assert.ok(markets[address], `unexpected market ${address}`);
      return markets[address];
    },
  };
  t.after(() => {
    globalThis.ethers = previousEthers;
  });
  return { arm, args: { arm: armName, tokens: token, signer } };
}

test("collectRewards rejects an incompatible USDC active market before sending", async (t) => {
  const revert = new Error("execution reverted");
  const collectRewards = t.mock.fn();
  const { args } = mockMarkets(t, {
    [activeMarket]: {
      arm: async () => {
        throw revert;
      },
      collectRewards,
    },
  });

  await assert.rejects(() => collectMorphoRewards(args), {
    message:
      /Could not read arm\(\) on USDC market .*Pass --market <wrapper-address>/,
    cause: revert,
  });
  assert.equal(collectRewards.mock.callCount(), 0);
});

test("collectRewards accepts an explicit USDC wrapper without reading the active market", async (t) => {
  const collectRewards = sendingCollectRewards(t);
  const { arm, args } = mockMarkets(t, {
    [wrapper]: { arm: async () => armAddress, marketId, collectRewards },
  });

  await collectMorphoRewards({ ...args, market: wrapper });

  assert.equal(arm.activeMarket.mock.callCount(), 0);
  assert.equal(collectRewards.mock.callCount(), 1);
  assert.deepEqual(collectRewards.mock.calls[0].arguments, [[token]]);
});

test("collectRewards sends to a WETH Morpho Blue wrapper when the signer is the harvester", async (t) => {
  const collectRewards = sendingCollectRewards(t);
  const { arm, args } = mockMarkets(
    t,
    { [wrapper]: { arm: async () => armAddress, marketId, collectRewards } },
    "WETH",
  );

  await collectMorphoRewards({ ...args, market: wrapper });

  assert.equal(arm.activeMarket.mock.callCount(), 0);
  assert.equal(collectRewards.staticCall.mock.callCount(), 1);
  assert.equal(collectRewards.mock.callCount(), 1);
  assert.deepEqual(collectRewards.mock.calls[0].arguments, [[token]]);
});

test("collectRewards gives the harvester Safe calldata instead of sending when the signer is not the harvester", async (t) => {
  // MorphoBlueMarket.collectRewards reverts with OnlyHarvester() for any caller but the harvester.
  const revert = Object.assign(new Error("execution reverted"), {
    data: "0xbc4583db",
  });
  const collectRewards = t.mock.fn();
  collectRewards.staticCall = t.mock.fn(async () => {
    throw revert;
  });
  const { args } = mockMarkets(t, {
    [wrapper]: {
      arm: async () => armAddress,
      marketId,
      harvester: async () => harvester,
      collectRewards,
    },
  });
  const data = new Interface([
    "function collectRewards(address[] tokens)",
  ]).encodeFunctionData("collectRewards", [[token]]);

  await assert.rejects(
    () => collectMorphoRewards({ ...args, market: wrapper }),
    (error) => {
      assert.match(
        error.message,
        new RegExp(`Only the harvester ${harvester}`),
      );
      assert.match(error.message, /No transaction was sent/);
      assert.match(error.message, new RegExp(`to: +${wrapper}`));
      assert.match(error.message, new RegExp(`data: +${data}`));
      assert.equal(error.cause, revert);
      return true;
    },
  );
  assert.equal(collectRewards.mock.callCount(), 0);
});

test("collectRewards rethrows other simulation reverts without sending", async (t) => {
  const revert = Object.assign(new Error("execution reverted"), {
    data: "0x08c379a0",
  });
  const collectRewards = t.mock.fn();
  collectRewards.staticCall = t.mock.fn(async () => {
    throw revert;
  });
  const { args } = mockMarkets(
    t,
    { [wrapper]: { arm: async () => armAddress, marketId, collectRewards } },
    "WETH",
  );

  await assert.rejects(
    () => collectMorphoRewards({ ...args, market: wrapper }),
    revert,
  );
  assert.equal(collectRewards.mock.callCount(), 0);
});

test("collectRewards rejects a wrapper of another ARM before sending", async (t) => {
  const collectRewards = t.mock.fn();
  const { args } = mockMarkets(
    t,
    { [wrapper]: { arm: async () => otherArm, collectRewards } },
    "WETH",
  );

  await assert.rejects(
    () => collectMorphoRewards({ ...args, market: wrapper }),
    { message: /does not belong to the WETH ARM/ },
  );
  assert.equal(collectRewards.mock.callCount(), 0);
});

test("collectRewards rejects a WETH active market that is not a Morpho Blue wrapper", async (t) => {
  const revert = new Error("execution reverted");
  const collectRewards = t.mock.fn();
  // The MetaMorpho wrapper: arm() is the WETH ARM, but there is no marketId().
  const { args } = mockMarkets(
    t,
    {
      [activeMarket]: {
        arm: async () => armAddress,
        marketId: async () => {
          throw revert;
        },
        collectRewards,
      },
    },
    "WETH",
  );

  await assert.rejects(() => collectMorphoRewards(args), {
    message:
      /is not a WETH Morpho Blue wrapper\. Pass --market <wrapper-address>/,
    cause: revert,
  });
  assert.equal(collectRewards.mock.callCount(), 0);
});

test("the retired standalone EtherFi ARM is rejected by name", async () => {
  for (const arm of ["EtherFi", "etherfi", "ether_fi", "ether-fi"]) {
    await assert.rejects(
      collectMorphoRewards({ arm, signer: {} }),
      /EtherFi ARM is retired/,
    );
  }
});
