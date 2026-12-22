const { Contract, formatUnits, parseUnits, ZeroAddress } = require("ethers");

const addresses = require("../utils/addresses");
const {
  adapterContract,
  parseSwapCap,
  resolveArmBase,
  setArmPrices,
} = require("../utils/arm");
const { abs } = require("../utils/maths");
const { getCurvePrices } = require("../utils/curve");
const { getKyberPrices } = require("../utils/kyber");
const { get1InchPrices } = require("../utils/1Inch");
const { logTxDetails } = require("../utils/txLogger");
const {
  convertToAsset,
  calculatePriceOffset,
  rangeSellPrice,
  rangeBuyPrice,
} = require("../utils/pricing");
const {
  exceedsMaxBuyPrice,
  fallsBelowMinSellPrice,
  haveSwapCapsChanged,
  resolveDexQuoteAmount,
  shouldUpdatePrices,
} = require("../utils/priceUpdate");

const log = require("../utils/logger")("task:prices");

// Scale a token amount to 18 decimals so ratios between amounts of assets
// with different decimals (6 or 18) stay 1e18-scaled.
const scaleTo18 = (value, decimals) => value * 10n ** BigInt(18 - decimals);

/**
 *
 * @param {*} options
 * signer - ethers signer to send transactions
 * arm - name of the ARM. eg Lido, Ethena, OETH
 * fee - basis points from mid price or spread if using offset
 * tolerance - basis points difference between current and target prices to trigger an update
 * buyPrice - target buy price (optional if midPrice or market data is provided)
 * sellPrice - target sell price (optional if midPrice or market data is provided)
 * midPrice - reference mid price to calculate buy/sell prices from (optional if buy/sell prices are provided)
 * curve/inch/kyber - whether to use Curve/1Inch/Kyber for reference prices
 * offset - price offset in basis points to add to the reference buy price when calculating target prices
 * dynamicOffset - if true, scale the offset from 0 to the DEX spread based on distance from cross price
 * dynamicOffsetFullSpreadPrice - price where dynamic offset reaches 100% of the DEX spread
 * priceOffset - whether to use the offset-based approach for calculating target prices, or just calculate off the reference mid price and fee
 * dryrun - if true, will not actually call setPrices on the ARM, just log the target prices
 * base - base asset symbol. eg STETH, WSTETH, EETH, WEETH, SUSDE, OETH, WOETH, OS
 * wrapped - adjust market prices by the adapter conversion rate
 * liquidityQuoteAmount - optional DEX buy-side amount in liquidity-token units; amount remains the base-token sell-side amount
 * minQuoteAmount - optional floor in token units for automatically sized two-sided quotes
 * restoreBuyCap - explicitly reopen unlimited buys once, retaining the remaining sell cap unless specified
 * buyCapToleranceBps - optional, share of the buy liquidity limit (2500 = 25%) that must be consumed before the limit alone triggers an update
 * @returns
 */
