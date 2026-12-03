import { ethers } from "ethers";
import { types } from "hardhat/config";

import { action } from "../lib/action";
import { setPrices } from "../armPrices";
import { setPricesForBases } from "../../utils/priceActionUtils";
import { mainnet } from "../../utils/addresses";
const multiAssetARMAbi = require("../../../abis/MultiAssetARM.json");

type USDCBase = "PYUSD" | "USDG" | "OPENUSD";

// Buy-side bounds must stay below each base asset's cross price. Paxos
// settles 1:1 so its cross price is 0.99997, while Bridge charges a 0.1%
// settlement fee on Open USD so its cross price is 0.999.
const BUY_PRICE_BOUNDS: Record<USDCBase, { max: number; min: number }> = {
  PYUSD: { max: 0.99995, min: 0.998 },
  USDG: { max: 0.99995, min: 0.998 },
  OPENUSD: { max: 0.9989, min: 0.997 },
};

const registerSetPricesUSDCAction = (base: USDCBase) =>
  action({
    name: `setPricesUSDC${base}`,
    description: `Set ${base} prices for USDC ARM`,
    chains: [1],
    // Price points are operator-overridable from the scheduled command in
    // talos (talos UI → schedules → command field).
    params: (t) =>
      t
        .addOptionalParam(
          "buyPrice",
          "Exact buy price; when set, sellPrice must also be set (USDC per base asset).",
          undefined,
          types.float,
        )
        .addOptionalParam(
          "sellPrice",
          "Exact sell price; when set, buyPrice must also be set (base asset per USDC).",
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
          "Upper bound for buy-side price (USDC per base asset).",
          BUY_PRICE_BOUNDS[base].max,
          types.float,
        )
        .addOptionalParam(
          "minBuyPrice",
          "Lower bound for buy-side price (USDC per base asset).",
          BUY_PRICE_BOUNDS[base].min,
          types.float,
        )
        .addOptionalParam(
          "maxSellPrice",
          "Upper bound for sell-side price (USDC per base asset).",
          1.0,
          types.float,
        )
        .addOptionalParam(
          "minSellPrice",
          "Lower bound for sell-side price (USDC per base asset).",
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
        ),
    run: async ({ signer, log, args }) => {
      const arm = new ethers.Contract(
        mainnet.usdcARM,
        multiAssetARMAbi,
        signer,
      );

      log.info(`Setting ${base} prices for USDC ARM`);
      await setPricesForBases({
        setPrices,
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
          tolerance: args.tolerance,
          fee: args.fee,
          offset: args.offset,
          dynamicOffset: args.dynamicOffset,
          dynamicOffsetFullSpreadPrice: args.dynamicOffsetFullSpreadPrice,
          priceOffset: true,
          blockTag: "latest",
          wrapped: false,
        },
      });
    },
  });

registerSetPricesUSDCAction("PYUSD");
registerSetPricesUSDCAction("USDG");
registerSetPricesUSDCAction("OPENUSD");
