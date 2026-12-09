const assert = require("node:assert/strict");
const { test } = require("node:test");
const {
  AbiCoder,
  Interface,
  ZeroAddress,
  ZeroHash,
  keccak256,
} = require("ethers");
const { ProviderError } = require("hardhat/internal/core/providers/errors");
const { mainnet } = require("../../src/js/utils/addresses");
const { getArmBaseSymbols } = require("../../src/js/utils/arm");
const { runForBases } = require("../../src/js/utils/priceActionUtils");
const {
  ADAPTER_ABI,
  buildOrder,
  createEthenaClient,
  estimateRedeemGasUSDC,
  recoverOrder,
} = require("../../src/js/utils/ethenaUSDC");
const {
  DEFAULT_ETHENA_GAS_TOLERANCE,
  settlePendingRequests,
  settleRequest,
  claimReadyRequests,
  requestForContext,
} = require("../../src/js/tasks/ethenaUSDCQueue");
const {
  runUSDCWithdrawalForBases,
  usdcWithdrawBases,
  usdcWithdrawalProtocol,
} = require("../../src/js/tasks/usdcQueue");

const address = "0x0000000000000000000000000000000000000123";
const unstaker = "0x0000000000000000000000000000000000000456";
const iface = new Interface(ADAPTER_ABI);
const legacyIface = new Interface([
  "event OrderAuthorized(uint256 indexed requestId,bytes32 indexed orderHash,uint128 nonce,uint128 usdcAmount)",
]);
const hashOrder = (order) =>
  keccak256(iface.encodeFunctionData("authorizeOrder", [0, order]));
const quote = () => ({
  rfq_id: "RFQ-TEST",
  side: "REDEEM",
  pair: "USDC/USDe",
  collateral_asset_address: mainnet.USDC,
  usde_address: mainnet.USDe,
  minting_contract_address: mainnet.ethenaMinting,
  collateral_amount: "99900000",
  usde_amount: "100000000000000000000",
});
const request = (overrides = {}) => ({
  shares: 80n * 10n ** 18n,
  assetsExpected: 100_000_000n,
  usdeAmount: 100n * 10n ** 18n,
  unstaker: ZeroAddress,
  orderHash: ZeroHash,
  nonce: 0n,
  usdcAmount: 0n,
  ...overrides,
});

const fixture = ({
  authorizationTarget = address,
  legacyAuthorization = false,
} = {}) => {
  const calls = [];
  const requests = [request()];
  const executed = new Set();
  const reserved = new Set();
  const transactions = new Map();
  const logs = [];
  let timestamp = 1000;
  let status = "not_found";
  let quoteNumber = 0;
  const tx = (name) => {
    calls.push(name);
    return { name };
  };
  const adapter = {
    getAddress: async () => address,
    asset: async () => mainnet.USDC,
    usde: async () => mainnet.USDe,
    maxRedeemFeeBps: async () => 10n,
    reservedNonces: async (nonce) => reserved.has(nonce),
    requests: async (id) => requests[Number(id)],
    nextPendingIndex: async () => 0n,
    totalRequests: async () => BigInt(requests.length),
    orderExecuted: async (id) => executed.has(Number(id)),
    claimUnstake: async (id) => {
      requests[Number(id)].unstaker = ZeroAddress;
      return tx("claimUnstake");
    },
    cancelOrder: async (id, expectedOrderHash) => {
      if (requests[Number(id)].orderHash !== expectedOrderHash)
        throw new Error("Adapter: order changed");
      requests[Number(id)].orderHash = ZeroHash;
      return tx("cancelOrder");
    },
    authorizeOrder: Object.assign(
      async (id, order) => {
        const hash = hashOrder(order);
        requests[Number(id)] = {
          ...requests[Number(id)],
          orderHash: hash,
          nonce: order.nonce,
          usdcAmount: order.collateral_amount,
        };
        reserved.add(order.nonce);
        const transactionHash = `tx-${transactions.size}`;
        transactions.set(transactionHash, {
          to: authorizationTarget,
          data:
            authorizationTarget === address
              ? iface.encodeFunctionData("authorizeOrder", [id, order])
              : "0x",
        });
        const eventIface = legacyAuthorization ? legacyIface : iface;
        const fields = [id, hash, order.nonce, order.collateral_amount];
        if (!legacyAuthorization) fields.push(order.expiry, order.order_id);
        const event = eventIface.encodeEventLog(
          eventIface.getEvent("OrderAuthorized"),
          fields,
        );
        logs.push({ ...event, transactionHash });
        return tx("authorizeOrder");
      },
      { staticCall: async () => calls.push("simulateAuthorization") },
    ),
  };
  const ctx = {
    adapter,
    minting: {
      getAddress: async () => mainnet.ethenaMinting,
      hashOrder: async (order) => hashOrder(order),
      verifyNonce: async () => [0n, 0n, 0n],
    },
    susde: {
      cooldownDuration: async () => 1000n,
      cooldowns: async () => ({ cooldownEnd: 2000n }),
    },
    arm: {
      claimBaseAssetRedeem: async (base, shares) => {
        calls.push({ claim: shares, base });
        return tx("claimBaseAssetRedeem");
      },
    },
    baseAddress: mainnet.sUSDe,
    provider: {
      getBlock: async () => ({ number: 100, timestamp }),
      getBlockNumber: async () => 100,
      getLogs: async ({ topics }) =>
        logs.filter((entry) =>
          topics.every((filter, i) =>
            Array.isArray(filter)
              ? filter.includes(entry.topics[i])
              : !filter || filter === entry.topics[i],
          ),
        ),
      getTransaction: async (hash) => transactions.get(hash),
    },
    api: {
      quote: async (benefactor, amount) => {
        calls.push({ quote: amount, benefactor });
        return { ...quote(), rfq_id: `RFQ-${++quoteNumber}` };
      },
      status: async () => status,
      submit: async (order) => {
        calls.push({ submitted: order });
        return { tx: "ethena-tx" };
      },
    },
    confirm: async (transaction) => calls.push(`confirmed:${transaction.name}`),
    log: () => {},
  };
  return {
    ctx,
    calls,
    requests,
    executed,
    logs,
    setTime: (value) => {
      timestamp = value;
    },
    setStatus: (value) => {
      status = value;
    },
  };
};

