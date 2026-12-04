const { encodeBytes32String, formatUnits, parseUnits } = require("ethers");
const { ethers } = require("ethers");

const { baseWithdrawAmount } = require("./liquidityAutomation");
const {
  claimBaseAssetWithdrawal,
  requestBaseAssetWithdrawal,
  resolveArmBase,
} = require("../utils/arm");
const { logTxDetails } = require("../utils/txLogger");
const log = require("../utils/logger")("task:issuerQueue");

// Off-chain issuers that settle the liquidity asset to the base asset's
// adapter. The live Paxos adapters predate AbstractOffchainIssuerAssetAdapter,
// so they only expose the Paxos-named functions and have no settlement fee or
// minimum submit amount. The Bridge adapter uses the generic functions.
const ISSUERS = {
  paxos: {
    name: "Paxos",
    abi: [
      "function pendingShares() view returns (uint256)",
      "function settlingShares() view returns (uint256)",
      "function paxosRecipient() view returns (address)",
      "function submitPaxosRedeem(uint256 shares, bytes32 paxosRedemptionId)",
    ],
    recipient: (adapter) => adapter.paxosRecipient(),
    submit: (adapter, shares, id) => adapter.submitPaxosRedeem(shares, id),
    submitMethod: "submitPaxosRedeem",
    settlementFee: async () => 0n,
    minSubmitShares: async () => 0n,
  },
  bridge: {
    name: "Bridge",
    abi: [
      "function pendingShares() view returns (uint256)",
      "function settlingShares() view returns (uint256)",
      "function recipient() view returns (address)",
      "function settlementFee() view returns (uint256)",
      "function minSubmitShares() view returns (uint256)",
      "function submitRedeem(uint256 shares, bytes32 redemptionId)",
    ],
    recipient: (adapter) => adapter.recipient(),
    submit: (adapter, shares, id) => adapter.submitRedeem(shares, id),
    submitMethod: "submitRedeem",
    settlementFee: (adapter) => adapter.settlementFee(),
    minSubmitShares: (adapter) => adapter.minSubmitShares(),
  },
};

const ISSUER_BY_BASE = {
  PYUSD: "paxos",
  USDG: "paxos",
  OPENUSD: "bridge",
};

// 10,000 = 100% settlement fee, as in the adapter's FEE_SCALE.
const FEE_SCALE = 10000n;

// Placeholder recipient the adapters are initialized with by deploy scripts
// 037 (Paxos) and 047 (Bridge). Submitting to it would burn the base assets.
const PLACEHOLDER_RECIPIENT = "0x000000000000000000000000000000000000dead";

const issuerForBase = (baseSymbol) => {
  const issuer = ISSUERS[ISSUER_BY_BASE[baseSymbol]];
  if (!issuer)
    throw new Error(`No off-chain issuer for base asset ${baseSymbol}`);
  return issuer;
};

const issuerAdapterContract = (issuer, adapterAddress, signer) =>
  new ethers.Contract(adapterAddress, issuer.abi, signer);

const tokenDecimals = async (tokenAddress, signer) =>
  Number(
    await new ethers.Contract(
      tokenAddress,
      ["function decimals() view returns (uint8)"],
      signer,
    ).decimals(),
  );

// Off-chain generated reconciliation tag, indexed in the adapter's
// redeem submitted event. eg "PYUSD-1783421435"
const newRedemptionId = (baseSymbol) =>
  encodeBytes32String(`${baseSymbol}-${Math.floor(Date.now() / 1000)}`);

// Largest number of settling shares the adapter can pay out from its settled
// liquidity balance. The adapter pays shares * (1 - settlementFee) on redeem,
// so the settled balance is grossed up by the fee before capping at the
// settling shares. eg with a 10 (0.1%) fee, 9,990 USDC settled covers 10,000
// Open USD shares. The settled balance is liquidity denominated while shares
// are base denominated, so the decimals are scaled first, which is an
// identity for the current adapters as their constructors enforce equal
// decimals.
const claimableShares = ({
  settlingShares,
  settledBalance,
  settlementFee = 0n,
  decimals,
  liquidityDecimals,
}) => {
  const settledInBase =
    liquidityDecimals >= decimals
      ? settledBalance / 10n ** BigInt(liquidityDecimals - decimals)
      : settledBalance * 10n ** BigInt(decimals - liquidityDecimals);
  const settledShares =
    (settledInBase * FEE_SCALE) / (FEE_SCALE - settlementFee);
  return settlingShares < settledShares ? settlingShares : settledShares;
};

