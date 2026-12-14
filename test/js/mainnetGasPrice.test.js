const assert = require("node:assert/strict");
const { test } = require("node:test");
const { parseUnits } = require("ethers");
require("hardhat");

const { createActionHandler } = require("../../src/js/tasks/lib/action");
const { resolveMainnetARM } = require("../../src/js/tasks/lib/arm");
const { mainnet } = require("../../src/js/utils/addresses");

const CAP_ENV = "NONCE_QUEUE_MAX_GAS_PRICE_GWEI_CHAIN_1";
const gwei = (amount) => parseUnits(String(amount), "gwei");

function setEnv(t, key, value) {
  const original = process.env[key];
  if (value === undefined) delete process.env[key];
  else process.env[key] = value;
  t.after(() => {
    if (original === undefined) delete process.env[key];
    else process.env[key] = original;
  });
}

function fixture(t, { limit = 5, runnerCap, queued, run } = {}) {
  setEnv(t, CAP_ENV, runnerCap);
  setEnv(t, "NONCE_QUEUE_MAX_PRIORITY_FEE_GWEI_CHAIN_1", undefined);
  setEnv(t, "DATABASE_URL", queued ? "test" : undefined);
  const sent = [];
  let baseFee = gwei(3);
  const signer = {
    provider: {
      getNetwork: async () => ({ chainId: 1n }),
      getBlock: async () => ({ baseFeePerGas: baseFee }),
      getFeeData: async () => ({ maxPriorityFeePerGas: gwei(1) }),
    },
    sendTransaction: async (tx) => {
      sent.push({ tx, queueCap: process.env[CAP_ENV] });
    },
  };
  const tx = { gasLimit: 42000n };
  const handler = createActionHandler(
    {
      name: "testMainnetGasPrice",
      chains: [1],
      maxGasPrice: limit,
      run: run ?? (({ signer }) => signer.sendTransaction(tx)),
    },
    { getSigner: async () => signer },
  );
  return {
    handler,
    sent,
    setBaseFee: (value) => {
      baseFee = gwei(value);
    },
  };
}

test("caps initial gas fees and respects the lower runner cap for replacements", async (t) => {
  const { handler, sent } = fixture(t, { runnerCap: "5", queued: true });

  await handler({ maxGasPrice: 10 });
  await handler({ maxGasPrice: 4 });

  assert.deepEqual(
    sent,
    [5, 4].map((cap) => ({
      tx: {
        gasLimit: 42000n,
        maxFeePerGas: gwei(cap),
        maxPriorityFeePerGas: gwei(1),
      },
      queueCap: String(cap),
    })),
  );
  assert.equal(process.env[CAP_ENV], "5");
});

test("rejects a fractional runner gas cap before submission", async (t) => {
  const { handler, sent } = fixture(t, { runnerCap: "2.5", queued: true });

  await assert.rejects(handler({}), {
    message: `${CAP_ENV} must be a non-negative whole number in gwei`,
  });

  assert.deepEqual(sent, []);
  assert.equal(process.env[CAP_ENV], "2.5");
});

test("skips submission when the current fees exceed the cap", async (t) => {
  const { handler, sent, setBaseFee } = fixture(t, { queued: true });
  setBaseFee(5);

  await handler({});

  assert.deepEqual(sent, []);
  assert.equal(process.env[CAP_ENV], undefined);
});

for (const limit of [
  { gwei: 50, arm: "Ethena" },
  { gwei: 30, arm: "USDC" },
]) {
  test(`applies the ${limit.arm} default and supports the legacy EtherFi proxy`, async (t) => {
    const { handler, sent, setBaseFee } = fixture(t, {
      limit,
      run: async ({ signer, args }) => {
        const arm = resolveMainnetARM({ arm: args.arm, signer });
        await signer.sendTransaction({ to: await arm.contract.getAddress() });
      },
    });
    setBaseFee(27);

    await handler({ arm: "etherfi" });
    await handler({ arm: limit.arm.toLowerCase() });
    await handler({ arm: "EtherFi", maxGasPrice: 28 });

    assert.equal(sent[0].tx.to, mainnet.etherfiARM);
    assert.equal(sent[2].tx.to, mainnet.etherfiARM);
    assert.deepEqual(
      sent.map(({ tx }) => tx.maxFeePerGas),
      [undefined, gwei(limit.gwei), gwei(28)],
    );
  });
}