test("USDC withdrawal routing defaults to Paxos and supports explicit Ethena bases and discovery", async () => {
  assert.equal(usdcWithdrawalProtocol("USDE"), "ethena");
  assert.equal(usdcWithdrawalProtocol("SUSDE"), "ethena");
  assert.equal(usdcWithdrawalProtocol("PYUSD"), "paxos");
  assert.equal(usdcWithdrawalProtocol("USDG"), "paxos");
  assert.throws(() => usdcWithdrawalProtocol("STETH"), /Unsupported/);
  const arm = {
    getBaseAssets: async () => [mainnet.PYUSD, mainnet.USDe, mainnet.sUSDe],
  };
  assert.deepEqual((await usdcWithdrawBases({})).bases, ["PYUSD", "USDG"]);
  assert.deepEqual((await usdcWithdrawBases({ arm, bases: "all" })).bases, [
    "PYUSD",
    "USDE",
    "SUSDE",
  ]);
  assert.deepEqual((await usdcWithdrawBases({ arm, ethenaOnly: true })).bases, [
    "USDE",
    "SUSDE",
  ]);
  assert.deepEqual(
    (await usdcWithdrawBases({ arm, bases: " usde, SUSDE,USDE" })).bases,
    ["USDE", "SUSDE"],
  );
  await assert.rejects(
    usdcWithdrawBases({ arm, bases: "PYUSD", ethenaOnly: true }),
    /Unsupported/,
  );
});

test("USDC withdrawal discovery reports unsupported bases after processing supported ones", async () => {
  const arm = {
    getBaseAssets: async () => [
      mainnet.USDe,
      address,
      mainnet.PYUSD,
      mainnet.sUSDe,
      mainnet.stETH,
    ],
  };
  const visited = [];
  const options = { arm, armName: "USDC" };
  await assert.rejects(
    runUSDCWithdrawalForBases({
      ethenaOnly: true,
      actionName: "Settling Ethena withdrawals",
      options,
      fn: async ({ base }) => visited.push(base),
    }),
    new RegExp(`skipped unsupported registered bases: ${address}, STETH`),
  );
  assert.deepEqual(visited, ["USDE", "SUSDE"]);

  visited.length = 0;
  const failure = new Error("Request failed");
  await assert.rejects(
    runUSDCWithdrawalForBases({
      bases: "all",
      actionName: "Requesting withdrawals",
      options,
      fn: async ({ base }) => {
        visited.push(base);
        if (base === "USDE") throw failure;
      },
    }),
    (error) => {
      assert.match(error.message, new RegExp(`failed for 1 base.*${address}`));
      assert.equal(error.errors[0].cause, failure);
      return true;
    },
  );
  assert.deepEqual(visited, ["USDE", "PYUSD", "SUSDE"]);

  visited.length = 0;
  await assert.rejects(
    runUSDCWithdrawalForBases({
      bases: `USDE,${address},SUSDE`,
      actionName: "Claiming withdrawals",
      options,
      fn: async ({ base }) => visited.push(base),
    }),
    /Unsupported base asset/,
  );
  assert.deepEqual(visited, []);
});

