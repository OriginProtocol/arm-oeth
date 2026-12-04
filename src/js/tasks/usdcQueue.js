const { getArmBaseSymbols, normalizeBaseSymbol } = require("../utils/arm");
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
  const discovered = bases === "all";
  const symbols = discovered
    ? await getArmBaseSymbols({
        arm,
        armName: "USDC",
        allowLegacyFallback: false,
      })
    : String(bases)
        .split(",")
        .map((base) => base.trim());
  const allowed = ethenaOnly ? ethenaBases : supportedBases;
  return [...new Set(symbols.map(normalizeBaseSymbol))].filter((base) => {
    if (allowed.includes(base)) return true;
    if (discovered && ethenaOnly) return false;
    throw new Error(
      `Unsupported ${ethenaOnly ? "Ethena " : ""}USDC withdrawal base ${base}`,
    );
  });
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
  requestUSDCWithdrawals,
  claimUSDCWithdrawals,
  usdcWithdrawalProtocol,
};
