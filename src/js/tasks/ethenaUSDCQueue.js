const {
  Contract,
  ZeroAddress,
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
  estimateRedeemGasUSDC,
  buildOrder,
  recoverOrder,
} = require("../utils/ethenaUSDC");
const log = require("../utils/logger")("task:ethenaUSDCQueue");
const DEFAULT_ETHENA_GAS_TOLERANCE = "0.5";
const MAX_EXPECTED_REDEEM_GAS_USDC = 10000000n;

const context = async (options) => {
  const { signer, arm } = options;
  const base = await resolveArmBase(options);
  if (
    base.version !== "multiBase" ||
    !["USDE", "SUSDE"].includes(base.baseSymbol) ||
    getAddress(base.liquidityAddress) !== getAddress(mainnet.USDC)
  )
    throw new Error("Expected a USDC ARM Ethena base asset");
  const adapter = new Contract(base.config.adapter, ADAPTER_ABI, signer);
  if (
    getAddress(await adapter.arm()) !== getAddress(await arm.getAddress()) ||
    getAddress(await adapter.asset()) !== getAddress(mainnet.USDC) ||
    getAddress(await adapter.usde()) !== getAddress(mainnet.USDe) ||
    getAddress(await adapter.minting()) !== getAddress(mainnet.ethenaMinting)
  )
    throw new Error("Unexpected Ethena USDC adapter configuration");
  return {
    ...options,
    ...base,
    adapter,
    minting: new Contract(mainnet.ethenaMinting, MINTING_ABI, signer),
    susde: new Contract(
      mainnet.sUSDe,
      [
        "function cooldownDuration() view returns (uint24)",
        "function cooldowns(address) view returns (uint104 cooldownEnd,uint152 underlyingAmount)",
      ],
      signer,
    ),
    provider: signer.provider,
    api: createEthenaClient(),
    estimateGasUSDC: () => estimateRedeemGasUSDC(signer.provider),
    confirm: logTxDetails,
    log,
    logError: options.logError ?? console.error,
  };
};

async function refreshRedeemCosts(ctx, amount, tolerance) {
  const gasTolerance = parseUnits(tolerance.toString(), 6);
  if (gasTolerance < 0n)
    throw new Error("Ethena gas tolerance must be nonnegative");

  const [expectedFee, expectedGas, maxFee, maxUSDe, grossAssets, fee, gas] =
    await Promise.all([
      ctx.adapter.expectedRedeemFeeBps(),
      ctx.adapter.expectedRedeemGasUSDC(),
      ctx.adapter.maxRedeemFeeBps(),
      ctx.adapter.MAX_USDE_PER_REQUEST(),
      ctx.adapter.convertToAssets(amount),
      ctx.adapter.getAddress().then((address) => ctx.api.redeemFeeBps(address)),
      ctx.estimateGasUSDC(),
    ]);

  // Mirror the request cap and RFQ precision at USDC atomic-unit precision.
  const maxAssets = maxUSDe / 10n ** 12n;
  const cappedAssets = grossAssets < maxAssets ? grossAssets : maxAssets;
  const rfqUnit =
    10n ** BigInt(Math.max(0, cappedAssets.toString().length - 9));
  const rfqAssets = (cappedAssets / rfqUnit) * rfqUnit;
  const afterFee = (rfqAssets * (10000n - fee)) / 10000n;
  const minAssets = (rfqAssets * (10000n - maxFee)) / 10000n;
  if (
    fee > maxFee ||
    gas > MAX_EXPECTED_REDEEM_GAS_USDC ||
    (gas > 0n && fee === maxFee) ||
    afterFee <= gas ||
    afterFee - gas < minAssets
  ) {
    ctx.log(
      "Skipping " +
        ctx.baseSymbol +
        " redemption: fresh Ethena cost estimate exceeds adapter limits",
    );
    return false;
  }

  const gasDelta = gas > expectedGas ? gas - expectedGas : expectedGas - gas;
  if (fee !== expectedFee || (gasDelta > 0n && gasDelta >= gasTolerance)) {
    await ctx.confirm(
      await ctx.adapter.setExpectedRedeemCosts(fee, gas),
      "setExpectedRedeemCosts",
    );
  }
  return true;
}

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
  if (
    options.tolerance !== undefined &&
    !(await refreshRedeemCosts(ctx, amount, options.tolerance))
  )
    return;
  const requestRedeem = ctx.arm.requestBaseAssetRedeem;
  let sharesRequested;
  try {
    [sharesRequested] = await requestRedeem.staticCall(ctx.baseAddress, amount);
  } catch (error) {
    if (options.amount !== undefined) throw error;
    const reason = getRevertReason(error);
    if (
      ![
        "Adapter: amount too small",
        "Adapter: costs exceed assets",
        "Adapter: expected costs exceed fee cap",
      ].includes(reason)
    )
      throw error;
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

// One request is a resumable state machine. API success alone never marks it settled.
const settleUnexecutedRequest = async (ctx, id, initialRequest) => {
  let request = initialRequest;
  let block = await ctx.provider.getBlock("latest");
  if (request.unstaker !== ZeroAddress) {
    const blockTag = { blockTag: block.number };
    const cooldown = await ctx.susde.cooldowns(request.unstaker, blockTag);
    if (
      BigInt(block.timestamp) < cooldown.cooldownEnd &&
      (await ctx.susde.cooldownDuration(blockTag)) > 0n
    ) {
      ctx.log(`Ethena request ${id} is still cooling down`);
      return;
    }
    await ctx.confirm(await ctx.adapter.claimUnstake(id), "claimUnstake");
    request = await ctx.adapter.requests(id);
  }
  let order;
  if (request.orderHash !== ZeroHash) {
    order = await recoverOrder({ ...ctx, id, request });
    block = await ctx.provider.getBlock("latest");
    const expired = BigInt(block.timestamp) > BigInt(order.expiry);
    const status = expired ? undefined : await ctx.api.status(order.order_id);
    if (!expired && ["pending", "executed"].includes(status)) {
      ctx.log(
        `Ethena request ${id}: API ${status}; awaiting on-chain settlement`,
      );
      return;
    }
    if (expired || ["rejected", "reverted"].includes(status)) {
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
      amount: request.usdeAmount,
      timestamp: block.timestamp,
      ttl: ctx.orderTtl,
    });
    await ctx.adapter.authorizeOrder.staticCall(id, order);
    await ctx.confirm(
      await ctx.adapter.authorizeOrder(id, order),
      "authorizeOrder",
    );
  }
  if (await ctx.adapter.orderExecuted(id)) return;
  const current = await ctx.adapter.requests(id);
  if (
    current.shares === 0n ||
    current.orderHash !== (await ctx.minting.hashOrder(order))
  )
    return;
  block = await ctx.provider.getBlock("latest");
  if (BigInt(block.timestamp) >= BigInt(order.expiry))
    throw new Error(
      `Ethena request ${id} expired before API submission; retry settlement`,
    );
  const response = await ctx.api.submit(order);
  ctx.log(`Ethena request ${id} submitted: ${JSON.stringify(response)}`);
};

