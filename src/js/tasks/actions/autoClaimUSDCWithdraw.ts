import { ethers } from "ethers";
import { types } from "hardhat/config";

import { action } from "../lib/action";
import { claimPaxosWithdrawals } from "../paxosQueue";
import { runForBases } from "../../utils/priceActionUtils";
import { mainnet } from "../../utils/addresses";
const multiAssetARMAbi = require("../../../abis/MultiAssetARM.json");

action({
  name: "autoClaimUSDCWithdraw",
  description: "Claim USDC settled by Paxos redemptions for the USDC ARM",
  chains: [1],
  maxGasPrice: 10,
  params: (t) =>
    t
      .addOptionalParam(
        "bases",
        "Comma-separated list of base assets to claim withdrawals for.",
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

    log.info("Claiming USDC ARM withdrawals settled by Paxos");
    await runForBases({
      bases: String(args.bases).split(","),
      actionName: "Claiming withdrawals",
      fn: claimPaxosWithdrawals,
      options: {
        signer,
        arm,
        armName: "USDC",
        minAmount: args.minAmount,
      },
    });
  },
});
