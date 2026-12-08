const { getArmBaseSymbols, normalizeBaseSymbol } = require("../utils/arm");
const { runForBases } = require("../utils/priceActionUtils");
const {
  requestPaxosWithdrawals,
  claimPaxosWithdrawals,
} = require("./paxosQueue");
const {
  requestEthenaUSDCWithdrawals,
  claimEthenaUSDCWithdrawals,
} = require("./ethenaUSDCQueue");

const ethenaBases = ["USDE", "SUSDE"];
const paxosBases = ["PYUSD", "USDG"];
const supportedBases = [...paxosBases, ...ethenaBases];
const DEFAULT_USDC_WITHDRAW_BASES = paxosBases.join(",");

const usdcWithdrawalProtocol = (symbol) => {
  const base = normalizeBaseSymbol(symbol);
  if (!supportedBases.includes(base))
    throw new Error(`Unsupported USDC withdrawal base ${base}`);
  return ethenaBases.includes(base) ? "ethena" : "paxos";
};

const usdcWithdrawBases = async ({
  arm,
  ethenaOnly = false,
  bases = ethenaOnly ? "all" : DEFAULT_USDC_WITHDRAW_BASES,
}) => {
  const allowed = ethenaOnly ? ethenaBases : supportedBases;
  if (bases === "all") {
    const symbols = [
      ...new Set(
        await getArmBaseSymbols({
          arm,
          armName: "USDC",
          allowLegacyFallback: false,
        }),
      ),
    ];
    return {
      bases: symbols.filter((base) => allowed.includes(base)),
      skippedBases: symbols.filter((base) => !supportedBases.includes(base)),
    };
  }

  const explicit = [
    ...new Set(
      String(bases)
        .split(",")
        .map((base) => normalizeBaseSymbol(base.trim())),
    ),
  ];
  for (const base of explicit) {
    if (!allowed.includes(base))
      throw new Error(
        `Unsupported ${ethenaOnly ? "Ethena " : ""}USDC withdrawal base ${base}`,
      );
  }
  return { bases: explicit, skippedBases: [] };
};

const runUSDCWithdrawalForBases = async ({
  bases,
  ethenaOnly = false,
  ...runOptions
}) => {
  const selection = await usdcWithdrawBases({
    arm: runOptions.options.arm,
    bases,
    ethenaOnly,
  });
  return runForBases({ ...runOptions, ...selection });
};

const route = (options, paxos, ethena) => {
  const base = normalizeBaseSymbol(options.base);
  return (usdcWithdrawalProtocol(base) === "ethena" ? ethena : paxos)({
    ...options,
    base,
  });
};

const requestUSDCWithdrawals = (options) =>
  route(options, requestPaxosWithdrawals, requestEthenaUSDCWithdrawals);
const claimUSDCWithdrawals = (options) =>
  route(options, claimPaxosWithdrawals, claimEthenaUSDCWithdrawals);

module.exports = {
  DEFAULT_USDC_WITHDRAW_BASES,
  usdcWithdrawBases,
  runUSDCWithdrawalForBases,
  requestUSDCWithdrawals,
  claimUSDCWithdrawals,
  usdcWithdrawalProtocol,
};