test("USDC discovery propagates call failures while legacy discovery can fall back", async () => {
  for (const code of ["CALL_EXCEPTION", "BAD_DATA"]) {
    const failure = Object.assign(new Error("getBaseAssets failed"), { code });
    const arm = {
      getBaseAssets: async () => {
        throw failure;
      },
    };
    await assert.rejects(
      usdcWithdrawBases({ arm, bases: "all" }),
      (error) => error === failure,
    );
    await assert.rejects(
      usdcWithdrawBases({ arm, ethenaOnly: true }),
      (error) => error === failure,
    );
    assert.deepEqual((await usdcWithdrawBases({ arm })).bases, [
      "PYUSD",
      "USDG",
    ]);
    assert.deepEqual(await getArmBaseSymbols({ arm, armName: "USDC" }), [
      "PYUSD",
    ]);
  }
  await assert.rejects(
    usdcWithdrawBases({ arm: {}, bases: "all" }),
    /does not expose getBaseAssets/,
  );
  const emptyArm = { getBaseAssets: async () => [] };
  assert.deepEqual(await usdcWithdrawBases({ arm: emptyArm, bases: "all" }), {
    bases: [],
    skippedBases: [],
  });
});

test("RFQ uses the entire USDe request, preserves 18/6 decimal amounts and exact adapter addresses", async () => {
  const { ctx } = fixture();
  const order = await buildOrder({
    ...ctx,
    quote: quote(),
    amount: 100n * 10n ** 18n,
    timestamp: 1000,
  });
  assert.equal(order.usde_amount, 100n * 10n ** 18n);
  assert.equal(order.collateral_amount, 99_900_000n);
  assert.equal(order.benefactor, address);
  assert.equal(order.beneficiary, address);
  assert.equal(order.expiry, 1120);
  assert(order.nonce > 0n && order.nonce <= BigInt(Number.MAX_SAFE_INTEGER));
});

test("request amounts use 18-decimal shares and liquidity thresholds use 6-decimal USDC", async () => {
  const { ctx, calls } = fixture();
  ctx.api.quote = async () => {
    throw new Error("Requests must not need an RFQ");
  };
  ctx.arm.requestBaseAssetRedeem = async (base, shares) => {
    calls.push({ requested: shares, base });
    return { name: "request" };
  };
  ctx.arm.requestBaseAssetRedeem.staticCall = async (base, shares) => {
    calls.push({ simulated: shares, base });
    return [shares, 0n];
  };
  await requestForContext(ctx, { amount: "123.456789012345678901" });
  assert.equal(calls[0].simulated, 123456789012345678901n);
  assert.equal(
    calls.find((call) => call.requested).requested,
    123456789012345678901n,
  );
  calls.length = 0;
  await requestForContext(
    ctx,
    { minAmount: "100", thresholdAmount: 1000 },
    async (options) => {
      assert.equal(options.decimals, 18);
      assert.equal(options.liquidityDecimals, 6);
      return 200n * 10n ** 18n;
    },
  );
  assert.equal(
    calls.find((call) => call.requested).requested,
    200n * 10n ** 18n,
  );
  assert.equal(calls[0].simulated, 200n * 10n ** 18n);
  calls.length = 0;
  await requestForContext(ctx, {}, async () => 0n);
  assert.deepEqual(calls, []);

  const feeError = Object.assign(
    new Error("Adapter: expected costs exceed fee cap"),
    {
      code: "CALL_EXCEPTION",
      reason: "Adapter: expected costs exceed fee cap",
    },
  );
  ctx.arm.requestBaseAssetRedeem.staticCall = async () => {
    throw feeError;
  };
  await requestForContext(ctx, {}, async () => 500n * 10n ** 18n);
  assert(calls.every((call) => !call.requested));
  await assert.rejects(requestForContext(ctx, { amount: "500" }), feeError);

  const rpcError = new Error("RPC unavailable");
  ctx.arm.requestBaseAssetRedeem.staticCall = async () => {
    throw rpcError;
  };
  await assert.rejects(
    requestForContext(ctx, {}, async () => 1n),
    rpcError,
  );
});

