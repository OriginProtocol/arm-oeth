import { ethers } from "ethers";
import { types } from "hardhat/config";

import { action } from "../lib/action";
import { mainnet } from "../../utils/addresses";
import { ADAPTER_ABI } from "../../utils/ethenaUSDC";
import { logTxDetails } from "../../utils/txLogger";
const multiAssetARMAbi = require("../../../abis/MultiAssetARM.json");

action({
  name: "unwindUSDCEthenaWithdraw",
  description:
    "Return USDe from an unexecuted Ethena FIFO head to the USDC ARM",
  chains: [1],
  params: (t) =>
    t
      .addParam(
        "base",
        "Ethena base on the USDC ARM: USDE or SUSDE",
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
    const base = args.base.toUpperCase();
    if (base !== "USDE" && base !== "SUSDE")
      throw new Error("--base must be USDE or SUSDE");
    if (!ethers.isHexString(args.orderHash, 32))
      throw new Error("--order-hash must be a 32-byte hash");

    const baseAddress = base === "USDE" ? mainnet.USDe : mainnet.sUSDe;
    const arm = new ethers.Contract(mainnet.usdcARM, multiAssetARMAbi, signer);
    const { adapter: adapterAddress } = await arm.baseAssetConfigs(baseAddress);
    if (adapterAddress === ethers.ZeroAddress)
      throw new Error(`${base} is not registered on the USDC ARM`);
    const adapter = new ethers.Contract(adapterAddress, ADAPTER_ABI, signer);
    const command = await adapter.encodeUnwindClaim(
      ethers.getUint(args.requestId),
      args.orderHash,
    );
    const tx = await arm.claimBaseAssetRedeem(baseAddress, command);
    await logTxDetails(tx, "unwindUSDCEthenaWithdraw");
  },
});
