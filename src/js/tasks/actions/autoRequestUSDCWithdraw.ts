import { ethers } from "ethers";
import { types } from "hardhat/config";

import { action } from "../lib/action";
import { requestIssuerWithdrawals } from "../issuerQueue";
import { runForBases } from "../../utils/priceActionUtils";
import { mainnet } from "../../utils/addresses";
const multiAssetARMAbi = require("../../../abis/MultiAssetARM.json");

action({
  name: "autoRequestUSDCWithdraw",
  description:
    "Request and submit Paxos/Bridge redemptions of PYUSD/USDG/Open USD from the USDC ARM",
  chains: [1],
  params: (t) =>
    t
      .addOptionalParam(
        "bases",
        "Comma-separated list of base assets to request withdrawals for. Add OPENUSD once Open USD is live on the USDC ARM.",
        "PYUSD,USDG",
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
      ),
  run: async ({ signer, log, args }) => {
    const arm = new ethers.Contract(mainnet.usdcARM, multiAssetARMAbi, signer);

    log.info("Requesting USDC ARM withdrawals via Paxos and Bridge");
    await runForBases({
      bases: String(args.bases).split(","),
      actionName: "Requesting withdrawals",
      fn: requestIssuerWithdrawals,
      options: {
        signer,
        arm,
        armName: "USDC",
        minAmount: args.minAmount,
        thresholdAmount: args.thresholdAmount,
      },
    });
  },
});
