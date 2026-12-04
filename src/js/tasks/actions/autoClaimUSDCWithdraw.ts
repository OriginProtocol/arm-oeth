import { ethers } from "ethers";
import { types } from "hardhat/config";

import { action } from "../lib/action";
import {
  DEFAULT_USDC_WITHDRAW_BASES,
  claimUSDCWithdrawals,
  usdcWithdrawBases,
} from "../usdcQueue";
import { runForBases } from "../../utils/priceActionUtils";
import { mainnet } from "../../utils/addresses";
const multiAssetARMAbi = require("../../../abis/MultiAssetARM.json");

action({
  name: "autoClaimUSDCWithdraw",
  description: "Claim USDC settled through Paxos or Ethena for the USDC ARM",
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
        "Minimum settled USDC required before a claim is made (1 = 1 USDC).",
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
    await runForBases({
      bases: await usdcWithdrawBases({ arm, bases: args.bases }),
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
