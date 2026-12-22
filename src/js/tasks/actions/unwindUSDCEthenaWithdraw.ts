import { ethers } from "ethers";
import { types } from "hardhat/config";

import { action } from "../lib/action";
import { mainnet } from "../../utils/addresses";
import { logTxDetails } from "../../utils/txLogger";
const multiAssetARMAbi = require("../../../abis/MultiAssetARM.json");

const UNWIND_CLAIM_FLAG = 1n << 255n;

action({
  name: "unwindUSDCEthenaWithdraw",
  description:
    "Unwind the USDe adapter’s unexecuted FIFO head back to the USDC ARM",
  chains: [1],
  params: (t) =>
    t.addParam(
      "requestId",
      "Expected FIFO head request ID",
      undefined,
      types.string,
    ),
  run: async ({ signer, args }) => {
    const arm = new ethers.Contract(mainnet.usdcARM, multiAssetARMAbi, signer);
    const requestId = ethers.getUint(args.requestId);
    if (requestId >= UNWIND_CLAIM_FLAG)
      throw new Error("--request-id is out of range");
    // The adapter reads the top bit of the shares argument as "unwind this FIFO head".
    const command = UNWIND_CLAIM_FLAG | requestId;
    const tx = await arm.claimBaseAssetRedeem(mainnet.USDe, command);
    await logTxDetails(tx, "unwindUSDCEthenaWithdraw");
  },
});
