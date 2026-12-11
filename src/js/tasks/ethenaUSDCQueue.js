const {
  Contract,
  ZeroHash,
  formatUnits,
  parseUnits,
  getAddress,
} = require("ethers");
const { mainnet } = require("../utils/addresses");
const { resolveArmBase } = require("../utils/arm");
const { getRevertReason } = require("../utils/revert");
const { baseWithdrawAmount } = require("./liquidityAutomation");
const { logTxDetails } = require("../utils/txLogger");
const {
  ADAPTER_ABI,
  MINTING_ABI,
  positiveInteger,
  createEthenaClient,
  buildOrder,
  recoverOrder,
} = require("../utils/ethenaUSDC");
const log = require("../utils/logger")("task:ethenaUSDCQueue");

// Top bit of the claim's shares argument: the USDe adapter unwinds that FIFO head.
const UNWIND_CLAIM_FLAG = 1n << 255n;

const SUSDE_ADAPTER_ABI = [
  "function arm() view returns (address)",
  "function asset() view returns (address)",
  "function usde() view returns (address)",
  "function susde() view returns (address)",
  "function totalRequests() view returns (uint256)",
  "function nextPendingIndex() view returns (uint256)",
  "function requests(uint256) view returns (uint256 shares,uint256 assetsExpected,address unstaker)",
  "function isClaimable(uint256) view returns (bool)",
];

const context = async (options) => {
  const { signer, arm } = options;
  const base = await resolveArmBase(options);
  if (
    base.version !== "multiBase" ||
    !["USDE", "SUSDE"].includes(base.baseSymbol) ||
    getAddress(base.liquidityAddress) !== getAddress(mainnet.USDC)
  )
    throw new Error("Expected a USDC ARM Ethena base asset");
  const isSUSDe = base.baseSymbol === "SUSDE";
  const adapter = new Contract(
    base.config.adapter,
    isSUSDe ? SUSDE_ADAPTER_ABI : ADAPTER_ABI,
    signer,
  );
  if (
    getAddress(await adapter.arm()) !== getAddress(await arm.getAddress()) ||
    getAddress(await adapter.asset()) !== getAddress(mainnet.USDC) ||
    getAddress(await adapter.usde()) !== getAddress(mainnet.USDe) ||
    (isSUSDe
      ? getAddress(await adapter.susde()) !== getAddress(mainnet.sUSDe)
      : getAddress(await adapter.minting()) !==
        getAddress(mainnet.ethenaMinting))
  )
    throw new Error("Unexpected Ethena USDC adapter configuration");
  return {
    ...options,
    ...base,
    adapter,
    ...(!isSUSDe && {
      minting: new Contract(mainnet.ethenaMinting, MINTING_ABI, signer),
      api: createEthenaClient(),
    }),
    provider: signer.provider,
    confirm: logTxDetails,
    log,
    logError: options.logError ?? console.error,
  };
};

const requestForContext = async (
  ctx,
  options,
  calculateAmount = baseWithdrawAmount,
) => {
  const amount =
    options.amount !== undefined
      ? parseUnits(options.amount.toString(), 18)
      : await calculateAmount({
          ...options,
          decimals: 18,
          liquidityDecimals: 6,
        });
  if (!amount) return;
  // Ethena nets a fixed cost out of each redeem, so a small USDe request cannot clear the floor.
  const minimumUSDe = parseUnits((options.usdeMinAmount ?? 0).toString(), 18);
  if (
    ctx.baseSymbol === "USDE" &&
    options.amount === undefined &&
    amount < minimumUSDe
  ) {
    ctx.log(
      `Skipping ${formatUnits(amount, 18)} USDE redemption: below the ${formatUnits(minimumUSDe, 18)} USDE request minimum`,
    );
    return;
  }
  const requestRedeem = ctx.arm.requestBaseAssetRedeem;
  let sharesRequested;
  try {
    [sharesRequested] = await requestRedeem.staticCall(ctx.baseAddress, amount);
  } catch (error) {
    if (options.amount !== undefined) throw error;
    const reason = getRevertReason(error);
    if (reason !== "Adapter: amount too small") throw error;
    ctx.log(
      `Skipping ${formatUnits(amount, 18)} ${ctx.baseSymbol} redemption: ${reason}`,
    );
    return;
  }
  ctx.log(
    `Requesting an estimated ${formatUnits(sharesRequested, 18)} ${ctx.baseSymbol} into the USDC adapter`,
  );
  await ctx.confirm(
    await requestRedeem(ctx.baseAddress, amount),
    "requestBaseAssetRedeem",
  );
};

