import { types } from "hardhat/config";

import { action } from "../lib/action";
import { resolveMainnetARM } from "../lib/arm";
import { setActiveMarket } from "../admin";

action({
  name: "setActiveMarketAction",
  description: "Set Active Market - Mainnet",
  chains: [1],
  params: (t) =>
    t
      .addParam(
        "arm",
        "ARM to set the active market for: lido, etherfi, ethena, oeth, usdc, or weth",
        undefined,
        types.string,
      )
      .addParam(
        "market",
        "Address of a lending market supported by the ARM. The zero address removes the active market",
        undefined,
        types.string,
      ),
  run: async ({ signer, log, args }) => {
    const arm = resolveMainnetARM({
      arm: String(args.arm),
      signer,
    });
    log.info(`Setting ${arm.name} ARM active market to ${args.market}`);
    await setActiveMarket({
      signer,
      arm: arm.contract,
      market: String(args.market),
    });
  },
});
