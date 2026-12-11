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

async function collectMorphoRewards({
  arm,
  tokens,
  market: marketOverride,
  signer,
}) {
  const armName = normalizeArmName(arm);
  let marketAddress;
  let marketAbi = "MorphoMarket";
  let args = [];
  let expectedArm;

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
    if (marketOverride === undefined) {
      marketAddress = await usdcArm.activeMarket();
      if (marketAddress === ZeroAddress) {
        throw new Error("The USDC ARM has no active lending market");
      }
    } else {
      const address = marketOverride.trim();
      marketAddress = isAddress(address) ? getAddress(address) : ZeroAddress;
      if (marketAddress === ZeroAddress) {
        throw new Error(`Invalid --market address: "${address}"`);
      }
    }

    // Validate both the active market and overrides for inactive wrappers.
    expectedArm = getAddress(await usdcArm.getAddress());
    marketAbi = [
      "function arm() view returns (address)",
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
    if (marketOverride !== undefined) {
      throw new Error("--market is only supported for the USDC ARM");
    }
    marketAddress = await parseDeployedAddress(
      legacyMarketDeployments[armName],
    );
  }

  const market = await ethers.getContractAt(marketAbi, marketAddress, signer);
  if (expectedArm !== undefined) {
    let marketArm;
    try {
      marketArm = getAddress(await market.arm());
    } catch (error) {
      throw new Error(
        `Could not read arm() on USDC market ${marketAddress}. Pass --market <wrapper-address> to select a USDC Morpho Blue wrapper.`,
        { cause: error },
      );
    }
    if (marketArm !== expectedArm) {
      throw new Error(
        `Market ${marketAddress} does not belong to the USDC ARM`,
      );
    }
  }
  log(`About to collect rewards from the Morpho market at ${marketAddress}.`);
  const tx = await market.collectRewards(...args);
  await logTxDetails(tx, "collectRewards");
}

module.exports = { claimMerklRewards, collectMorphoRewards };
