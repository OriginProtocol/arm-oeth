import { ethers } from "ethers";
import { types } from "hardhat/config";

import { action } from "../lib/action";
import { settleEthenaUSDCWithdrawals } from "../ethenaUSDCQueue";
import { runUSDCWithdrawalForBases } from "../usdcQueue";
import { mainnet } from "../../utils/addresses";
const multiAssetARMAbi = require("../../../abis/MultiAssetARM.json");

action({
  name: "settleUSDCEthenaWithdraw",
  description:
    "Settle USDe RFQs and claim ready Ethena withdrawals in FIFO order",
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
        "Per adapter, cap settlement attempts and claims of already executed requests separately.",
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
      )
      .addOptionalParam(
        "unwindBelow",
        "Unwind a USDe FIFO head below this size when its quote is below the floor (USDe units). 0 disables.",
        "5000",
        types.string,
      ),
  run: async ({ signer, log, args }) => {
    const arm = new ethers.Contract(mainnet.usdcARM, multiAssetARMAbi, signer);
    log.info("Settling Ethena withdrawals into USDC");
    await runUSDCWithdrawalForBases({
      bases: args.bases,
      ethenaOnly: true,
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
        unwindBelow: args.unwindBelow,
      },
    });
  },
});
