const ARM_NAME_ALIASES = {
  lido: "Lido",
  ethena: "Ethena",
  oeth: "Oeth",
  origin: "Origin",
  eth: "WETH",
  weth: "WETH",
  usdc: "USDC",
};

// The standalone EtherFi ARM is retired and has no compiled artifact.
const RETIRED_ETHERFI_NAMES = ["etherfi", "ether_fi", "ether-fi"];

const ARM_DEPLOY_NAMES = {
  Oeth: "OETH_ARM",
  USDC: "USDC_ARM",
  WETH: "WETH_ARM",
};

const ARM_CONTRACT_NAMES = {
  Oeth: "OriginARM",
  USDC: "MultiAssetARM",
  WETH: "MultiAssetARM",
};

const normalizeArmName = (arm) => {
  if (!arm) return arm;
  const armName = arm.toString();
  const normalized = armName.replace(/\s+/g, "").toLowerCase();
  if (normalized === "usd") {
    throw new Error('Unsupported ARM "usd" (use usdc)');
  }
  if (RETIRED_ETHERFI_NAMES.includes(normalized)) {
    throw new Error(
      `Unsupported ARM "${armName}" (the standalone EtherFi ARM is retired; use weth for eETH and weETH)`,
    );
  }
  return ARM_NAME_ALIASES[normalized] ?? armName;
};

const deployNameForArm = (arm) => {
  const armName = normalizeArmName(arm);
  return ARM_DEPLOY_NAMES[armName] ?? `${armName.toUpperCase()}_ARM`;
};

const contractNameForArm = (arm) => {
  const armName = normalizeArmName(arm);
  return ARM_CONTRACT_NAMES[armName] ?? `${armName}ARM`;
};

module.exports = {
  contractNameForArm,
  deployNameForArm,
  normalizeArmName,
};
