import { ethers } from "ethers";
import { types } from "hardhat/config";

import { action } from "../lib/action";
import { claimIssuerWithdrawals } from "../issuerQueue";
import { runForBases } from "../../utils/priceActionUtils";
import { mainnet } from "../../utils/addresses";
const multiAssetARMAbi = require("../../../abis/MultiAssetARM.json");

action({
  name: "autoClaimUSDCWithdraw",
  description:
    "Claim USDC settled by Paxos and Bridge redemptions for the USDC ARM",
  chains: [1],
  params: (t) =>
    t
      .addOptionalParam(
        "bases",
        "Comma-separated list of base assets to claim withdrawals for. Add OPENUSD once Open USD is live on the USDC ARM.",
        "PYUSD,USDG",
        types.string,
      )
      .addOptionalParam(
        "minAmount",
        "Minimum settled amount required before a claim is made (token units).",
        100,
        types.float,
      ),
  run: async ({ signer, log, args }) => {
    const arm = new ethers.Contract(mainnet.usdcARM, multiAssetARMAbi, signer);

    log.info("Claiming USDC ARM withdrawals settled by Paxos and Bridge");
    await runForBases({
      bases: String(args.bases).split(","),
      actionName: "Claiming withdrawals",
      fn: claimIssuerWithdrawals,
      options: {
        signer,
        arm,
        armName: "USDC",
        minAmount: args.minAmount,
      },
    });
  },
});
