import { formatUnits, parseUnits } from "ethers";
import type { Signer, TransactionRequest } from "ethers";

const GAS_CAP_ENV = "NONCE_QUEUE_MAX_GAS_PRICE_GWEI_CHAIN_1";
const PRIORITY_CAP_ENV = "NONCE_QUEUE_MAX_PRIORITY_FEE_GWEI_CHAIN_1";

export class GasPriceLimitExceeded extends Error {}

export async function withMainnetGasPriceLimit(
  signer: Signer,
  maxGasPrice: number,
  run: (signer: Signer) => Promise<void>,
): Promise<void> {
  if (!Number.isSafeInteger(maxGasPrice) || maxGasPrice <= 0) {
    throw new Error("--max-gas-price must be a positive whole number in gwei");
  }

  const originalCap = process.env[GAS_CAP_ENV];
  const runnerCap = originalCap ? Number(originalCap) : 0;
  if (!Number.isSafeInteger(runnerCap) || runnerCap < 0) {
    throw new Error(
      `${GAS_CAP_ENV} must be a non-negative whole number in gwei`,
    );
  }

  const capGwei =
    runnerCap === 0 ? maxGasPrice : Math.min(maxGasPrice, runnerCap);
  const cap = parseUnits(String(capGwei), "gwei");
  const provider = signer.provider!;

  const cappedSigner = new Proxy(signer, {
    get(target, property) {
      if (property === "sendTransaction") {
        return async (tx: TransactionRequest) => {
          const [block, fees] = await Promise.all([
            provider.getBlock("latest"),
            provider.getFeeData(),
          ]);
          const baseFee = block?.baseFeePerGas;
          const quotedTip = fees.maxPriorityFeePerGas;
          if (baseFee == null || quotedTip == null) {
            throw new Error("Could not determine Ethereum EIP-1559 fees");
          }

          const priorityCapGwei = Number(process.env[PRIORITY_CAP_ENV]);
          const priorityCap =
            Number.isFinite(priorityCapGwei) && priorityCapGwei > 0
              ? BigInt(Math.max(1, Math.round(priorityCapGwei * 1e9)))
              : quotedTip;
          const tip = quotedTip < priorityCap ? quotedTip : priorityCap;
          const estimatedPrice = baseFee + tip;
          if (estimatedPrice > cap) {
            throw new GasPriceLimitExceeded(
              `Skipping transaction: estimated gas price ${formatUnits(
                estimatedPrice,
                "gwei",
              )} gwei exceeds the ${capGwei} gwei limit`,
            );
          }

          const maxFee = 2n * baseFee + tip;
          return target.sendTransaction({
            ...tx,
            maxFeePerGas: maxFee < cap ? maxFee : cap,
            maxPriorityFeePerGas: tip,
          });
        };
      }

      const value = Reflect.get(target, property);
      return typeof value === "function" ? value.bind(target) : value;
    },
  });

  // Talos runs each action in its own process. The nonce queue reads this
  // ceiling when preparing replacements as well as the initial submission.
  if (!process.env.DATABASE_URL) {
    await run(cappedSigner);
    return;
  }
  process.env[GAS_CAP_ENV] = String(capGwei);
  try {
    await run(cappedSigner);
  } finally {
    if (originalCap === undefined) delete process.env[GAS_CAP_ENV];
    else process.env[GAS_CAP_ENV] = originalCap;
  }
}