const redeemCostFixture = ({
  fee = 2n,
  gas = 1_500_000n,
  grossAssets = 10_000_000_000n,
} = {}) => {
  const { ctx, calls } = fixture();
  ctx.baseSymbol = "USDE";
  Object.assign(ctx.adapter, {
    expectedRedeemFeeBps: async () => 2n,
    expectedRedeemGasUSDC: async () => 1_000_000n,
    MAX_USDE_PER_REQUEST: async () => 10_000_000n * 10n ** 18n,
    convertToAssets: async () => grossAssets,
    setExpectedRedeemCosts: async (newFee, newGas) => {
      calls.push([newFee, newGas]);
      return { name: "costs" };
    },
  });
  ctx.api.redeemFeeBps = async (benefactor) => {
    assert.equal(benefactor, address);
    return fee;
  };
  ctx.estimateGasUSDC = async () => gas;
  ctx.confirm = async ({ name }) => calls.push("confirmed " + name);
  ctx.arm.requestBaseAssetRedeem = Object.assign(
    async () => {
      calls.push("request");
      return { name: "request" };
    },
    {
      staticCall: async (_, amount) => {
        calls.push("simulate");
        return [amount, 0n];
      },
    },
  );
  return {
    calls,
    run: (tolerance = DEFAULT_ETHENA_GAS_TOLERANCE) =>
      requestForContext(
        ctx,
        { tolerance },
        async () => grossAssets * 10n ** 12n,
      ),
  };
};

test("Ethena refreshes costs on the gas tolerance boundary or any fee change", async () => {
  for (const [estimate, tolerance, expectedCosts] of [
    [{ gas: 1_499_999n }, undefined, null],
    [{ gas: 1_500_000n }, undefined, [2n, 1_500_000n]],
    [{ gas: 500_000n }, undefined, [2n, 500_000n]],
    [{ gas: 1_500_000n }, "0.75", null],
    [{ gas: 1_250_000n }, "0.25", [2n, 1_250_000n]],
    [{ gas: 1_000_000n }, "0", null],
    [{ fee: 3n, gas: 1_200_000n }, "0.75", [3n, 1_200_000n]],
  ]) {
    const { calls, run } = redeemCostFixture(estimate);
    await run(tolerance);
    const update = expectedCosts ? [expectedCosts, "confirmed costs"] : [];
    assert.deepEqual(calls, [
      ...update,
      "simulate",
      "request",
      "confirmed request",
    ]);
  }
});

test("Ethena skips requests whose fresh estimates exceed the adapter limits", async () => {
  for (const estimate of [
    { gas: 1_100_000n, grossAssets: 1_300_000_000n },
    { gas: 10_000_001n },
    { fee: 11n },
  ]) {
    const { calls, run } = redeemCostFixture(estimate);
    await run("0.5");
    assert.deepEqual(calls, []);
  }
  await assert.rejects(redeemCostFixture().run("-0.5"), /nonnegative/);
});

test("Ethena client reads the USDC fee for the adapter benefactor", async () => {
  const api = createEthenaClient("https://example.invalid", async (config) => {
    assert.equal(config.url, "/fees");
    assert.deepEqual(config.params, { benefactor: address });
    return {
      status: 200,
      data: {
        fees: [
          { token: "USDT", fee_bps: 9 },
          { token: "USDC", fee_bps: 3 },
        ],
      },
    };
  });
  assert.equal(await api.redeemFeeBps(address), 3n);

  const invalid = createEthenaClient("https://example.invalid", async () => ({
    status: 200,
    data: { fees: [{ token: "USDC", fee_bps: 0.1 }] },
  }));
  await assert.rejects(invalid.redeemFeeBps(address), /fee unavailable/);
});

test("Ethena relayer gas estimate converts wei to USDC with both feeds", async () => {
  const abi = new Interface([
    "function decimals() view returns (uint8)",
    "function latestRoundData() view returns (uint80,int256,uint256,uint256,uint80)",
  ]);
  const coder = AbiCoder.defaultAbiCoder();
  const provider = {
    getBlock: async () => ({ number: 42, timestamp: 10_000 }),
    getFeeData: async () => ({ gasPrice: 2_000_000_000n }),
    call: async ({ to, data, blockTag }) => {
      assert.equal(blockTag, 42);
      if (data === abi.getFunction("decimals").selector)
        return coder.encode(["uint8"], [8]);
      const price = to.toLowerCase().startsWith("0x5f4e")
        ? 3000n * 10n ** 8n
        : 96_000_000n;
      return coder.encode(
        ["uint80", "int256", "uint256", "uint256", "uint80"],
        [1, price, 9_000, 9_000, 1],
      );
    },
  };
  assert.equal(await estimateRedeemGasUSDC(provider), 1_250_000n);
  provider.getBlock = async () => ({ number: 42, timestamp: 20_000 });
  await assert.rejects(estimateRedeemGasUSDC(provider), /stale ETH\/USD price/);
});