const settleRequest = async (ctx, id) => {
  const request = await ctx.adapter.requests(id);
  if (request.shares === 0n || (await ctx.adapter.orderExecuted(id)))
    return false;
  await settleUnexecutedRequest(ctx, id, request);
  return true;
};

const settlePendingRequests = async (ctx, { maxRequests } = {}) => {
  const limit = positiveInteger(maxRequests ?? 20, "maxRequests", 1000);
  const start = await ctx.adapter.nextPendingIndex();
  const total = await ctx.adapter.totalRequests();
  const failures = [];
  let attempts = 0;
  for (let id = start; id < total && attempts < limit; id++) {
    try {
      if (!(await settleRequest(ctx, id))) continue;
    } catch (error) {
      const message = `Ethena ${ctx.baseSymbol} request ${id}: ${error?.message ?? String(error)}`;
      ctx.logError(message);
      failures.push(new Error(message, { cause: error }));
    }
    attempts++;
  }
  if (failures.length > 0)
    throw new AggregateError(
      failures,
      `Ethena ${ctx.baseSymbol} settlement failed for ${failures.length} request(s)`,
    );
};

const settleEthenaUSDCWithdrawals = async (options) =>
  settlePendingRequests(await context(options), options);

const claimReadyRequests = async (
  ctx,
  { minAmount = 100, maxRequests = 20 } = {},
) => {
  const limit = positiveInteger(maxRequests, "maxRequests", 1000);
  const minimum = parseUnits(minAmount.toString(), 6);
  if (minimum < 0n) throw new Error("minAmount must be non-negative");
  // Pin queue reads so concurrent workers cannot produce a mixed FIFO snapshot.
  const blockTag = { blockTag: await ctx.provider.getBlockNumber() };
  const start = await ctx.adapter.nextPendingIndex(blockTag);
  const total = await ctx.adapter.totalRequests(blockTag);
  let shares = 0n;
  let received = 0n;
  for (let id = start; id < total && id < start + BigInt(limit); id++) {
    if (!(await ctx.adapter.orderExecuted(id, blockTag))) break;
    const request = await ctx.adapter.requests(id, blockTag);
    if (request.shares === 0n)
      throw new Error(`Missing Ethena FIFO request ${id}`);
    shares += request.shares;
    received += request.usdcAmount;
  }
  if (shares === 0n || received < minimum) {
    ctx.log(
      `Only ${formatUnits(received, 6)} USDC claimable in the Ethena FIFO prefix`,
    );
    return;
  }
  await ctx.confirm(
    await ctx.arm.claimBaseAssetRedeem(ctx.baseAddress, shares),
    "claimBaseAssetRedeem",
  );
};

const claimEthenaUSDCWithdrawals = async (options) =>
  claimReadyRequests(await context(options), options);

module.exports = {
  DEFAULT_ETHENA_GAS_TOLERANCE,
  requestEthenaUSDCWithdrawals,
  settleEthenaUSDCWithdrawals,
  claimEthenaUSDCWithdrawals,
  settleRequest,
  settlePendingRequests,
  claimReadyRequests,
  requestForContext,
};
