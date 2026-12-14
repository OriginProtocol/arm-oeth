import { ethers } from "ethers";
import { types } from "hardhat/config";

import { action } from "../lib/action";
import {
  DEFAULT_USDC_WITHDRAW_BASES,
  claimUSDCWithdrawals,
  runUSDCWithdrawalForBases,
} from "../usdcQueue";
import { mainnet } from "../../utils/addresses";
const multiAssetARMAbi = require("../../../abis/MultiAssetARM.json");

action({
  name: "autoClaimUSDCWithdraw",
  description:
    "Claim settled USDC or mature sUSDe withdrawals for the USDC ARM",
  chains: [1],
  params: (t) =>
    t
      .addOptionalParam(
        "bases",
        "Comma-separated bases (PYUSD,USDG,USDE,SUSDE), or all registered bases.",
        DEFAULT_USDC_WITHDRAW_BASES,
        types.string,
      )
      .addOptionalParam(
        "minAmount",
        "Minimum settled USDC before claiming (1 = 1 USDC). Mature sUSDe claims pay USDe and skip this cutoff.",
        100,
        types.float,
      )
      .addOptionalParam(
        "maxRequests",
        "Maximum whole FIFO requests per Ethena adapter claim.",
        20,
        types.int,
      ),
  run: async ({ signer, log, args }) => {
    const arm = new ethers.Contract(mainnet.usdcARM, multiAssetARMAbi, signer);

    log.info("Claiming settled USDC ARM withdrawals");
    await runUSDCWithdrawalForBases({
      bases: args.bases,
      actionName: "Claiming withdrawals",
      fn: claimUSDCWithdrawals,
      options: {
        signer,
        arm,
        armName: "USDC",
        minAmount: args.minAmount,
        maxRequests: args.maxRequests,
      },
    });
  },
});