test("automatic requests skip expected Hardhat reverts and surface other failures", async () => {
  const { ctx } = fixture();
  ctx.baseSymbol = "USDE";
  const requests = [];
  const messages = [];
  ctx.log = (message) => messages.push(message);
  ctx.arm.requestBaseAssetRedeem = async () => requests.push("submitted");

  const simulate = (data) => {
    const error = new ProviderError("execution reverted", 3);
    error.data = data;
    ctx.arm.requestBaseAssetRedeem.staticCall = async () => {
      throw error;
    };
    return error;
  };
  const runAutomatic = () =>
    requestForContext(ctx, {}, async () => 500n * 10n ** 18n);
  const reason = "Adapter: expected costs exceed fee cap";
  const data = iface.encodeErrorResult("Error", [reason]);
  const feeError = simulate(data);
  await runAutomatic();
  await assert.rejects(
    requestForContext(ctx, { amount: "500" }),
    (error) => error === feeError,
  );

  simulate({ data });
  await runAutomatic();
  assert.deepEqual(messages, [
    `Skipping 500.0 USDE redemption: ${reason}`,
    `Skipping 500.0 USDE redemption: ${reason}`,
  ]);

  for (const unexpected of [
    iface.encodeErrorResult("Error", ["Adapter: only ARM"]),
    iface.encodeErrorResult("Panic", [0x11]),
    "0x08c379a0",
  ]) {
    const error = simulate(unexpected);
    await assert.rejects(runAutomatic, (caught) => caught === error);
  }
  assert.deepEqual(requests, []);
});

test("automatic request logs the capped share amount from simulation", async () => {
  const { ctx } = fixture();
  ctx.baseSymbol = "USDE";
  const requested = 12_000_000n * 10n ** 18n;
  const capped = 10_000_000n * 10n ** 18n;
  const messages = [];
  ctx.log = (message) => messages.push(message);
  ctx.arm.requestBaseAssetRedeem = Object.assign(
    async (base, shares) => {
      assert.equal(base, ctx.baseAddress);
      assert.equal(shares, requested);
      return { name: "request" };
    },
    { staticCall: async () => [capped, 0n] },
  );
  await requestForContext(ctx, {}, async () => requested);
  assert.deepEqual(messages, [
    "Requesting an estimated 10000000.0 USDE into the USDC adapter",
  ]);
});

test("unsafe, mismatched or excessive-fee RFQs are rejected before authorization", async () => {
  const { ctx } = fixture();
  for (const bad of [
    { collateral_asset_address: mainnet.USDe },
    { usde_address: mainnet.USDC },
    { minting_contract_address: address },
    { usde_amount: "99000000000000000000" },
    { collateral_amount: "99000000" },
    { collateral_amount: 99_900_000 },
    { collateral_amount: "0" },
    { side: "MINT" },
    { pair: "USDT/USDe" },
  ]) {
    await assert.rejects(
      buildOrder({
        ...ctx,
        quote: { ...quote(), ...bad },
        amount: 100n * 10n ** 18n,
        timestamp: 1000,
      }),
    );
  }
  ctx.minting.verifyNonce = async () => {
    throw new Error("Minting unavailable");
  };
  await assert.rejects(
    buildOrder({
      ...ctx,
      quote: quote(),
      amount: 100n * 10n ** 18n,
      timestamp: 1000,
    }),
    /Minting unavailable/,
  );
});

test("ready USDe or zero-day sUSDe requests confirm authorization before API submission", async () => {
  const { ctx, calls } = fixture();
  await settleRequest(ctx, 0n);
  assert.equal(calls.includes("claimUnstake"), false);
  assert(
    calls.indexOf("confirmed:authorizeOrder") <
      calls.findIndex((call) => call.submitted),
  );
  assert.equal(calls.find((call) => call.quote).quote, 100n * 10n ** 18n);
});

test("executed requests leave room to settle the next request and reach the claim minimum", async () => {
  const { ctx, calls, requests, executed } = fixture();
  requests.push(request(), request());

  await settlePendingRequests(ctx, { maxRequests: 1 });
  executed.add(0);
  await claimReadyRequests(ctx, { minAmount: 150 });
  assert.equal(
    calls.some((call) => call.claim),
    false,
  );

  await settlePendingRequests(ctx, { maxRequests: 1 });
  assert.notEqual(requests[1].orderHash, ZeroHash);
  assert.equal(requests[2].orderHash, ZeroHash);

  executed.add(1);
  await claimReadyRequests(ctx, { minAmount: 150 });
  assert.equal(calls.find((call) => call.claim).claim, 160n * 10n ** 18n);
});

