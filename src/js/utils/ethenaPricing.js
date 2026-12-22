const { parseUnits } = require("ethers");
const { resolveARMTranche } = require("./armTranchePricing");

const MIN_ETHENA_AGGREGATOR_AMOUNT = parseUnits("1000", 18); // 1,000 USDe

// Keep the existing Ethena API and its 18-decimal USDe/sUSDe defaults.
const resolveEthenaTranche = ({
  armName = "Ethena",
  base = "SUSDE",
  ...options
}) =>
  resolveARMTranche({
    ...options,
    armName,
    base,
    liquidityDecimals: 18,
    baseDecimals: 18,
    minQuoteAmount: options.minQuoteAmount ?? MIN_ETHENA_AGGREGATOR_AMOUNT,
  });

module.exports = { MIN_ETHENA_AGGREGATOR_AMOUNT, resolveEthenaTranche };
