import { ethers } from "ethers";

import { action } from "../lib/action";
import { collectFees } from "../admin";
import { mainnet } from "../../utils/addresses";
const multiAssetARMAbi = require("../../../abis/MultiAssetARM.json");

action({
  name: "collectUSDCFees",
  description: "Collect fees from USDC ARM",
  chains: [1],
  maxGasPrice: 5,
  run: async ({ signer, log }) => {
    const arm = new ethers.Contract(mainnet.usdcARM, multiAssetARMAbi, signer);

    log.info("Collecting fees from USDC ARM");
    await collectFees({ signer, arm });
  },
});
