import { ethers } from "ethers";
import { types } from "hardhat/config";

import { action } from "../lib/action";
import { settleEthenaUSDCWithdrawals } from "../ethenaUSDCQueue";
import { usdcWithdrawBases } from "../usdcQueue";
import { runForBases } from "../../utils/priceActionUtils";
import { mainnet } from "../../utils/addresses";
const multiAssetARMAbi = require("../../../abis/MultiAssetARM.json");

action({
  name: "settleUSDCEthenaWithdraw",
  description:
    "Claim matured sUSDe cooldowns and authorize/submit Ethena RFQs for the USDC ARM",
  chains: [1],
  params: (t) =>
    t
      .addOptionalParam(
        "bases",
        "USDE,SUSDE, or all registered Ethena bases.",
        "all",
        types.string,
      )
      .addOptionalParam(
        "maxRequests",
        "Maximum settlement attempts per adapter, excluding executed requests.",
        20,
        types.int,
      )
      .addOptionalParam(
        "orderTtl",
        "On-chain order validity in seconds, up to 900 (15 minutes).",
        120,
        types.int,
      )
      .addOptionalParam(
        "lookbackBlocks",
        "Blocks to search when recovering an existing RFQ authorization.",
        10_000,
        types.int,
      ),
  run: async ({ signer, log, args }) => {
    const arm = new ethers.Contract(mainnet.usdcARM, multiAssetARMAbi, signer);
    log.info("Settling Ethena withdrawals into USDC");
    await runForBases({
      bases: await usdcWithdrawBases({
        arm,
        bases: args.bases,
        ethenaOnly: true,
      }),
      actionName: "Settling Ethena withdrawals",
      fn: settleEthenaUSDCWithdrawals,
      continueOnError: true,
      options: {
        signer,
        arm,
        armName: "USDC",
        logError: log.error,
        maxRequests: args.maxRequests,
        orderTtl: args.orderTtl,
        lookbackBlocks: args.lookbackBlocks,
      },
    });
  },
});