const setPrices = async (options) => {
  const {
    signer,
    arm,
    fee,
    tolerance,
    buyPrice,
    midPrice,
    sellPrice,
    minSellPrice,
    maxSellPrice,
    minBuyPrice,
    maxBuyPrice,
    offset,
    curve,
    inch,
    kyber,
    priceOffset,
    dryrun,
    base,
    wrapped,
    buyAmount,
    sellAmount,
    dynamicOffset,
    dynamicOffsetFullSpreadPrice,
  } = options;

  // 1. Get current ARM prices
  const baseContext = await resolveArmBase({
    arm,
    armName: options.armName,
    base,
    blockTag: options.blockTag,
  });
  const { baseSymbol, baseAddress, liquidityAddress, config } = baseContext;
  const shouldAdjustWrapped =
    wrapped !== undefined ? wrapped : !config.peggedToLiquidityAsset;
  // Base asset decimals used to scale aggregator quote amounts. Legacy ARM
  // configs don't expose baseAssetDecimals as all their assets are 18 decimals.
  const baseDecimals = Number(
    config.baseAssetDecimals ??
      (await new Contract(
        baseAddress,
        ["function decimals() view returns (uint8)"],
        signer,
      ).decimals({ blockTag: options.blockTag })),
  );
  const liquidityDecimals = Number(
    await new Contract(
      liquidityAddress,
      ["function decimals() view returns (uint8)"],
      signer,
    ).decimals({ blockTag: options.blockTag }),
  );

  log(`Getting current ARM prices:`);
  log(`base asset         : ${baseSymbol}`);
  const currentSellPrice = config.sellPrice;
  const currentBuyPrice = config.buyPrice;
  log(`current sell price : ${formatUnits(currentSellPrice, 36)}`);
  log(`current buy price  : ${formatUnits(currentBuyPrice, 36)}`);

  let targetBuyPrice;
  let targetSellPrice;
  let offsetSellSpread;
  let buyPriceWasCappedAtMax = false;
  let aboveLadderCeiling = false;
  let sellPriceWasFlooredAtMin = false;
  // 2. If no buy/sell prices are provided, calculate them using midPrice/1Inch/Curve
  if (!buyPrice && !sellPrice && (midPrice || curve || inch || kyber)) {
    // Set asset options
    const assets = {
      liquid: liquidityAddress,
      base: baseAddress,
    };
    const inchFee =
      assets.base.toLowerCase() === addresses.mainnet.stETH.toLowerCase() ||
      assets.base.toLowerCase() === addresses.mainnet.wstETH.toLowerCase()
        ? 10n
        : 30n;

    // 2.1 Get reference prices
    let referencePrices;
    if (midPrice) {
      // 2.1.a If midPrice is provided, use it directly
      referencePrices = {
        midPrice: parseUnits(midPrice.toString(), 18),
      };
    } else {
      if (curve && options.armName !== "Lido")
        throw new Error(`Curve prices only available for Lido`);

      let reserves;
      if (options.amount === undefined || options.amount === null) {
        if (baseContext.version !== "multiBase") {
          throw new Error(
            `--amount is required when pricing a legacy ${options.armName} ARM`,
          );
        }
        reserves = await baseContext.arm.getReserves(baseAddress, {
          blockTag: options.blockTag ?? "latest",
        });
      }

      const dexAmount = resolveDexQuoteAmount({
        amount: options.amount,
        minQuoteAmount: options.minQuoteAmount,
        liquidityAssets: reserves?.liquidityAssets ?? reserves?.[0],
        baseAssetReserve: reserves?.baseAssetReserve ?? reserves?.[1],
        buyLiquidity: parseSwapCap(buyAmount, liquidityDecimals),
        sellLiquidity: parseSwapCap(sellAmount, baseDecimals),
        liquidityDecimals,
        baseDecimals,
      });
      if (options.amount === undefined || options.amount === null) {
        log(
          `Using ${dexAmount} as the DEX quote amount from reserves, price liquidity, and any quote minimum`,
        );
      }

      // 2.1 Get latest market prices if no midPrice is provided
      referencePrices = inch
        ? // 2.1.b Otherwise, get prices from 1Inch
          await get1InchPrices(
            dexAmount,
            assets,
            inchFee,
            1,
            baseDecimals,
            liquidityDecimals,
            options.liquidityQuoteAmount ?? dexAmount,
          )
        : kyber
          ? // 2.1.c Or from Kyber if specified
            await getKyberPrices(
              dexAmount,
              assets,
              baseDecimals,
              liquidityDecimals,
              options.liquidityQuoteAmount ?? dexAmount,
            )
          : // 2.1.d Or from Curve if specified
            await getCurvePrices({
              ...options,
              amount: dexAmount,
              poolAddress: addresses.mainnet.CurveNgStEthPool,
            });

      // Adjust price down if a wrapped asset like sUSDe or wstETH
      if (shouldAdjustWrapped) {
        const amountIn = parseUnits(dexAmount, baseDecimals);
        // The legacy convertToAsset path returns 18 decimals while the adapter
        // converts a base decimals input to liquidity decimals
        const convertedAssets =
          config.adapter === ZeroAddress
            ? await convertToAsset(baseAddress, dexAmount, signer)
            : await (
                await adapterContract(config.adapter, signer)
              ).convertToAssets(amountIn, { blockTag: options.blockTag });
        const convertedDecimals =
          config.adapter === ZeroAddress ? 18 : liquidityDecimals;
        const wrapPrice =
          (scaleTo18(convertedAssets, convertedDecimals) * parseUnits("1")) /
          scaleTo18(amountIn, baseDecimals);

        log(`Base asset price : ${formatUnits(wrapPrice, 18)} base/liquid`);

        referencePrices.sellPrice =
          (referencePrices.sellPrice * parseUnits("1", 18)) / wrapPrice;
        referencePrices.midPrice =
          (referencePrices.midPrice * parseUnits("1", 18)) / wrapPrice;
        referencePrices.buyPrice =
          (referencePrices.buyPrice * parseUnits("1", 18)) / wrapPrice;
      }
    }

    log(
      `\nReference prices from ${
        midPrice
          ? "midPrice"
          : inch
            ? "1Inch"
            : kyber
              ? "Kyber"
              : curve
                ? "Curve"
                : "unknown source"
      }:`,
    );
    log(`mid price          : ${formatUnits(referencePrices.midPrice)}`);
    log(
      `sell price         : ${
        referencePrices.sellPrice !== undefined
          ? formatUnits(referencePrices.sellPrice)
          : "not defined"
      }`,
    );
    log(
      `buy price          : ${
        referencePrices.buyPrice !== undefined
          ? formatUnits(referencePrices.buyPrice)
          : "not defined"
      }`,
    );

    // 2.2 Calculate target prices
    if (priceOffset && referencePrices.sellPrice) {
      const offsetBN = calculatePriceOffset({
        offset,
        dynamicOffset,
        dynamicOffsetFullSpreadPrice,
        referencePrices,
        crossPrice: config.crossPrice,
      });
      const dexSpread =
        referencePrices.buyPrice > referencePrices.sellPrice
          ? referencePrices.buyPrice - referencePrices.sellPrice
          : 0n;
      // If price offset is provided, adjust the target prices accordingly
      log(`\nCalculating target prices based on offset:`);
      // Target buy price is the reference sell price plus the offset
      targetBuyPrice = (referencePrices.sellPrice + offsetBN) * BigInt(1e18);
      // Target sell price is the target buy price plus 2x fee offset
      offsetSellSpread = parseUnits(fee.toString(), 32) * BigInt(2);
      targetSellPrice = targetBuyPrice + offsetSellSpread;
      log(`offset             : ${formatUnits(offsetBN, 14)} basis points`);
      if (dynamicOffset) {
        log(
          `dynamic offset     : full spread at ${dynamicOffsetFullSpreadPrice}`,
        );
        log(`DEX spread         : ${formatUnits(dexSpread, 18)}`);
      }
      log(
        `fee                : ${formatUnits(
          BigInt(fee * 1000000),
          6,
        )} basis points`,
      );
      log(`target sell price  : ${formatUnits(targetSellPrice, 36)}`);
      log(`target buy price   : ${formatUnits(targetBuyPrice, 36)}`);
    } else {
      const offsetBN = parseUnits(offset.toString(), 14);
      // If no price offset, calculate target prices based fee and offset
      log(`\nCalculating target prices based on fee:`);
      const FeeScale = BigInt(1e6);
      const feeRate = FeeScale - BigInt(fee * 100);
      log(
        `fee                : ${formatUnits(
          BigInt(fee * 1000000),
          6,
        )} basis points`,
      );
      log(`fee rate           : ${formatUnits(feeRate, 6)} basis points`);

      const offsetMidPrice = referencePrices.midPrice - offsetBN;
      log(`offset mid price   : ${formatUnits(offsetMidPrice)}`);

      targetSellPrice = (offsetMidPrice * BigInt(1e18) * FeeScale) / feeRate;
      targetBuyPrice = (offsetMidPrice * BigInt(1e18) * feeRate) / FeeScale;
      log(`target sell price  : ${formatUnits(targetSellPrice, 36)}`);
      log(`target buy price   : ${formatUnits(targetBuyPrice, 36)}`);
    }

    // 2.3 Adjust target buy price based on min/max limits
    // The ladder can tighten while the DEX target is already below it.
    // In that case the target needs no clamping, but the live price still does.
    aboveLadderCeiling =
      options.buyCapToleranceBps !== undefined &&
      exceedsMaxBuyPrice(currentBuyPrice, maxBuyPrice);
    buyPriceWasCappedAtMax = exceedsMaxBuyPrice(targetBuyPrice, maxBuyPrice);
    targetBuyPrice = rangeBuyPrice(targetBuyPrice, minBuyPrice, maxBuyPrice);

    // 2.4 Adjust target buy price based on cross price
    const crossPrice = config.crossPrice;
    log(`\nAdjusting target prices based on cross price:`);
    log(`cross price        : ${formatUnits(crossPrice, 36)}`);
    if (targetBuyPrice >= crossPrice) {
      log(
        `target buy price  ${formatUnits(
          targetBuyPrice,
          36,
        )} is above cross price ${formatUnits(
          crossPrice,
          36,
        )} so will use cross price`,
      );
      targetBuyPrice = crossPrice - 1n;
    }

    // 2.5 For offset pricing, preserve the configured spread from the final
    // adjusted buy price rather than from the original unconstrained price.
    if (offsetSellSpread !== undefined) {
      targetSellPrice = targetBuyPrice + offsetSellSpread;
      log(
        `target sell price based on adjusted buy price: ${formatUnits(
          targetSellPrice,
          36,
        )}`,
      );
    }

    // 2.6 Adjust target sell price based on min/max limits
    sellPriceWasFlooredAtMin = fallsBelowMinSellPrice(
      targetSellPrice,
      minSellPrice,
    );
    targetSellPrice = rangeSellPrice(
      targetSellPrice,
      minSellPrice,
      maxSellPrice,
    );

    // 2.7 Adjust target sell price based on cross price
    if (targetSellPrice < crossPrice) {
      log(
        `target sell price ${formatUnits(
          targetSellPrice,
          36,
        )} is below cross price ${formatUnits(
          crossPrice,
          36,
        )} so will use cross price`,
      );
      targetSellPrice = crossPrice;
    }
  } else if (buyPrice && sellPrice) {
    targetSellPrice = parseUnits(sellPrice.toString(), 18) * BigInt(1e18);
    targetBuyPrice = parseUnits(buyPrice.toString(), 18) * BigInt(1e18);
  } else {
    throw new Error(
      `Either both buy and sell prices should be provided or midPrice`,
    );
  }
  log(`\nTarget prices have been calculated:`);
  log(`target sell price  : ${formatUnits(targetSellPrice, 36)}`);
  log(`target buy  price  : ${formatUnits(targetBuyPrice, 36)}`);

  const diffSellPrice = abs(targetSellPrice - currentSellPrice);
  log(`sell price diff    : ${formatUnits(diffSellPrice, 32)} basis points`);
  const diffBuyPrice = abs(targetBuyPrice - currentBuyPrice);
  log(`buy price diff     : ${formatUnits(diffBuyPrice, 32)} basis points`);

  // tolerance option is in basis points
  const toleranceScaled = parseUnits(tolerance.toString(), 36 - 4);
  log(`tolerance          : ${formatUnits(toleranceScaled, 32)} basis points`);

  const targetBuyAmount = parseSwapCap(buyAmount, liquidityDecimals);
  const targetSellAmount =
    options.restoreBuyCap && sellAmount === undefined
      ? config.sellLiquidityRemaining
      : parseSwapCap(sellAmount, baseDecimals);
  const swapCapsChanged = haveSwapCapsChanged(
    baseContext,
    targetBuyAmount,
    targetSellAmount,
    {
      buyCapToleranceBps: options.buyCapToleranceBps,
      restoreBuyCap: options.restoreBuyCap,
    },
  );
  if (baseContext.version === "multiBase") {
    log(`current buy amount : ${config.buyLiquidityRemaining}`);
    log(`target buy amount  : ${targetBuyAmount}`);
    log(`current sell amount: ${config.sellLiquidityRemaining}`);
    log(`target sell amount : ${targetSellAmount}`);
  }

  // decide if rates need to be updated
  if (
    shouldUpdatePrices({
      aboveLadderCeiling,
      diffSellPrice,
      diffBuyPrice,
      toleranceScaled,
      buyPriceWasCappedAtMax,
      sellPriceWasFlooredAtMin,
      swapCapsChanged,
    })
  ) {
    console.log(`About to update ARM prices`);
    console.log(`sell: ${formatUnits(targetSellPrice, 36)}`);
    console.log(`buy : ${formatUnits(targetBuyPrice, 36)}`);
    if (buyPriceWasCappedAtMax) {
      console.log(`Buy price exceeded the maximum and was capped`);
    }
    if (sellPriceWasFlooredAtMin) {
      console.log(`Sell price fell below the minimum and was raised`);
    }
    if (swapCapsChanged) {
      console.log(`Buy or sell amount has changed`);
    }

    if (dryrun) {
      console.log(`Dry run mode - not calling setPrices`);
      return;
    }

    const tx = await setArmPrices({
      baseContext,
      signer,
      buyPrice: targetBuyPrice,
      sellPrice: targetSellPrice,
      buyAmount: targetBuyAmount,
      sellAmount: targetSellAmount,
    });

    await logTxDetails(tx, "setPrices", options.confirm);
  } else {
    console.log(
      `No price update as price diff of buy ${formatUnits(
        diffBuyPrice,
        32,
      )} and sell ${formatUnits(diffSellPrice, 32)} < tolerance ${formatUnits(
        toleranceScaled,
        32,
      )} basis points`,
    );
  }
};

module.exports = {
  setPrices,
};
