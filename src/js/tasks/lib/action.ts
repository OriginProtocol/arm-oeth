import type { Signer } from "ethers";
import { subtask, task, types } from "hardhat/config";
import type { ConfigurableTaskDefinition } from "hardhat/types";

import { describeRevert } from "../../utils/revert";
import { getSigner as defaultGetSigner } from "../../utils/signers";
import {
  GasPriceLimitExceeded,
  withMainnetGasPriceLimit,
} from "./mainnetGasPrice";

export interface Logger {
  info(msg: unknown, ...rest: unknown[]): void;
  warn(msg: unknown, ...rest: unknown[]): void;
  error(msg: unknown, ...rest: unknown[]): void;
}

export interface ActionContext {
  signer: Signer;
  chainId: number;
  networkName: string;
  log: Logger;
  args: Record<string, any>;
}

export interface ActionConfig {
  name: string;
  description: string;
  talosOnly?: boolean;
  chains?: number[];
  maxGasPrice?: number | { gwei: number; arm: string };
  params?: (t: ConfigurableTaskDefinition) => void;
  run: (ctx: ActionContext) => Promise<void>;
}

export interface ActionDeps {
  getSigner?: () => Promise<Signer>;
}

const CHAIN_NAMES: Record<number, string> = {
  1: "mainnet",
  146: "sonic",
  8453: "base",
  17000: "holesky",
};

function makeLog(name: string): Logger {
  const prefix = `[${name}]`;
  return {
    info: (msg, ...rest) => console.log(prefix, msg, ...rest),
    warn: (msg, ...rest) => console.warn(prefix, msg, ...rest),
    error: (msg, ...rest) => console.error(prefix, msg, ...rest),
  };
}

function resolveMaxGasPrice(
  limit: ActionConfig["maxGasPrice"],
  args: Record<string, any>,
): number | undefined {
  if (limit === undefined) return;
  if (args.maxGasPrice !== undefined) return args.maxGasPrice;
  if (typeof limit === "number") return limit;
  const { arm } = args;
  if (
    typeof arm === "string" &&
    arm.toLowerCase() === limit.arm.toLowerCase()
  ) {
    return limit.gwei;
  }
}

export function createActionHandler(
  config: ActionConfig,
  deps: ActionDeps = {},
) {
  const { name, chains, maxGasPrice, run } = config;
  const getSigner = deps.getSigner ?? defaultGetSigner;

  return async (taskArgs: Record<string, any>) => {
    const log = makeLog(name);
    const startTime = Date.now();
    let chainId: number | undefined;
    let networkName: string | undefined;

    try {
      // Signer already wraps sendTransaction with the nonce queue when
      // DATABASE_URL is set — see utils/signers.ts. Helper modules that
      // call getSigner() directly get the same wrapped signer.
      const signer = await getSigner();
      const network = await signer.provider!.getNetwork();
      chainId = Number(network.chainId);
      networkName = CHAIN_NAMES[chainId] ?? `unknown-${chainId}`;

      log.info(`Running on ${networkName} (${chainId})`);

      if (chains && !chains.includes(chainId)) {
        const valid = chains
          .map((id) => `${CHAIN_NAMES[id] ?? id} (${id})`)
          .join(", ");
        throw new Error(
          `${name} only supports ${valid}, not ${networkName} (${chainId})`,
        );
      }

      const context = { signer, chainId, networkName, log, args: taskArgs };
      const gasPrice = resolveMaxGasPrice(maxGasPrice, taskArgs);
      if (gasPrice === undefined) {
        await run(context);
      } else {
        await withMainnetGasPriceLimit(signer, gasPrice, (cappedSigner) =>
          run({ ...context, signer: cappedSigner }),
        );
      }
      log.info(`Completed in ${((Date.now() - startTime) / 1000).toFixed(1)}s`);
    } catch (err: any) {
      if (err instanceof GasPriceLimitExceeded) {
        log.info(err.message);
        return;
      }
      log.error(`${err?.name ?? "Error"}: ${err?.message ?? String(err)}`);
      const revert = describeRevert(err);
      if (revert) log.error(`Contract revert: ${revert}`);
      if (err?.stack) log.error(err.stack);
      throw err;
    }
  };
}

export function action(config: ActionConfig) {
  if (config.talosOnly && process.env.TALOS_RUNNER !== "true") return;

  const handler = createActionHandler(config);

  const definition = subtask(config.name, config.description);
  const limit = config.maxGasPrice;
  if (limit !== undefined) {
    const description = "Maximum Ethereum gas price in whole gwei.";
    definition.addOptionalParam(
      "maxGasPrice",
      typeof limit === "number"
        ? description
        : `${description} Defaults to ${limit.gwei} for ${limit.arm}.`,
      typeof limit === "number" ? limit : undefined,
      types.int,
    );
  }
  if (config.params) {
    config.params(definition);
  }
  definition.setAction(handler);

  task(config.name).setAction(async (_, __, runSuper) => {
    return runSuper();
  });
}
