import { ethers } from "ethers";
import { types } from "hardhat/config";

import { resolveARMTranche } from "../../utils/armTranchePricing";
import { scaledInt } from "../../utils/tranchePricing";
import { action } from "../lib/action";
import { setPrices } from "../armPrices";
import { setPricesForBases } from "../../utils/priceActionUtils";
import { mainnet } from "../../utils/addresses";
const multiAssetARMAbi = require("../../../abis/MultiAssetARM.json");

const LIDO_BASES = new Set(["STETH", "WSTETH"]);
const SUPPORTED_BASES = new Set(["STETH", "WSTETH", "EETH", "WEETH"]);

const lidoDefaults = {
  maxBuyPrice: 0.9999,
  minBuyPrice: 0.998,
  maxSellPrice: 1,
  minSellPrice: 0.9999,
  tolerance: 0.1,
  inch: true,
  kyber: false,
};

const etherFiDefaults = {
  maxBuyPrice: 0.9998,
  minBuyPrice: 0.99,
  maxSellPrice: 1,
  minSellPrice: 0.99996,
  tolerance: 0.09,
  inch: false,
  kyber: true,
};

const trancheOptions = [
  ["tranchePct", "Available WETH per base asset in percent (35 = 35%).", 35],
  ["trancheStep", "Rounding step in WETH.", 1],
  ["trancheMin", "Minimum tranche in WETH, capped at available liquidity.", 1],
  [
    "minQuoteAmount",
    "Minimum DEX quote in WETH, independent of the buy cap.",
    1,
  ],
  [
    "ladder",
    "Utilisation percent and minimum discount in bps.",
    "50:2.5,70:3.5,85:5",
  ],
  ["ladderStep", "Discount step in bps (0.25 = a quarter basis point).", 0.25],
  [
    "capTolerance",
    "Consumed fraction before refreshing a buy cap (0.25 = 25%).",
    0.25,
  ],
] as const;

const profileKey = (profile: string, key: string) =>
  profile + key[0].toUpperCase() + key.slice(1);

function trancheParams(args: Record<string, any>, profile: string) {
  const value = (key: string) => args[profileKey(profile, key)] ?? args[key];
  const weth = (key: string) => {
    const amount = ethers.parseEther(String(value(key)));
    if (amount <= 0n) throw new Error(`${key} must be positive`);
    return amount;
  };
  const buyCapToleranceBps = scaledInt(
    value("capTolerance"),
    10000,
    "cap tolerance",
  );
  if (buyCapToleranceBps < 0 || buyCapToleranceBps >= 10000) {
    throw new Error("Cap tolerance must be >= 0 and < 1");
  }
  return {
    tranchePctBps: scaledInt(value("tranchePct"), 100, "tranche percentage"),
    trancheStepWei: weth("trancheStep"),
    trancheMinWei: weth("trancheMin"),
    minQuoteAmount: weth("minQuoteAmount"),
    ladder: value("ladder"),
    ladderStepBps100: scaledInt(value("ladderStep"), 100, "ladder step"),
    buyCapToleranceBps,
  };
}