// Steps 1 and 2 of the off-chain issuer redemption flow:
// 1. requestBaseAssetRedeem pulls the base asset from the ARM into the adapter
// 2. submit sends all pending shares to the issuer's redemption address
// The issuer then settles the liquidity asset, less any fee, to the adapter.
const requestIssuerWithdrawals = async (options) => {
  const { signer, amount } = options;
  const baseContext = await resolveArmBase(options);
  const { baseSymbol, config, liquidityAddress } = baseContext;
  const issuer = issuerForBase(baseSymbol);
  const decimals = Number(config.baseAssetDecimals ?? 6);
  // The liquidity asset decimals can differ from the base asset ones
  const liquidityDecimals = await tokenDecimals(liquidityAddress, signer);

  // 1. Determine withdrawal amount: explicit input or calculate from ARM and lending market balances
  const withdrawAmount = amount
    ? parseUnits(amount.toString(), decimals)
    : await baseWithdrawAmount({ ...options, decimals, liquidityDecimals });
  if (withdrawAmount && withdrawAmount !== 0n) {
    log(
      `Requesting redeem of ${formatUnits(withdrawAmount, decimals)} ${baseSymbol}`,
    );
    const tx = await requestBaseAssetWithdrawal({
      baseContext,
      signer,
      amount: withdrawAmount,
    });
    await logTxDetails(tx, "requestBaseAssetRedeem");
  }

  // 2. Submit all pending shares to the issuer. This also flushes shares left
  // pending by an earlier failed submit.
  const adapter = issuerAdapterContract(issuer, config.adapter, signer);
  const pendingShares = await adapter.pendingShares();
  if (pendingShares === 0n) {
    log(`No pending ${baseSymbol} shares to submit to ${issuer.name}`);
    return;
  }

  // Bridge neither credits nor returns deposits below its route minimum
  const minSubmitShares = await issuer.minSubmitShares(adapter);
  if (pendingShares < minSubmitShares) {
    log(
      `Only ${formatUnits(pendingShares, decimals)} ${baseSymbol} pending, below the ${issuer.name} minimum of ${formatUnits(minSubmitShares, decimals)}, skipping submit`,
    );
    return;
  }

  const recipient = await issuer.recipient(adapter);
  if (recipient.toLowerCase() === PLACEHOLDER_RECIPIENT) {
    throw new Error(
      `${baseSymbol} adapter recipient is still the placeholder address, refusing to submit to ${issuer.name}`,
    );
  }

  const redemptionId = newRedemptionId(baseSymbol);
  log(
    `Submitting ${formatUnits(pendingShares, decimals)} ${baseSymbol} to ${issuer.name} with redemption id ${redemptionId}`,
  );
  const tx = await issuer.submit(adapter, pendingShares, redemptionId);
  await logTxDetails(tx, issuer.submitMethod);
};

// Step 3 of the off-chain issuer redemption flow: once the issuer has settled
// the liquidity asset to the adapter, pull it back into the ARM. Partial
// settlements are claimed incrementally.
const claimIssuerWithdrawals = async (options) => {
  const { signer, minAmount = 100 } = options;
  const baseContext = await resolveArmBase(options);
  const { baseSymbol, config, liquidityAddress } = baseContext;
  const issuer = issuerForBase(baseSymbol);
  const decimals = Number(config.baseAssetDecimals ?? 6);

  const adapter = issuerAdapterContract(issuer, config.adapter, signer);
  const liquidityAsset = new ethers.Contract(
    liquidityAddress,
    ["function balanceOf(address) external view returns (uint256)"],
    signer,
  );
  const [settlingShares, settledBalance, settlementFee, liquidityDecimals] =
    await Promise.all([
      adapter.settlingShares(),
      liquidityAsset.balanceOf(config.adapter),
      issuer.settlementFee(adapter),
      tokenDecimals(liquidityAddress, signer),
    ]);

  const claimable = claimableShares({
    settlingShares,
    settledBalance,
    settlementFee,
    decimals,
    liquidityDecimals,
  });
  const minAmountBI = parseUnits(minAmount.toString(), decimals);
  if (claimable === 0n || claimable < minAmountBI) {
    log(
      `Only ${formatUnits(claimable, decimals)} claimable for ${baseSymbol} (${formatUnits(settlingShares, decimals)} settling, ${formatUnits(settledBalance, liquidityDecimals)} settled), skipping claim`,
    );
    return;
  }

  log(
    `Claiming ${formatUnits(claimable, decimals)} settled liquidity for ${baseSymbol}`,
  );
  const tx = await claimBaseAssetWithdrawal({
    baseContext,
    signer,
    shares: claimable,
  });
  await logTxDetails(tx, "claimBaseAssetRedeem");
};

module.exports = {
  claimableShares,
  requestIssuerWithdrawals,
  claimIssuerWithdrawals,
};
