import { ethers } from "ethers";
import { types } from "hardhat/config";

import { action } from "../lib/action";
import { mainnet } from "../../utils/addresses";
import { logTxDetails } from "../../utils/txLogger";
const multiAssetARMAbi = require("../../../abis/MultiAssetARM.json");

action({
  name: "unwindUSDCEthenaWithdraw",
  description:
    "Unwind the USDe adapter’s unexecuted FIFO head back to the USDC ARM",
  chains: [1],
  params: (t) =>
    t
      .addParam(
        "base",
        "Ethena base on the USDC ARM (USDE)",
        undefined,
        types.string,
      )
      .addParam(
        "requestId",
        "Expected FIFO head request ID",
        undefined,
        types.string,
      )
      .addParam(
        "orderHash",
        "Expected order hash, or the zero hash for an unauthorized request",
        undefined,
        types.string,
      ),
  run: async ({ signer, args }) => {
    if (args.base.toUpperCase() !== "USDE")
      throw new Error("--base must be USDE. sUSDe requests settle in USDC.");
    if (!ethers.isHexString(args.orderHash, 32))
      throw new Error("--order-hash must be a 32-byte hash");

    const arm = new ethers.Contract(mainnet.usdcARM, multiAssetARMAbi, signer);
    const { adapter: adapterAddress } = await arm.baseAssetConfigs(
      mainnet.USDe,
    );
    if (adapterAddress === ethers.ZeroAddress)
      throw new Error("USDE is not registered on the USDC ARM");
    const adapter = new ethers.Contract(
      adapterAddress,
      [
        "function encodeUnwindClaim(uint256 expectedRequestId, bytes32 expectedOrderHash) view returns (uint256)",
      ],
      signer,
    );
    const command = await adapter.encodeUnwindClaim(
      ethers.getUint(args.requestId),
      args.orderHash,
    );
    const tx = await arm.claimBaseAssetRedeem(mainnet.USDe, command);
    await logTxDetails(tx, "unwindUSDCEthenaWithdraw");
  },
});
