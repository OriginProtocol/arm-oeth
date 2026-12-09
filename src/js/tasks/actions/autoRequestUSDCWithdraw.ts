import { ethers } from "ethers";
import { types } from "hardhat/config";

import { action } from "../lib/action";
import { DEFAULT_ETHENA_GAS_TOLERANCE } from "../ethenaUSDCQueue";
import {
  DEFAULT_USDC_WITHDRAW_BASES,
  requestUSDCWithdrawals,
  runUSDCWithdrawalForBases,
} from "../usdcQueue";
import { mainnet } from "../../utils/addresses";
const multiAssetARMAbi = require("../../../abis/MultiAssetARM.json");

action({
  name: "autoRequestUSDCWithdraw",
  description:
    "Request USDC ARM redemptions through Paxos or the Ethena adapters",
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
        "Minimum balance required before a withdrawal request is made (token units).",
        "100",
        types.string,
      )
      .addOptionalParam(
        "thresholdAmount",
        "Threshold above which a withdrawal request is triggered (token units).",
        1000,
        types.float,
      )
      .addOptionalParam(
        "tolerance",
        "Minimum change in estimated Ethena relayer gas cost before updating the adapter, in USDC.",
        DEFAULT_ETHENA_GAS_TOLERANCE,
        types.string,
      ),
  run: async ({ signer, log, args }) => {
    const arm = new ethers.Contract(mainnet.usdcARM, multiAssetARMAbi, signer);

    log.info("Requesting USDC ARM withdrawals");
    await runUSDCWithdrawalForBases({
      bases: args.bases,
      actionName: "Requesting withdrawals",
      fn: requestUSDCWithdrawals,
      options: {
        signer,
        arm,
        armName: "USDC",
        minAmount: args.minAmount,
        thresholdAmount: args.thresholdAmount,
        tolerance: args.tolerance,
      },
    });
  },
});