action({
  name: "setPricesWETH",
  talosOnly: true,
  description: "Set prices for WETH ARM",
  chains: [1],
  maxGasPrice: 30,
  params: (t) => {
    t.addOptionalParam(
      "bases",
      "Comma-separated list of base assets to set prices for.",
      "STETH,WSTETH,EETH,WEETH",
      types.string,
    )
      .addOptionalParam(
        "buyPrice",
        "Exact buy price; when set, sellPrice must also be set (WETH per base asset).",
        undefined,
        types.float,
      )
      .addOptionalParam(
        "sellPrice",
        "Exact sell price; when set, buyPrice must also be set (WETH per base asset).",
        undefined,
        types.float,
      )
      .addOptionalParam(
        "buyAmount",
        "WETH remaining at the buy price, in token units (1 = 1 WETH).",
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
        "Override the profile upper bound for the buy-side price.",
        undefined,
        types.float,
      )
      .addOptionalParam(
        "minBuyPrice",
        "Override the profile lower bound for the buy-side price.",
        undefined,
        types.float,
      )
      .addOptionalParam(
        "maxSellPrice",
        "Override the profile upper bound for the sell-side price.",
        undefined,
        types.float,
      )
      .addOptionalParam(
        "minSellPrice",
        "Override the profile lower bound for the sell-side price.",
        undefined,
        types.float,
      )
      .addOptionalParam(
        "amount",
        "Override the DEX swap amount used to fetch reference price quotes.",
        undefined,
        types.float,
      )
      .addOptionalParam(
        "inch",
        "Override whether 1Inch is the aggregator price source.",
        undefined,
        types.boolean,
      )
      .addOptionalParam(
        "kyber",
        "Override whether Kyber is the aggregator price source.",
        undefined,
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
        "Override the profile tolerance used when comparing target and current prices.",
        undefined,
        types.float,
      )
      .addOptionalParam(
        "fee",
        "Swap fee in basis points used when computing target prices.",
        2,
        types.float,
      )
      .addOptionalParam(
        "tranche",
        "Size buy caps and quotes from available WETH and apply a utilisation ladder.",
        false,
        types.boolean,
      )
      .addOptionalParam(
        "restoreBuyCap",
        "Restore unlimited buys once when leaving tranche mode, even if prices are unchanged.",
        false,
        types.boolean,
      )
      .addOptionalParam(
        "dryrun",
        "Log prices without submitting transactions.",
        false,
        types.boolean,
      );
    for (const [key, description, initial] of trancheOptions) {
      const type = typeof initial === "string" ? types.string : types.float;
      t.addOptionalParam(key, description, initial, type);
      for (const profile of ["lido", "etherfi"]) {
        t.addOptionalParam(
          profileKey(profile, key),
          `${profile} override. ${description}`,
          undefined,
          type,
        );
      }
    }
  },
  run: async ({ signer, log, args }) => {
    const arm = new ethers.Contract(mainnet.wethARM, multiAssetARMAbi, signer);
    const bases = String(args.bases)
      .split(",")
      .map((base) => base.trim().toUpperCase())
      .filter(Boolean);

    const unsupported = bases.filter((base) => !SUPPORTED_BASES.has(base));
    if (unsupported.length > 0) {
      throw new Error(
        `Unsupported WETH ARM base asset${unsupported.length === 1 ? "" : "s"}: ${unsupported.join(", ")}`,
      );
    }
    if (bases.length === 0) {
      throw new Error("At least one WETH ARM base asset is required");
    }

    if (args.restoreBuyCap && (args.tranche || args.buyAmount !== undefined)) {
      throw new Error(
        "--restore-buy-cap cannot be combined with --tranche true or --buy-amount",
      );
    }

    const aggregatorOverridden =
      args.inch !== undefined || args.kyber !== undefined;

    if (
      args.tranche &&
      (args.buyAmount !== undefined || args.amount !== undefined)
    ) {
      log.warn("--tranche overrides --buy-amount and --amount");
    }
    const blockTag = args.tranche
      ? await signer.provider!.getBlockNumber()
      : "latest";
    // Resolve both profiles before sending any updates so an invalid ladder
    // cannot leave a mixed run partially configured.
    const targets = [];
    log.info("Setting prices for WETH ARM");
    for (const base of bases) {
      const defaults = LIDO_BASES.has(base) ? lidoDefaults : etherFiDefaults;
      const maxBuyPrice = args.maxBuyPrice ?? defaults.maxBuyPrice;
      const minBuyPrice = args.minBuyPrice ?? defaults.minBuyPrice;
      const params = args.tranche
        ? trancheParams(args, LIDO_BASES.has(base) ? "lido" : "etherfi")
        : undefined;
      const tranche =
        params &&
        (await resolveARMTranche({
          arm,
          armName: "WETH",
          base,
          blockTag,
          maxBuyPrice,
          ...params,
        }));
      if (
        tranche &&
        !args.buyPrice &&
        !args.sellPrice &&
        ethers.parseUnits(tranche.maxBuyPrice, 36) <
          ethers.parseUnits(String(minBuyPrice), 36)
      ) {
        throw new Error(
          `Effective buy ceiling ${tranche.maxBuyPrice} is below --min-buy-price ${minBuyPrice} for ${base}`,
        );
      }
      targets.push({
        base,
        options: {
          signer,
          arm,
          armName: "WETH",
          buyPrice: args.buyPrice,
          sellPrice: args.sellPrice,
          buyAmount: tranche?.buyAmount ?? args.buyAmount,
          sellAmount: args.sellAmount,
          maxSellPrice: args.maxSellPrice ?? defaults.maxSellPrice,
          minSellPrice: args.minSellPrice ?? defaults.minSellPrice,
          maxBuyPrice: tranche?.maxBuyPrice ?? maxBuyPrice,
          minBuyPrice,
          kyber: aggregatorOverridden ? Boolean(args.kyber) : defaults.kyber,
          inch: aggregatorOverridden ? Boolean(args.inch) : defaults.inch,
          amount: tranche?.amount ?? args.amount,
          liquidityQuoteAmount: tranche?.liquidityQuoteAmount,
          buyCapToleranceBps: params?.buyCapToleranceBps,
          restoreBuyCap: args.restoreBuyCap,
          dryrun: args.dryrun,
          tolerance: args.tolerance ?? defaults.tolerance,
          fee: args.fee,
          offset: args.offset,
          dynamicOffset: args.dynamicOffset,
          dynamicOffsetFullSpreadPrice: args.dynamicOffsetFullSpreadPrice,
          priceOffset: true,
          blockTag,
        },
      });
    }
    for (const { base, options } of targets) {
      await setPricesForBases({ setPrices, bases: [base], options });
    }
  },
});