const requestEthenaUSDCWithdrawals = async (options) =>
  requestForContext(await context(options), options);

// A FIFO head below this size cannot absorb Ethena's fixed redeem cost. Once its quote is below the
// floor it would block every request behind it, so return its USDe to the ARM instead of waiting.
const unwindSmallHead = async (ctx, id, request) => {
  const minimum = parseUnits((ctx.unwindBelow ?? 0).toString(), 18);
  if (
    request.usdeAmount >= minimum ||
    BigInt(id) !== (await ctx.adapter.nextPendingIndex())
  )
    return false;
  ctx.log(
    `Ethena request ${id}: ${formatUnits(request.usdeAmount, 18)} USDE quote stays below the ARM cross-price floor; unwinding to the ARM`,
  );
  await ctx.confirm(
    await ctx.arm.claimBaseAssetRedeem(
      ctx.baseAddress,
      UNWIND_CLAIM_FLAG | BigInt(id),
    ),
    "unwindBaseAssetRedeem",
  );
  return true;
};

// One request is a resumable state machine. API success alone never marks it settled.
const settleUnexecutedRequest = async (ctx, id, initialRequest) => {
  const request = initialRequest;
  let block = await ctx.provider.getBlock("latest");
  let order;
  if (request.orderHash !== ZeroHash) {
    order = await recoverOrder({ ...ctx, id, request });
    block = await ctx.provider.getBlock("latest");
    const expired = BigInt(block.timestamp) > BigInt(order.expiry);
    const belowFloor =
      !expired &&
      BigInt(order.collateral_amount) <
        (await ctx.adapter.minimumRedeemUSDC(id));
    const status =
      expired || belowFloor ? undefined : await ctx.api.status(order.order_id);
    if (["pending", "executed"].includes(status)) {
      ctx.log(
        `Ethena request ${id}: API ${status}; awaiting on-chain settlement`,
      );
      return;
    }
    if (expired || belowFloor || ["rejected", "reverted"].includes(status)) {
      // Recheck execution immediately before revocation. A concurrent execution makes cancel revert safely.
      if (await ctx.adapter.orderExecuted(id)) return;
      if ((await ctx.adapter.requests(id)).orderHash !== request.orderHash)
        return;
      await ctx.confirm(
        await ctx.adapter.cancelOrder(id, request.orderHash),
        "cancelOrder",
      );
      order = undefined;
    }
    // A not_found order may have been authorized just before a crash: resubmit the exact calldata.
  }
  if (!order) {
    const quote = await ctx.api.quote(
      await ctx.adapter.getAddress(),
      request.usdeAmount,
    );
    block = await ctx.provider.getBlock("latest");
    order = await buildOrder({
      ...ctx,
      quote,
      id,
      amount: request.usdeAmount,
      timestamp: block.timestamp,
      ttl: ctx.orderTtl,
    });
    if (!order) {
      if (await unwindSmallHead(ctx, id, request)) return;
      ctx.log(
        `Ethena request ${id}: quote below the ARM cross-price floor; awaiting a better quote`,
      );
      return;
    }
    await ctx.adapter.authorizeOrder.staticCall(id, order);
    await ctx.confirm(
      await ctx.adapter.authorizeOrder(id, order),
      "authorizeOrder",
    );
  }
  if (await ctx.adapter.orderExecuted(id)) return;
  const current = await ctx.adapter.requests(id);
  if (
    current.usdeAmount === 0n ||
    current.orderHash !== (await ctx.minting.hashOrder(order))
  )
    return;
  block = await ctx.provider.getBlock("latest");
  if (BigInt(block.timestamp) >= BigInt(order.expiry))
    throw new Error(
      `Ethena request ${id} expired before API submission; retry settlement`,
    );
  if (
    BigInt(order.collateral_amount) < (await ctx.adapter.minimumRedeemUSDC(id))
  ) {
    ctx.log(
      `Ethena request ${id}: cross-price floor increased before submission; retry settlement`,
    );
    return;
  }
  const response = await ctx.api.submit(order);
  ctx.log(`Ethena request ${id} submitted: ${JSON.stringify(response)}`);
};

