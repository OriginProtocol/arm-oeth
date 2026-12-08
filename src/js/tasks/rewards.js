const { formatUnits, getAddress, isAddress, ZeroAddress } = require("ethers");
const {
  parseDeployedAddress,
  resolveArmContract,
} = require("../utils/addressParser");
const { normalizeArmName } = require("../utils/armNames");
const { getMerklRewards } = require("../utils/merkl");

const { logTxDetails } = require("../utils/txLogger");

const log = require("../utils/logger")("task:rewards");
const legacyMarketDeployments = {
  Lido: "MORPHO_MARKET_MEVCAPITAL",
  EtherFi: "MORPHO_MARKET_ETHERFI",
};

async function claimMerklRewards(marketVaultAddress, signer) {
  const result = await getMerklRewards({
    userAddress: marketVaultAddress,
    chainId: 1,
  });

  log(
    `${formatUnits(result.amount, 18)} ${result.token} rewards available to claim.`,
  );

  const marketVault = await ethers.getContractAt(
    "Abstract4626MarketWrapper",
    marketVaultAddress,
    signer,
  );

  const tx = await marketVault.merkleClaim(
    result.token,
    result.amount,
    result.proofs,
  );
  await logTxDetails(tx, "merkleClaim");
}

async function collectMorphoRewards({ arm, tokens, signer }) {
  const armName = normalizeArmName(arm);
  let marketAddress;
  let marketAbi = "MorphoMarket";
  let args = [];

  if (armName === "USDC") {
    if (!tokens?.trim()) {
      throw new Error("--tokens is required for the USDC ARM");
    }
    const rewardTokens = tokens.split(",").map((address) => {
      const token = address.trim();
      const normalized = isAddress(token) ? getAddress(token) : ZeroAddress;
      if (normalized === ZeroAddress) {
        throw new Error(`Invalid reward token address: "${token}"`);
      }
      return normalized;
    });

    const usdcArm = await resolveArmContract(armName);
    marketAddress = await usdcArm.activeMarket();
    if (marketAddress === ZeroAddress) {
      throw new Error("The USDC ARM has no active lending market");
    }
    marketAbi = [
      "function collectRewards(address[] tokens) returns (uint256[] amounts)",
    ];
    args = [rewardTokens];
  } else {
    if (!Object.hasOwn(legacyMarketDeployments, armName)) {
      throw new Error(`Unsupported ARM for collectRewards: "${arm}"`);
    }
    if (tokens !== undefined) {
      throw new Error("--tokens is only supported for the USDC ARM");
    }
    marketAddress = await parseDeployedAddress(
      legacyMarketDeployments[armName],
    );
  }

  const market = await ethers.getContractAt(marketAbi, marketAddress, signer);
  log(`About to collect rewards from the Morpho market at ${marketAddress}.`);
  const tx = await market.collectRewards(...args);
  await logTxDetails(tx, "collectRewards");
}

module.exports = { claimMerklRewards, collectMorphoRewards };