test("settlement continues across failed requests and bases, then reports failure", async () => {
  const usde = fixture();
  const susde = fixture();
  usde.requests.push(request(), request());
  const quoteForUSDe = usde.ctx.api.quote;
  const quoteError = new Error("RFQ exceeds the fee cap");
  usde.ctx.api.quote = async (...args) => {
    usde.ctx.api.quote = quoteForUSDe;
    throw quoteError;
  };
  const requestErrors = [];
  const contexts = { USDE: usde.ctx, SUSDE: susde.ctx };

  await assert.rejects(
    runForBases({
      bases: ["USDE", "SUSDE"],
      options: { armName: "USDC", maxRequests: 2 },
      actionName: "Settling Ethena withdrawals",
      continueOnError: true,
      fn: ({ base, maxRequests }) =>
        settlePendingRequests(
          {
            ...contexts[base],
            baseSymbol: base,
            logError: (message) => requestErrors.push(message),
          },
          { maxRequests },
        ),
    }),
    (error) => {
      assert(error instanceof AggregateError);
      assert.equal(error.errors.length, 1);
      assert.equal(error.errors[0].cause.errors[0].cause, quoteError);
      return true;
    },
  );

  assert.deepEqual(requestErrors, [
    "Ethena USDE request 0: RFQ exceeds the fee cap",
  ]);
  assert.equal(usde.requests[0].orderHash, ZeroHash);
  assert.notEqual(usde.requests[1].orderHash, ZeroHash);
  assert.equal(usde.requests[2].orderHash, ZeroHash);
  assert.equal(usde.calls.filter((call) => call.submitted).length, 1);
  assert.equal(susde.calls.filter((call) => call.submitted).length, 1);
});

test("the base runner stops at the first error unless continuation is enabled", async () => {
  const visited = [];
  const error = new Error("action failed");
  await assert.rejects(
    runForBases({
      bases: ["USDE", "SUSDE"],
      options: { armName: "USDC" },
      actionName: "Running action",
      fn: async ({ base }) => {
        visited.push(base);
        throw error;
      },
    }),
    (thrown) => thrown === error,
  );
  assert.deepEqual(visited, ["USDE"]);
});

test("native sUSDe waits for maturity, then confirms unstaking before requesting a quote", async () => {
  const { ctx, calls, requests, setTime } = fixture();
  requests[0].unstaker = unstaker;
  await settleRequest(ctx, 0n);
  assert.deepEqual(calls, []);
  setTime(2000);
  await settleRequest(ctx, 0n);
  assert(
    calls.indexOf("confirmed:claimUnstake") <
      calls.findIndex((call) => call.quote),
  );
});

test("an existing native sUSDe request settles early when Ethena disables cooldowns", async () => {
  const { ctx, calls, requests } = fixture();
  requests[0].unstaker = unstaker;
  await settleRequest(ctx, 0n);
  assert.deepEqual(calls, []);

  ctx.susde.cooldownDuration = async ({ blockTag }) => {
    assert.equal(blockTag, 100);
    return 0n;
  };
  await settleRequest(ctx, 0n);
  assert.equal(requests[0].unstaker, ZeroAddress);
  assert(calls.includes("confirmed:claimUnstake"));
  assert(calls.some((call) => call.submitted));
});

test("an executed order is skipped without API calls or new authorization", async () => {
  const { ctx, calls, executed } = fixture();
  executed.add(0);
  await settleRequest(ctx, 0n);
  assert.deepEqual(calls, []);
});

test("restart recovers the exact authorized order from a wrapped transaction event", async () => {
  const { ctx, calls } = fixture({ authorizationTarget: unstaker });
  ctx.provider.getTransaction = async () => {
    throw new Error("Wrapped authorization should be recovered from the event");
  };
  const submit = ctx.api.submit;
  ctx.api.submit = async () => {
    throw new Error("HTTP timeout");
  };
  await assert.rejects(settleRequest(ctx, 0n), /HTTP timeout/);
  const recovered = await recoverOrder({
    ...ctx,
    id: 0n,
    request: await ctx.adapter.requests(0n),
  });
  calls.length = 0;
  ctx.api.submit = submit;
  await settleRequest(ctx, 0n);
  assert.equal(calls.includes("authorizeOrder"), false);
  assert.equal(
    calls.some((call) => call.quote),
    false,
  );
  assert.equal(
    hashOrder(calls.find((call) => call.submitted).submitted),
    hashOrder(recovered),
  );
});

