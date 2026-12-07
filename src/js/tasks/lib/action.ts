import type { Signer } from "ethers";
import { subtask, task } from "hardhat/config";
import type { ConfigurableTaskDefinition } from "hardhat/types";

import { describeRevert } from "../../utils/revert";
import { getSigner as defaultGetSigner } from "../../utils/signers";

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
  params?: (t: ConfigurableTaskDefinition) => void;
  run: (ctx: ActionContext) => Promise<void>;
}

export interface ActionDeps {
  getSigner?: () => Promise<Signer>;
}

const CHAIN_NAMES: Record<number, string> = {
  1: "mainnet",
  146: "sonic",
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

export function createActionHandler(
  config: ActionConfig,
  deps: ActionDeps = {},
) {
  const { name, chains, run } = config;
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

      await run({ signer, chainId, networkName, log, args: taskArgs });
      log.info(`Completed in ${((Date.now() - startTime) / 1000).toFixed(1)}s`);
    } catch (err: any) {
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
  if (config.params) {
    config.params(definition);
  }
  definition.setAction(handler);

  task(config.name).setAction(async (_, __, runSuper) => {
    return runSuper();
  });
}
