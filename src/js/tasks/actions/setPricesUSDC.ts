import { ethers } from "ethers";
import { types } from "hardhat/config";

import { action } from "../lib/action";
import { setPrices } from "../armPrices";
import { setPricesForBases } from "../../utils/priceActionUtils";
import { mainnet } from "../../utils/addresses";
import { resolveARMTranche } from "../../utils/armTranchePricing";
import { scaledInt } from "../../utils/tranchePricing";
const multiAssetARMAbi = require("../../../abis/MultiAssetARM.json");

const DEFAULT_LADDER = "50:2.5,70:3.5,85:5";

const registerSetPricesUSDCAction = (
  base: "PYUSD" | "USDG" | "USDE" | "SUSDE",
) =>
  action({
    name: `setPricesUSDC${base}`,
    talosOnly: true,
    description: `Set ${base} prices for USDC ARM`,
    chains: [1],
    maxGasPrice: 30,
    // Price points are operator-overridable from the scheduled command in
    // talos (talos UI → schedules → command field).
    params: (t) =>
      t
        .addOptionalParam(
          "buyPrice",
          "Exact normalized buy price; supply sellPrice too. For sUSDe, 1 is its adapter NAV in USDC.",
          undefined,
          types.float,
        )
        .addOptionalParam(
          "sellPrice",
          "Exact normalized sell price; supply buyPrice too. For sUSDe, 1 is its adapter NAV in USDC.",
          undefined,
          types.float,
        )
        .addOptionalParam(
          "buyAmount",
          "USDC remaining at the buy price, in token units (1 = 1 USDC).",
          undefined,
          types.float,
        )
        .addOptionalParam(
          "sellAmount",
          "Base asset remaining at the sell price, in token units (1 = 1 token).",
          undefined,
          types.float,
        )
        .addOptionalParam(
          "maxBuyPrice",
          "Upper bound for the normalized buy price (1 = adapter NAV in USDC).",
          0.99995,
          types.float,
        )
        .addOptionalParam(
          "minBuyPrice",
          "Lower bound for the normalized buy price (1 = adapter NAV in USDC).",
          0.998,
          types.float,
        )
        .addOptionalParam(
          "maxSellPrice",
          "Upper bound for the normalized sell price (1 = adapter NAV in USDC).",
          1.0,
          types.float,
        )
        .addOptionalParam(
          "minSellPrice",
          "Lower bound for the normalized sell price (1 = adapter NAV in USDC).",
          0.99997,
          types.float,
        )
        .addOptionalParam(
          "amount",
          "Override for the DEX swap amount used to fetch the reference price quote.",
          undefined,
          types.float,
        )
        .addOptionalParam(
          "minQuoteAmount",
          "Minimum automatic non-tranche DEX quote amount in token units (1 = 1 token).",
          1_000,
          types.float,
        )
        .addOptionalParam(
          "inch",
          "Use 1Inch as the aggregator price source.",
          false,
          types.boolean,
        )
        .addOptionalParam(
          "kyber",
          "Use Kyber as the aggregator price source.",
          true,
          types.boolean,
        )
        .addOptionalParam(
          "offset",
          "Price offset applied to aggregator quotes.",
          0.2,
          types.float,
        )
        .addOptionalParam(
          "dynamicOffset",
          "Use a dynamic offset that scales from zero at cross price to the DEX spread at the full-spread price.",
          false,
          types.boolean,
        )
        .addOptionalParam(
          "dynamicOffsetFullSpreadPrice",
          "DEX sell price where dynamic offset reaches 100% of the DEX spread.",
          0.999,
          types.float,
        )
        .addOptionalParam(
          "tolerance",
          "Tolerance used when comparing target and current prices.",
          0.09,
          types.float,
        )
        .addOptionalParam(
          "fee",
          "Swap fee in basis points used by setPrices when computing target prices.",
          2,
          types.float,
        )
        .addOptionalParam(
          "tranche",
          "Use a liquidity tranche for the buy limit and DEX quote size, with a utilisation ladder for the maximum buy price. Overrides --buy-amount and --amount.",
          false,
          types.boolean,
        )
        .addOptionalParam(
          "tranchePct",
          "Independent per-asset tranche as a percentage of available USDC (35 = 35%).",
          35,
          types.float,
        )
        .addOptionalParam(
          "trancheStep",
          "Tranche rounding step in USDC (25000 = round to 25,000 USDC).",
          25000,
          types.float,
        )
        .addOptionalParam(
          "trancheMin",
          "Minimum tranche in USDC; below it the whole available liquidity is the tranche.",
          25000,
          types.float,
        )
        .addOptionalParam(
          "ladder",
          "Utilisation ladder 'u%:bps,...', linearly interpolated. 50:2.5,70:3.5,85:5 = 2.5 bps below 50%, 3.5 bps at 70%, 5 bps from 85%.",
          DEFAULT_LADDER,
          types.string,
        )
        .addOptionalParam(
          "ladderStep",
          "Discount quantisation in basis points (0.25 = 0.25 bps notches).",
          0.25,
          types.float,
        )
        .addOptionalParam(
          "capTolerance",
          "Share of the tranche consumed before the buy limit alone triggers an update (0.25 = 25%).",
          0.25,
          types.float,
        )
        .addOptionalParam(
          "dryrun",
          "Compute and log target prices without sending a transaction.",
          false,
          types.boolean,
        ),
    run: async ({ signer, log, args }) => {
      const arm = new ethers.Contract(
        mainnet.usdcARM,
        multiAssetARMAbi,
        signer,
      );
      const blockTag = await signer.provider!.getBlockNumber();
      const trancheParams = args.tranche
        ? {
            tranchePctBps: scaledInt(
              args.tranchePct,
              100,
              "tranche percentage",
            ),
            trancheStepWei: ethers.parseUnits(args.trancheStep.toString(), 6),
            trancheMinWei: ethers.parseUnits(args.trancheMin.toString(), 6),
            ladder: args.ladder,
            ladderStepBps100: scaledInt(args.ladderStep, 100, "ladder step"),
            buyCapToleranceBps: scaledInt(
              args.capTolerance,
              10000,
              "cap tolerance",
            ),
          }
        : undefined;

      if (
        trancheParams &&
        (args.buyAmount !== undefined || args.amount !== undefined)
      ) {
        log.warn(
          "--tranche is set: --buy-amount and --amount are ignored, the tranche sets both",
        );
      }
      const setPricesFn = trancheParams
        ? async (options: any) => {
            const overrides = await resolveARMTranche({
              arm,
              armName: "USDC",
              base,
              blockTag,
              maxBuyPrice: options.maxBuyPrice,
              ...trancheParams,
            });
            const { buyPrice, sellPrice, minBuyPrice } = options;
            if (
              !buyPrice &&
              !sellPrice &&
              minBuyPrice &&
              ethers.parseUnits(overrides.maxBuyPrice, 36) <
                ethers.parseUnits(minBuyPrice.toString(), 36)
            ) {
              throw new Error(
                `Effective buy ceiling ${overrides.maxBuyPrice} is below --min-buy-price ${minBuyPrice} for ${base}. Adjust --ladder, --max-buy-price or --min-buy-price.`,
              );
            }
            return setPrices({
              ...options,
              buyAmount: overrides.buyAmount,
              amount: overrides.amount,
              liquidityQuoteAmount: overrides.liquidityQuoteAmount,
              maxBuyPrice: overrides.maxBuyPrice,
            });
          }
        : setPrices;

      log.info(`Setting ${base} prices for USDC ARM`);
      await setPricesForBases({
        setPrices: setPricesFn,
        bases: [base],
        options: {
          signer,
          arm,
          armName: "USDC",
          buyPrice: args.buyPrice,
          sellPrice: args.sellPrice,
          buyAmount: args.buyAmount,
          sellAmount: args.sellAmount,
          maxSellPrice: args.maxSellPrice,
          minSellPrice: args.minSellPrice,
          maxBuyPrice: args.maxBuyPrice,
          minBuyPrice: args.minBuyPrice,
          kyber: args.kyber,
          inch: args.inch,
          amount: args.amount,
          minQuoteAmount: args.minQuoteAmount,
          tolerance: args.tolerance,
          fee: args.fee,
          offset: args.offset,
          dynamicOffset: args.dynamicOffset,
          dynamicOffsetFullSpreadPrice: args.dynamicOffsetFullSpreadPrice,
          priceOffset: true,
          blockTag,
          wrapped: base === "SUSDE",
          dryrun: args.dryrun,
          buyCapToleranceBps: trancheParams?.buyCapToleranceBps,
        },
      });
    },
  });

registerSetPricesUSDCAction("PYUSD");
registerSetPricesUSDCAction("USDG");
registerSetPricesUSDCAction("USDE");
registerSetPricesUSDCAction("SUSDE");