test("older direct authorizations are recovered from transaction calldata", async () => {
  const { ctx, calls } = fixture({ legacyAuthorization: true });
  await settleRequest(ctx, 0n);
  const original = calls.find((call) => call.submitted).submitted;
  calls.length = 0;
  await settleRequest(ctx, 0n);
  assert.equal(
    hashOrder(calls.find((call) => call.submitted).submitted),
    hashOrder(original),
  );
  assert.equal(calls.includes("authorizeOrder"), false);
});

for (const status of ["pending", "executed"]) {
  test(`API ${status} does not trigger replacement or imply an ARM claim`, async () => {
    const { ctx, calls, setStatus } = fixture();
    await settleRequest(ctx, 0n);
    calls.length = 0;
    setStatus(status);
    await settleRequest(ctx, 0n);
    assert.deepEqual(calls, []);
  });
}

for (const status of ["expired", "rejected", "reverted"]) {
  test(`${status} RFQ is revoked before replacement with a fresh RFQ and nonce`, async () => {
    const { ctx, calls, requests, setTime, setStatus } = fixture({
      authorizationTarget: unstaker,
    });
    await settleRequest(ctx, 0n);
    const firstNonce = requests[0].nonce;
    const firstOrder = calls.find((call) => call.submitted).submitted;
    if (status === "expired") setTime(1121);
    else setStatus(status);
    calls.length = 0;
    await settleRequest(ctx, 0n);
    const replacement = calls.find((call) => call.submitted).submitted;
    assert.notEqual(replacement.nonce, firstNonce);
    assert.notEqual(replacement.order_id, firstOrder.order_id);
    assert(
      calls.indexOf("confirmed:cancelOrder") < calls.indexOf("authorizeOrder"),
    );
  });
}

test("missing authorization history and upstream status failures preserve the active authorization", async () => {
  const { ctx, calls, logs } = fixture();
  await settleRequest(ctx, 0n);
  const saved = [...logs];
  logs.length = 0;
  calls.length = 0;
  await assert.rejects(settleRequest(ctx, 0n), /authorization not found/);
  assert.deepEqual(calls, []);
  logs.push(...saved);
  ctx.api.status = async () => {
    throw new Error("API unavailable");
  };
  await assert.rejects(settleRequest(ctx, 0n), /API unavailable/);
  assert.deepEqual(calls, []);
});

test("failed cooldown claim stops before RFQ authorization", async () => {
  const { ctx, requests, calls, setTime } = fixture();
  requests[0].unstaker = unstaker;
  setTime(2000);
  ctx.adapter.claimUnstake = async () => {
    throw new Error("unstake reverted");
  };
  await assert.rejects(settleRequest(ctx, 0n), /unstake reverted/);
  assert.deepEqual(calls, []);
});

test("failed authorization confirmation never submits the RFQ to Ethena", async () => {
  const { ctx, calls } = fixture();
  ctx.confirm = async () => {
    throw new Error("transaction failed");
  };
  await assert.rejects(settleRequest(ctx, 0n), /transaction failed/);
  assert.equal(
    calls.some((call) => call.submitted),
    false,
  );
});

test("recovery rejects reconstructed orders that do not match the active authorization hash", async () => {
  const { ctx } = fixture();
  await settleRequest(ctx, 0n);
  ctx.minting.hashOrder = async () => ZeroHash;
  await assert.rejects(settleRequest(ctx, 0n), /hash mismatch/);
});

test("a concurrent replacement is not cancelled by a worker inspecting an older order", async () => {
  const { ctx, calls, requests } = fixture();
  await settleRequest(ctx, 0n);
  calls.length = 0;
  const read = ctx.adapter.requests;
  ctx.adapter.requests = async (id) => ({ ...(await read(id)) });
  ctx.api.status = async () => {
    requests[0].orderHash = keccak256("0x1234");
    return "rejected";
  };
  await settleRequest(ctx, 0n);
  assert.deepEqual(calls, []);
});

test("replacement after the last read makes stale cancellation revert without submitting another RFQ", async () => {
  const { ctx, calls, requests, setStatus } = fixture();
  await settleRequest(ctx, 0n);
  const staleHash = requests[0].orderHash;
  const replacement = await buildOrder({
    ...ctx,
    quote: { ...quote(), rfq_id: "RFQ-CONCURRENT" },
    amount: requests[0].usdeAmount,
    timestamp: 1000,
  });
  const replacementHash = hashOrder(replacement);
  setStatus("rejected");
  calls.length = 0;
  const cancel = ctx.adapter.cancelOrder;
  ctx.adapter.cancelOrder = async (id, expectedOrderHash) => {
    assert.equal(
      expectedOrderHash,
      staleHash,
      "worker must target the observed authorization",
    );
    // Another worker's transactions execute after the read but before this cancellation.
    await cancel(id, staleHash);
    await ctx.adapter.authorizeOrder(id, replacement);
    return cancel(id, expectedOrderHash);
  };
  await assert.rejects(settleRequest(ctx, 0n), /Adapter: order changed/);
  assert.equal(requests[0].orderHash, replacementHash);
  assert.equal(
    calls.some((call) => call.quote || call.submitted),
    false,
  );
});

