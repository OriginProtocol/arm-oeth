const {
  formatUnits,
  getAddress,
  Interface,
  isAddress,
  ZeroAddress,
} = require("ethers");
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
};
// ARMs with direct Morpho Blue wrappers (MorphoBlueMarket): collectRewards(address[]) on a wrapper of that ARM.
const morphoBlueArms = ["USDC", "WETH"];
const morphoBlueMarketAbi = [
  "function arm() view returns (address)",
  "function marketId() view returns (bytes32)",
  "function harvester() view returns (address)",
  "function collectRewards(address[] tokens) returns (uint256[] amounts)",
  // Only the USDC wrappers deployed in 046 restrict collectRewards to the harvester.
  "error OnlyHarvester()",
];
const onlyHarvesterSelector = "0xbc4583db";

function isOnlyHarvesterRevert(error) {
  if (error?.revert?.name === "OnlyHarvester") return true;
  return (
    typeof error?.data === "string" &&
    error.data.toLowerCase().startsWith(onlyHarvesterSelector)
  );
}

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

  if (morphoBlueArms.includes(armName)) {
    if (!tokens?.trim()) {
      throw new Error(`--tokens is required for the ${armName} ARM`);
    }
    const rewardTokens = tokens.split(",").map((address) => {
      const token = address.trim();
      const normalized = isAddress(token) ? getAddress(token) : ZeroAddress;
      if (normalized === ZeroAddress) {
        throw new Error(`Invalid reward token address: "${token}"`);
      }
      return normalized;
    });

    const armContract = await resolveArmContract(armName);
    if (marketOverride === undefined) {
      marketAddress = await armContract.activeMarket();
      if (marketAddress === ZeroAddress) {
        throw new Error(`The ${armName} ARM has no active lending market`);
      }
    } else {
      const address = marketOverride.trim();
      marketAddress = isAddress(address) ? getAddress(address) : ZeroAddress;
      if (marketAddress === ZeroAddress) {
        throw new Error(`Invalid --market address: "${address}"`);
      }
    }

    // Validate both the active market and overrides for inactive wrappers.
    expectedArm = getAddress(await armContract.getAddress());
    marketAbi = morphoBlueMarketAbi;
    args = [rewardTokens];
  } else {
    if (!Object.hasOwn(legacyMarketDeployments, armName)) {
      throw new Error(`Unsupported ARM for collectRewards: "${arm}"`);
    }
    if (tokens !== undefined) {
      throw new Error("--tokens is only supported for the USDC and WETH ARMs");
    }
    if (marketOverride !== undefined) {
      throw new Error("--market is only supported for the USDC and WETH ARMs");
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
        `Could not read arm() on ${armName} market ${marketAddress}. Pass --market <wrapper-address> to select a ${armName} Morpho Blue wrapper.`,
        { cause: error },
      );
    }
    if (marketArm !== expectedArm) {
      throw new Error(
        `Market ${marketAddress} does not belong to the ${armName} ARM`,
      );
    }
    // A MetaMorpho wrapper also has arm(), but its collectRewards() takes no arguments.
    try {
      await market.marketId();
    } catch (error) {
      throw new Error(
        `Market ${marketAddress} is not a ${armName} Morpho Blue wrapper. Pass --market <wrapper-address> to select one.`,
        { cause: error },
      );
    }
    // The 046 USDC wrappers only accept the harvester, a Safe, as caller. Don't send a
    // transaction that would revert: give the calldata to submit from the harvester instead.
    try {
      await market.collectRewards.staticCall(...args);
    } catch (error) {
      if (!isOnlyHarvesterRevert(error)) throw error;
      const harvester = getAddress(await market.harvester());
      const data = new Interface(morphoBlueMarketAbi).encodeFunctionData(
        "collectRewards",
        args,
      );
      throw new Error(
        `Only the harvester ${harvester} can collect rewards from ${armName} market ${marketAddress}. ` +
          `No transaction was sent. Submit this transaction from the harvester Safe:\n` +
          `  to:    ${marketAddress}\n` +
          `  value: 0\n` +
          `  data:  ${data}`,
        { cause: error },
      );
    }
  }
  log(`About to collect rewards from the Morpho market at ${marketAddress}.`);
  const tx = await market.collectRewards(...args);
  await logTxDetails(tx, "collectRewards");
}

module.exports = { claimMerklRewards, collectMorphoRewards };