const settleRequest = async (ctx, id) => {
  const request = await ctx.adapter.requests(id);
  if (request.usdeAmount === 0n || (await ctx.adapter.orderExecuted(id)))
    return false;
  await settleUnexecutedRequest(ctx, id, request);
  return true;
};

const settlePendingRequests = async (ctx, { maxRequests } = {}) => {
  const limit = positiveInteger(maxRequests ?? 20, "maxRequests", 1000);
  if (ctx.baseSymbol === "SUSDE") {
    await claimReadyRequests(ctx, { maxRequests: limit });
    return;
  }
  const total = await ctx.adapter.totalRequests();
  let id = await ctx.adapter.nextPendingIndex();
  let attempts = 0;
  let remainingClaims = limit;

  try {
    while (id < total) {
      if (await ctx.adapter.orderExecuted(id)) {
        // Clear any settled orders left by earlier runs before submitting another RFQ.
        if (remainingClaims === 0) return;
        const claimed = await claimReadyRequests(ctx, {
          minAmount: 0,
          maxRequests: remainingClaims,
        });
        if (claimed === 0) return;
        remainingClaims -= claimed;
      } else {
        if (attempts === limit) return;
        await settleRequest(ctx, id);
        attempts++;

        // Submitted orders may settle asynchronously. The next run starts at the same head.
        if (!(await ctx.adapter.orderExecuted(id))) return;
        if (!(await claimReadyRequests(ctx, { minAmount: 0, maxRequests: 1 })))
          return;
      }

      const next = await ctx.adapter.nextPendingIndex();
      if (next <= id) return;
      id = next;
    }
  } catch (error) {
    const message = `Ethena ${ctx.baseSymbol} request ${id}: ${error?.message ?? String(error)}`;
    ctx.logError(message);
    throw new Error(message, { cause: error });
  }
};

const settleEthenaUSDCWithdrawals = async (options) =>
  settlePendingRequests(await context(options), options);

const claimReadyRequests = async (
  ctx,
  { minAmount = 100, maxRequests = 20 } = {},
) => {
  const limit = positiveInteger(maxRequests, "maxRequests", 1000);
  const isSUSDe = ctx.baseSymbol === "SUSDE";
  const minimum = isSUSDe ? 0n : parseUnits(minAmount.toString(), 6);
  if (minimum < 0n) throw new Error("minAmount must be non-negative");
  // Pin queue reads so concurrent workers cannot produce a mixed FIFO snapshot.
  const blockTag = { blockTag: await ctx.provider.getBlockNumber() };
  const start = await ctx.adapter.nextPendingIndex(blockTag);
  const total = await ctx.adapter.totalRequests(blockTag);
  let shares = 0n;
  let received = 0n;
  let claimed = 0;
  for (let id = start; id < total && id < start + BigInt(limit); id++) {
    const ready = isSUSDe
      ? await ctx.adapter.isClaimable(id, blockTag)
      : await ctx.adapter.orderExecuted(id, blockTag);
    if (!ready) break;
    const request = await ctx.adapter.requests(id, blockTag);
    // A USDe request's shares are its USDe amount. sUSDe requests store the burned shares.
    const requestShares = isSUSDe ? request.shares : request.usdeAmount;
    if (requestShares === 0n)
      throw new Error(`Missing Ethena FIFO request ${id}`);
    shares += requestShares;
    if (!isSUSDe) received += request.usdcAmount;
    claimed++;
  }
  if (shares === 0n || received < minimum) {
    ctx.log(
      isSUSDe
        ? "No sUSDe requests are claimable at the FIFO head"
        : `Only ${formatUnits(received, 6)} USDC claimable in the Ethena FIFO prefix`,
    );
    return 0;
  }
  await ctx.confirm(
    await ctx.arm.claimBaseAssetRedeem(ctx.baseAddress, shares),
    "claimBaseAssetRedeem",
  );
  return claimed;
};

const claimEthenaUSDCWithdrawals = async (options) =>
  claimReadyRequests(await context(options), options);

module.exports = {
  requestEthenaUSDCWithdrawals,
  settleEthenaUSDCWithdrawals,
  claimEthenaUSDCWithdrawals,
  settleRequest,
  settlePendingRequests,
  claimReadyRequests,
  requestForContext,
};
