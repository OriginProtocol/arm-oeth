const { formatUnits, parseUnits } = require("ethers");

const { MAX_SWAP_LIQUIDITY } = require("./arm");
const { resolveQuoteAmount, shouldRefreshBuyCap } = require("./tranchePricing");

const capDexAmountBySwapLiquidity = ({
  amount,
  buyLiquidity,
  sellLiquidity,
  liquidityDecimals,
  baseDecimals,
}) => {
  let cappedAmount = amount.toString();

  if (parseUnits(cappedAmount, liquidityDecimals) > buyLiquidity) {
    cappedAmount = formatUnits(buyLiquidity, liquidityDecimals);
  }
  if (parseUnits(cappedAmount, baseDecimals) > sellLiquidity) {
    cappedAmount = formatUnits(sellLiquidity, baseDecimals);
  }

  return cappedAmount;
};

const resolveDexQuoteAmount = ({
  amount,
  minQuoteAmount,
  liquidityAssets,
  baseAssetReserve,
  buyLiquidity,
  sellLiquidity,
  liquidityDecimals,
  baseDecimals,
}) => {
  if (amount !== undefined && amount !== null) return amount.toString();

  const cappedAmount = capDexAmountBySwapLiquidity({
    amount: formatUnits(liquidityAssets, liquidityDecimals),
    buyLiquidity,
    sellLiquidity:
      baseAssetReserve < sellLiquidity ? baseAssetReserve : sellLiquidity,
    liquidityDecimals,
    baseDecimals,
  });
  if (minQuoteAmount === undefined) return cappedAmount;

  // Both quote sides use this amount, so keep only precision both tokens support.
  const sharedDecimals = Math.min(liquidityDecimals, baseDecimals);
  const cappedDecimals = Math.max(liquidityDecimals, baseDecimals);
  const scale = 10n ** BigInt(cappedDecimals - sharedDecimals);
  const quoteSize = parseUnits(cappedAmount, cappedDecimals) / scale;
  const minimum = parseUnits(minQuoteAmount.toString(), sharedDecimals);
  if (minimum <= 0n) throw new Error("--min-quote-amount must be positive");
  return formatUnits(resolveQuoteAmount(quoteSize, minimum), sharedDecimals);
};

/**
 * Swaps decrement unlimited caps too. Only compare an unlimited buy target
 * when the operator explicitly requests a one-time reset.
 * Finite caps use strict comparison unless `buyCapToleranceBps` is set (2500 =
 * 25%): the buy cap then refreshes when the tranche shrinks or consumption
 * exceeds the tolerance. Finite sell caps always use strict comparison.
 */
const haveSwapCapsChanged = (
  baseContext,
  buyAmount,
  sellAmount,
  { buyCapToleranceBps, restoreBuyCap = false } = {},
) => {
  if (baseContext.version !== "multiBase") return false;
  const { buyLiquidityRemaining, sellLiquidityRemaining } = baseContext.config;

  const buyChanged =
    (buyAmount !== MAX_SWAP_LIQUIDITY || restoreBuyCap) &&
    (buyCapToleranceBps === undefined || buyCapToleranceBps === null
      ? buyAmount !== buyLiquidityRemaining
      : shouldRefreshBuyCap({
          remaining: buyLiquidityRemaining,
          target: buyAmount,
          toleranceBps: buyCapToleranceBps,
        }));
  const sellChanged =
    sellAmount !== MAX_SWAP_LIQUIDITY && sellAmount !== sellLiquidityRemaining;

  return buyChanged || sellChanged;
};

const exceedsMaxBuyPrice = (targetBuyPrice, maxBuyPrice) =>
  maxBuyPrice !== undefined &&
  maxBuyPrice !== null &&
  targetBuyPrice > parseUnits(maxBuyPrice.toString(), 36);

const fallsBelowMinSellPrice = (targetSellPrice, minSellPrice) =>
  minSellPrice !== undefined &&
  minSellPrice !== null &&
  targetSellPrice < parseUnits(minSellPrice.toString(), 36);

const shouldUpdatePrices = ({
  diffSellPrice,
  diffBuyPrice,
  toleranceScaled,
  aboveLadderCeiling = false,
  buyPriceWasCappedAtMax,
  sellPriceWasFlooredAtMin,
  swapCapsChanged,
}) => {
  const boundedPriceChanged =
    ((buyPriceWasCappedAtMax || aboveLadderCeiling) && diffBuyPrice > 0n) ||
    (sellPriceWasFlooredAtMin && diffSellPrice > 0n);

  return (
    diffSellPrice > toleranceScaled ||
    diffBuyPrice > toleranceScaled ||
    boundedPriceChanged ||
    swapCapsChanged
  );
};

module.exports = {
  capDexAmountBySwapLiquidity,
  exceedsMaxBuyPrice,
  fallsBelowMinSellPrice,
  haveSwapCapsChanged,
  resolveDexQuoteAmount,
  shouldUpdatePrices,
};