test("FIFO claiming stops at the first unsettled request and sums whole shares at a pinned block", async () => {
  const { ctx, calls, requests, executed } = fixture();
  requests.push(
    request({ shares: 90n * 10n ** 18n }),
    request({ shares: 110n * 10n ** 18n }),
  );
  requests[0].usdcAmount = 99_900_000n;
  executed.add(0);
  executed.add(2);
  const read = ctx.adapter.requests;
  ctx.adapter.requests = async (id, opts) => {
    assert.deepEqual(opts, { blockTag: 100 });
    return read(id);
  };
  await claimReadyRequests(ctx, { minAmount: 99.9 });
  assert.equal(calls.find((call) => call.claim).claim, 80n * 10n ** 18n);
});

test("FIFO head cannot be skipped even if later orders settled", async () => {
  const { ctx, calls, requests, executed } = fixture();
  requests.push(request({ usdcAmount: 200_000_000n }));
  executed.add(1);
  await claimReadyRequests(ctx, { minAmount: 0 });
  assert.deepEqual(calls, []);
});

test("claim threshold uses quoted USDC proceeds and bounded batches preserve whole requests", async () => {
  const { ctx, calls, requests, executed } = fixture();
  requests[0].usdcAmount = 99_900_000n;
  executed.add(0);
  await claimReadyRequests(ctx, { minAmount: 100 });
  assert.deepEqual(calls, []);
  requests.push(request({ usdcAmount: 199_800_000n }));
  executed.add(1);
  await claimReadyRequests(ctx, { minAmount: 100, maxRequests: 1 });
  assert.deepEqual(calls, []);
  await claimReadyRequests(ctx, { minAmount: 100, maxRequests: 2 });
  assert.equal(calls.find((call) => call.claim).claim, 160n * 10n ** 18n);
});

test("nonce-reader errors stop claims instead of treating orders as executed", async () => {
  const { ctx, calls } = fixture();
  ctx.adapter.orderExecuted = async () => {
    throw new Error("nonce read failed");
  };
  await assert.rejects(claimReadyRequests(ctx), /nonce read failed/);
  assert.deepEqual(calls, []);
});

test("API requests use exact amounts, EIP1271 query parameters and safe JSON serialization", async () => {
  const { ctx } = fixture();
  const order = await buildOrder({
    ...ctx,
    quote: quote(),
    amount: 100n * 10n ** 18n,
    timestamp: 1000,
  });
  const calls = [];
  const api = createEthenaClient("https://example.invalid", async (config) => {
    calls.push(config);
    return {
      status: 200,
      data: config.url === "/rfq" ? quote() : { tx: "0x123" },
    };
  });
  await api.quote(address, order.usde_amount);
  await api.submit(order);
  assert.equal(calls[0].params.size, "100.0");
  assert.deepEqual(calls[1].params, {
    signature: "0x",
    signature_type: "EIP1271",
  });
  const sent = JSON.parse(calls[1].data);
  assert.equal(sent.usde_amount, "100000000000000000000");
  assert.equal(sent.collateral_amount, "99900000");
  assert.equal(sent.order_type, "REDEEM");
  assert.equal(BigInt(sent.nonce), order.nonce);
  await assert.rejects(
    api.submit({ ...order, nonce: 1n << 63n }),
    /safe JSON integer/,
  );
});

test("API status distinguishes pending, rejected, missing and unexpected outages", async () => {
  for (const [code, status] of [
    [200, "executed"],
    [200, "reverted"],
    [202, "pending"],
    [400, "rejected"],
    [404, "not_found"],
  ]) {
    const api = createEthenaClient("https://example.invalid", async () => ({
      status: code,
      data: { status },
    }));
    assert.equal(await api.status("RFQ-TEST"), status);
  }
  const api = createEthenaClient("https://example.invalid", async () => ({
    status: 503,
    data: { error: "unavailable" },
  }));
  await assert.rejects(api.status("RFQ-TEST"), /503/);
  await assert.rejects(api.quote(address, 100n), /503/);
});
