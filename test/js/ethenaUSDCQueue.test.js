const assert = require("node:assert/strict");
const { test } = require("node:test");
const { Interface, ZeroAddress, ZeroHash, keccak256 } = require("ethers");
const { ProviderError } = require("hardhat/internal/core/providers/errors");
const { mainnet } = require("../../src/js/utils/addresses");
const { getArmBaseSymbols } = require("../../src/js/utils/arm");
const { runForBases } = require("../../src/js/utils/priceActionUtils");
const {
  ADAPTER_ABI,
  buildOrder,
  createEthenaClient,
  recoverOrder,
} = require("../../src/js/utils/ethenaUSDC");
const {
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

const fixture = () => {
  const calls = [];
  const requests = [request()];
  const executed = new Set();
  const reserved = new Set();
  const logs = [];
  let timestamp = 1000;
  let nextPendingIndex = 0;
  let status = "not_found";
  let quoteNumber = 0;
  let minimumPayout = 99_900_000n;
  const tx = (name) => {
    calls.push(name);
    return { name };
  };
  const adapter = {
    getAddress: async () => address,
    asset: async () => mainnet.USDC,
    usde: async () => mainnet.USDe,
    minimumRedeemUSDC: async (id) => {
      assert.equal(typeof id, "bigint");
      return minimumPayout;
    },
    reservedNonces: async (nonce) => reserved.has(nonce),
    requests: async (id) => requests[Number(id)],
    nextPendingIndex: async () => BigInt(nextPendingIndex),
    totalRequests: async () => BigInt(requests.length),
    orderExecuted: async (id) => executed.has(Number(id)),
    isClaimable: async (id, { blockTag }) => {
      assert.equal(blockTag, 100);
      return requests[Number(id)].unstaker === ZeroAddress || timestamp >= 2000;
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
        const event = iface.encodeEventLog(iface.getEvent("OrderAuthorized"), [
          id,
          hash,
          order.nonce,
          order.collateral_amount,
          order.expiry,
          order.order_id,
        ]);
        logs.push(event);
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
    arm: {
      claimBaseAssetRedeem: async (base, shares) => {
        let next = nextPendingIndex;
        let remaining = shares;
        while (
          remaining > 0n &&
          (ctx.baseSymbol === "SUSDE"
            ? await adapter.isClaimable(BigInt(next), { blockTag: 100 })
            : executed.has(next))
        ) {
          remaining -=
            ctx.baseSymbol === "SUSDE"
              ? requests[next].shares
              : requests[next].usdeAmount;
          next++;
        }
        assert.equal(
          remaining,
          0n,
          "claim must cover a whole executed FIFO prefix",
        );
        calls.push({ claim: shares, base });
        return { ...tx("claimBaseAssetRedeem"), next };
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
    confirm: async (transaction) => {
      calls.push(`confirmed:${transaction.name}`);
      if (transaction.name === "claimBaseAssetRedeem")
        nextPendingIndex = transaction.next;
    },
    log: () => {},
    logError: () => {},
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
    setMinimumPayout: (value) => {
      minimumPayout = value;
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
    id: 0n,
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

  const dustError = Object.assign(new Error("Adapter: amount too small"), {
    code: "CALL_EXCEPTION",
    reason: "Adapter: amount too small",
  });
  ctx.arm.requestBaseAssetRedeem.staticCall = async () => {
    throw dustError;
  };
  await requestForContext(ctx, {}, async () => 500n * 10n ** 18n);
  assert(calls.every((call) => !call.requested));
  await assert.rejects(requestForContext(ctx, { amount: "500" }), dustError);

  const rpcError = new Error("RPC unavailable");
  ctx.arm.requestBaseAssetRedeem.staticCall = async () => {
    throw rpcError;
  };
  await assert.rejects(
    requestForContext(ctx, {}, async () => 1n),
    rpcError,
  );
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
  const reason = "Adapter: amount too small";
  const data = iface.encodeErrorResult("Error", [reason]);
  const dustError = simulate(data);
  await runAutomatic();
  await assert.rejects(
    requestForContext(ctx, { amount: "500" }),
    (error) => error === dustError,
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

test("unsafe and mismatched RFQs are rejected before authorization", async () => {
  const { ctx } = fixture();
  for (const bad of [
    { collateral_asset_address: mainnet.USDe },
    { usde_address: mainnet.USDC },
    { minting_contract_address: address },
    { usde_amount: "99000000000000000000" },
    { collateral_amount: 99_900_000 },
    { collateral_amount: "0" },
    { side: "MINT" },
    { pair: "USDT/USDe" },
  ]) {
    await assert.rejects(
      buildOrder({
        ...ctx,
        id: 0n,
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
      id: 0n,
      quote: quote(),
      amount: 100n * 10n ** 18n,
      timestamp: 1000,
    }),
    /Minting unavailable/,
  );
});

test("a below-floor quote leaves the request queued for retry", async () => {
  const { ctx, calls, requests, setMinimumPayout } = fixture();
  setMinimumPayout(99_900_001n);
  await settleRequest(ctx, 0n);
  assert.equal(requests[0].orderHash, ZeroHash);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].quote, requests[0].usdeAmount);
});

test("a small below-floor FIFO head is unwound to the ARM instead of blocking the queue", async () => {
  const { ctx, calls, setMinimumPayout } = fixture();
  setMinimumPayout(99_900_001n);
  ctx.arm.claimBaseAssetRedeem = async (base, shares) => {
    calls.push({ unwound: shares, base });
    return { name: "unwind" };
  };

  // A 100 USDe head at the minimum keeps waiting for a better quote.
  ctx.unwindBelow = "100";
  await settleRequest(ctx, 0n);
  assert.equal(
    calls.some((call) => call.unwound),
    false,
  );

  ctx.unwindBelow = "5000";
  await settleRequest(ctx, 0n);
  assert.equal(calls.find((call) => call.unwound).unwound, 1n << 255n);
  assert(calls.includes("confirmed:unwind"));
});

test("automated USDe requests below the request minimum are skipped", async () => {
  const { ctx, calls } = fixture();
  ctx.baseSymbol = "USDE";
  ctx.arm.requestBaseAssetRedeem = async (base, shares) => {
    calls.push({ requested: shares, base });
    return { name: "request" };
  };
  ctx.arm.requestBaseAssetRedeem.staticCall = async (base, shares) => [
    shares,
    0n,
  ];
  const balance = async () => 4_999n * 10n ** 18n;
  await requestForContext(ctx, { usdeMinAmount: "5000" }, balance);
  assert.deepEqual(calls, []);

  // An explicit amount is the operator's call, and sUSDe has no RFQ minimum.
  await requestForContext(ctx, { usdeMinAmount: "5000", amount: "100" });
  ctx.baseSymbol = "SUSDE";
  await requestForContext(ctx, { usdeMinAmount: "5000" }, balance);
  assert.equal(calls.filter((call) => call.requested).length, 2);
});

test("a tighter floor cancels even a pending order before authorizing a fresh quote", async () => {
  const { ctx, calls, requests, setStatus, setMinimumPayout } = fixture();
  await settleRequest(ctx, 0n);
  const oldHash = requests[0].orderHash;
  setStatus("pending");
  setMinimumPayout(100_000_000n);
  const originalQuote = ctx.api.quote;
  ctx.api.quote = async (...args) => ({
    ...(await originalQuote(...args)),
    collateral_amount: "100000000",
  });
  calls.length = 0;
  await settleRequest(ctx, 0n);
  assert.notEqual(requests[0].orderHash, oldHash);
  assert(
    calls.indexOf("confirmed:cancelOrder") < calls.indexOf("authorizeOrder"),
  );
  assert.equal(
    calls.find((call) => call.submitted).submitted.collateral_amount,
    100_000_000n,
  );
});

test("a floor increase never cancels an order that executed during recovery", async () => {
  const { ctx, calls, executed } = fixture();
  await settleRequest(ctx, 0n);
  calls.length = 0;
  ctx.adapter.minimumRedeemUSDC = async () => {
    executed.add(0);
    return 100_000_000n;
  };
  await settleRequest(ctx, 0n);
  assert.deepEqual(calls, []);
});

test("a floor increase after authorization prevents API submission", async () => {
  const { ctx, calls, requests, setMinimumPayout } = fixture();
  const confirm = ctx.confirm;
  ctx.confirm = async (transaction, name) => {
    await confirm(transaction, name);
    if (name === "authorizeOrder") setMinimumPayout(100_000_000n);
  };
  await settleRequest(ctx, 0n);
  assert.notEqual(requests[0].orderHash, ZeroHash);
  assert.equal(
    calls.some((call) => call.submitted),
    false,
  );
});

test("USDe requests confirm authorization before API submission", async () => {
  const { ctx, calls } = fixture();
  await settleRequest(ctx, 0n);
  assert(
    calls.indexOf("confirmed:authorizeOrder") <
      calls.findIndex((call) => call.submitted),
  );
  assert.equal(calls.find((call) => call.quote).quote, 100n * 10n ** 18n);
});

test("settlement clears a previously executed head below the claim threshold before quoting the next", async () => {
  const { ctx, calls, requests, executed } = fixture();
  requests.push(request(), request());
  await settlePendingRequests(ctx);
  executed.add(0);
  assert.equal(requests[0].usdcAmount, 99_900_000n);

  calls.length = 0;
  await settlePendingRequests(ctx, { maxRequests: 1 });

  assert.equal(calls[0].claim, requests[0].usdeAmount);
  const quoteIndex = calls.findIndex((call) => call.quote);
  assert(quoteIndex > calls.indexOf("confirmed:claimBaseAssetRedeem"));
  assert.equal(await ctx.adapter.nextPendingIndex(), 1n);
  assert.notEqual(requests[1].orderHash, ZeroHash);
  assert.equal(requests[2].orderHash, ZeroHash);
});

test("settlement claims an order that executes during submission even on the last attempt", async () => {
  const { ctx, calls, requests, executed } = fixture();
  requests.push(request());
  const submit = ctx.api.submit;
  ctx.api.submit = async (order) => {
    const result = await submit(order);
    executed.add(0);
    return result;
  };

  await settlePendingRequests(ctx, { maxRequests: 1 });

  const submission = calls.findIndex((call) => call.submitted);
  const claim = calls.findIndex((call) => call.claim);
  assert(submission >= 0 && claim > submission);
  assert.equal(calls[claim].claim, requests[0].usdeAmount);
  assert.equal(await ctx.adapter.nextPendingIndex(), 1n);
  assert.equal(requests[1].orderHash, ZeroHash);
});

test("settlement can quote the next head after same-run execution and confirmed claim", async () => {
  const { ctx, calls, requests, executed } = fixture();
  requests.push(request());
  const submit = ctx.api.submit;
  ctx.api.submit = async (order) => {
    const result = await submit(order);
    executed.add(Number(await ctx.adapter.nextPendingIndex()));
    return result;
  };

  await settlePendingRequests(ctx, { maxRequests: 2 });

  assert.equal(await ctx.adapter.nextPendingIndex(), 2n);
  assert.equal(calls.filter((call) => call.submitted).length, 2);
  assert(
    calls.findLastIndex((call) => call.quote) >
      calls.indexOf("confirmed:claimBaseAssetRedeem"),
  );
});

test("settlement moves past an unwound small head and claims the executed request behind it", async () => {
  const { ctx, calls, requests, executed, setMinimumPayout } = fixture();
  requests.push(request());
  executed.add(1);
  setMinimumPayout(99_900_001n);
  ctx.unwindBelow = "5000";
  const claim = ctx.arm.claimBaseAssetRedeem;
  ctx.arm.claimBaseAssetRedeem = async (base, shares) => {
    if (shares !== 1n << 255n) return claim(base, shares);
    calls.push({ unwound: shares });
    requests[0] = request({ usdeAmount: 0n });
    return { name: "claimBaseAssetRedeem", next: 1 };
  };

  await settlePendingRequests(ctx);

  assert.equal(calls.filter((call) => call.unwound).length, 1);
  assert.equal(calls.find((call) => call.claim).claim, requests[1].usdeAmount);
  assert.equal(await ctx.adapter.nextPendingIndex(), 2n);
  assert.equal(
    calls.some((call) => call.submitted),
    false,
  );
});

test("settlement stops at a USDe head that is below the floor or pending", async () => {
  for (const condition of ["below the floor", "pending"]) {
    const { ctx, calls, requests, setMinimumPayout, setStatus } = fixture();
    requests.push(request());
    if (condition === "below the floor") setMinimumPayout(99_900_001n);
    if (condition === "pending") {
      await settleRequest(ctx, 0n);
      setStatus("pending");
    }
    calls.length = 0;

    await settlePendingRequests(ctx);

    assert.equal(await ctx.adapter.nextPendingIndex(), 0n, condition);
    assert.equal(requests[1].orderHash, ZeroHash, condition);
    assert.equal(
      calls.some((call) => call.submitted || call.claim),
      false,
      condition,
    );
    assert.equal(
      calls.filter((call) => call.quote).length,
      condition === "below the floor" ? 1 : 0,
      condition,
    );
  }
});

test("settlement caps the executed prefix it claims and leaves later RFQs for another run", async () => {
  const { ctx, calls, requests, executed } = fixture();
  requests.push(request(), request());
  executed.add(0);
  executed.add(1);
  requests[0].usdcAmount = 99_900_000n;
  requests[1].usdcAmount = 99_900_000n;

  await settlePendingRequests(ctx, { maxRequests: 1 });

  assert.equal(calls.filter((call) => call.claim).length, 1);
  assert.equal(await ctx.adapter.nextPendingIndex(), 1n);
  assert.equal(
    calls.some((call) => call.quote),
    false,
  );
});

test("settlement stops before the next RFQ when the head claim fails", async () => {
  const { ctx, calls, requests, executed } = fixture();
  requests.push(request());
  executed.add(0);
  requests[0].usdcAmount = 99_900_000n;
  ctx.arm.claimBaseAssetRedeem = async () => {
    throw new Error("claim reverted");
  };

  await assert.rejects(settlePendingRequests(ctx), /claim reverted/);
  assert.equal(
    calls.some((call) => call.quote),
    false,
  );
});

test("settlement stops at a failed head and continues on other bases", async () => {
  const usde = fixture();
  const susde = fixture();
  usde.requests.push(request(), request());
  const quoteForUSDe = usde.ctx.api.quote;
  const quoteError = new Error("RFQ API unavailable");
  usde.ctx.api.quote = async (...args) => {
    usde.ctx.api.quote = quoteForUSDe;
    throw quoteError;
  };
  const requestErrors = [];
  susde.ctx.baseSymbol = "SUSDE";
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
      assert.equal(error.errors[0].cause.cause, quoteError);
      return true;
    },
  );

  assert.deepEqual(requestErrors, [
    "Ethena USDE request 0: RFQ API unavailable",
  ]);
  assert.equal(usde.requests[0].orderHash, ZeroHash);
  assert.equal(usde.requests[1].orderHash, ZeroHash);
  assert.equal(usde.requests[2].orderHash, ZeroHash);
  assert.equal(usde.calls.filter((call) => call.submitted).length, 0);
  assert.equal(
    susde.calls.filter((call) => call.submitted || call.quote).length,
    0,
  );
  assert.equal(await susde.ctx.adapter.nextPendingIndex(), 1n);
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

test("a failing Paxos base does not stop requests for the other registered bases", async () => {
  const arm = {
    getBaseAssets: async () => [
      mainnet.PYUSD,
      mainnet.USDG,
      mainnet.USDe,
      mainnet.sUSDe,
    ],
  };
  const visited = [];
  const failure = new Error("Paxos request failed");
  await assert.rejects(
    runUSDCWithdrawalForBases({
      bases: "all",
      continueOnError: true,
      actionName: "Requesting withdrawals",
      options: { arm, armName: "USDC" },
      fn: async ({ base }) => {
        visited.push(base);
        if (base === "PYUSD") throw failure;
      },
    }),
    (error) => {
      assert(error instanceof AggregateError);
      assert.equal(error.errors.length, 1);
      assert.equal(error.errors[0].cause, failure);
      return true;
    },
  );
  assert.deepEqual(visited, ["PYUSD", "USDG", "USDE", "SUSDE"]);
});

test("sUSDe readiness holds the FIFO head and never calls the RFQ API", async () => {
  const { ctx, calls, requests, setTime } = fixture();
  ctx.baseSymbol = "SUSDE";
  requests[0].unstaker = unstaker;
  requests.push(request());
  delete ctx.api;

  await settlePendingRequests(ctx);
  assert.equal(await ctx.adapter.nextPendingIndex(), 0n);
  assert.deepEqual(calls, []);

  setTime(2000);
  await settlePendingRequests(ctx, { maxRequests: 1 });
  assert.equal(await ctx.adapter.nextPendingIndex(), 1n);
  await claimReadyRequests(ctx, { minAmount: 1000 });
  assert.equal(await ctx.adapter.nextPendingIndex(), 2n);
  assert.equal(calls.filter((call) => call.claim).length, 2);
});

test("an executed order is skipped without API calls or new authorization", async () => {
  const { ctx, calls, executed } = fixture();
  executed.add(0);
  await settleRequest(ctx, 0n);
  assert.deepEqual(calls, []);
});

test("restart recovers the exact authorized order from its event", async () => {
  const { ctx, calls } = fixture();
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
    const { ctx, calls, requests, setTime, setStatus } = fixture();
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

test("an authorization older than the lookback window is revoked and replaced", async () => {
  const { ctx, calls, logs, requests } = fixture();
  await settleRequest(ctx, 0n);
  const firstNonce = requests[0].nonce;
  logs.length = 0;
  calls.length = 0;
  await settleRequest(ctx, 0n);
  assert.notEqual(requests[0].nonce, firstNonce);
  assert(
    calls.indexOf("confirmed:cancelOrder") < calls.indexOf("authorizeOrder"),
  );
});

test("upstream status failures preserve the active authorization", async () => {
  const { ctx, calls } = fixture();
  await settleRequest(ctx, 0n);
  calls.length = 0;
  ctx.api.status = async () => {
    throw new Error("API unavailable");
  };
  await assert.rejects(settleRequest(ctx, 0n), /API unavailable/);
  assert.deepEqual(calls, []);
});

test("a failed sUSDe claim can be retried through the ARM", async () => {
  const { ctx, calls } = fixture();
  ctx.baseSymbol = "SUSDE";
  delete ctx.api;
  const claim = ctx.arm.claimBaseAssetRedeem;
  ctx.arm.claimBaseAssetRedeem = async () => {
    throw new Error("unstake reverted");
  };
  await assert.rejects(settlePendingRequests(ctx), /unstake reverted/);
  assert.deepEqual(calls, []);
  assert.equal(await ctx.adapter.nextPendingIndex(), 0n);
  ctx.arm.claimBaseAssetRedeem = claim;
  await settlePendingRequests(ctx);
  assert.equal(await ctx.adapter.nextPendingIndex(), 1n);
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
    id: 0n,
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
    request({ usdeAmount: 90n * 10n ** 18n }),
    request({ usdeAmount: 110n * 10n ** 18n }),
  );
  requests[0].usdcAmount = 99_900_000n;
  executed.add(0);
  executed.add(2);
  const read = ctx.adapter.requests;
  ctx.adapter.requests = async (id, opts) => {
    assert.deepEqual(opts, { blockTag: 100 });
    return read(id);
  };
  await claimReadyRequests(ctx);
  assert.equal(calls.find((call) => call.claim).claim, 100n * 10n ** 18n);
});

test("FIFO head cannot be skipped even if later orders settled", async () => {
  const { ctx, calls, requests, executed } = fixture();
  requests.push(request({ usdcAmount: 200_000_000n }));
  executed.add(1);
  await claimReadyRequests(ctx);
  assert.deepEqual(calls, []);
});

test("bounded claim batches preserve whole requests", async () => {
  const { ctx, calls, requests, executed } = fixture();
  requests.push(request(), request());
  executed.add(0);
  executed.add(1);
  executed.add(2);
  await claimReadyRequests(ctx, { maxRequests: 2 });
  assert.equal(calls.find((call) => call.claim).claim, 200n * 10n ** 18n);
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
    id: 0n,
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
