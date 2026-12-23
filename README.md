# Automated Redemption Manager (ARM)

Origin Protocol's Automated Redemption Manager (ARM) contracts provide dual-priced swapping and ERC-4626-like liquidity provision with async withdrawals:

1. [Lido ARM](https://docs.originprotocol.com/automated-redemption-manager-arm/steth-arm) — stETH / WETH (Ethereum)
2. [Ethena ARM](https://docs.originprotocol.com/automated-redemption-manager-arm/susde-arm) — sUSDe / USDe (Ethereum)
3. USDC ARM — PYUSD and USDG / USDC (Ethereum). The [Ethena adapters](docs/ETHENA_USDC_ADAPTERS.md) support USDe redemptions into USDC and sUSDe withdrawals into USDe, including zero-day withdrawals. Activation requires deployment and Ethena whitelisting.
4. WETH ARM — stETH, wstETH, eETH, and weETH / WETH (Ethereum)

Deployed addresses: [ARM Registry](https://docs.originprotocol.com/registry/contracts/arm-registry) and [`build/deployments-1.json`](./build/deployments-1.json).

## Interfaces

- **Swaps**: Uniswap V2 Router–compatible `swapExactTokensForTokens`, `swapTokensForExactTokens`, and `getReserves` (`getReserves()` for single-asset ARMs; `getReserves(address reserveBaseAsset)` for multi-asset ARMs) in [`src/contracts/AbstractARM.sol`](./src/contracts/AbstractARM.sol) and [`src/contracts/MultiAssetARM.sol`](./src/contracts/MultiAssetARM.sol).
- **Liquidity Provision**: ERC-4626-like `deposit`, `previewDeposit`, `requestRedeem`, `claimRedeem` (10-minute async claim delay), `previewRedeem`, `convertToShares`, `convertToAssets`, `totalAssets`, and `asset` (no `mint` or `withdraw`).

## Lending Platforms

The ARM LP token can be used as collateral on lending platforms to borrow other assets. It **must not** be enabled as a borrowable asset because donating assets directly to the ARM increases assets per share, which can push borrowers' LTV above liquidation thresholds.

## Development

```bash
make install          # Foundry + Soldeer + pnpm
cp .env.example .env  # set MAINNET_URL as needed
make                  # forge fmt && forge build (Solar)
make check-repo       # static repo, deploy, Solidity & doc checks
make test             # all tests except fuzzers
make test-unit        # unit tests
make test-fork        # fork tests
make test-smoke       # deployment smoke tests
make test-invariants  # invariant suites
make gas              # gas report
```

## Deployment & Verification

See [`script/deploy/README.md`](./script/deploy/README.md) for the full deployment workflow (`cast wallet import deployerKey --interactive`, `make simulate`, `make deploy-mainnet`, `make deploy-testnet`) and post-deployment runbooks.

Manual verification fallback:
```bash
forge verify-contract <ADDRESS> <CONTRACT> --constructor-args $(cast abi-encode ...)
```

Tenderly sync (requires `TENDERLY_ACCESS_TOKEN`):
```bash
pnpm hardhat tenderlySync --network mainnet
pnpm hardhat tenderlyUpload --network mainnet --name ETH_ARM
```

## Automated Actions (Talos)

The `src/js/tasks/actions/*.ts` files are Hardhat tasks that handle operational jobs (allocations, fee collection, withdrawal requests, pricing, etc.). In production they're driven by a container that imports [`@oplabs/talos-client`](https://github.com/oplabs/talos):

- **`runner.ts`** at repo root calls `runContainer({ product: "arm-oeth", workdir: "/app" })`. The library reads enabled schedules from the shared Talos Postgres, fires them via croner, and spawns each schedule's command as `pnpm hardhat <name> --network <chain>`.
- **`migrations/seed_schedules.sql`** is a one-time seed of the `schedules` table mirroring the old `cron/cron-jobs.ts`.
- **`src/js/tasks/lib/action.ts`** wraps the Hardhat signer with `wrapSignerWithNonceQueueV6` from the library when `DATABASE_URL` is set, routing `signer.sendTransaction` through Postgres row-locked nonce coordination.

Every scheduled action — its cadence and purpose — is catalogued in [`docs/ACTIONS.md`](docs/ACTIONS.md).

`@oplabs/talos-client` is an optional peer dependency and is not installed by normal `pnpm install`. The runner image installs it from GitHub Packages; for a local image build, pass a classic PAT with `read:packages` via BuildKit secret:

```bash
TALOS_PACKAGE_TOKEN="<PAT>" docker compose build actions
```

### Running actions locally

The `setPrices*` actions are registered in the Talos runner image (use "Run now" in Talos for manual pricing runs). Other actions run directly as Hardhat tasks (see `pnpm hardhat <task> --help`):

```bash
pnpm hardhat allocateLido --network mainnet
pnpm hardhat healthcheck
```

To test admin tasks against a local Anvil fork before running on mainnet:
```bash
anvil --fork-url="$MAINNET_URL"
IMPERSONATE=0x39878253374355DBcc15C86458F084fb6f2d6DE7 DEBUG=origin* pnpm hardhat requestWithdraw --amount 300 --network local
```

**No Postgres required.** The nonce queue is gated by `process.env.DATABASE_URL`: when unset, the action uses a raw ethers signer with default provider nonce handling. `unset DATABASE_URL` returns to the unwrapped path. Signer selection (`DEPLOYER_PRIVATE_KEY` → KMS via `KMS_RELAYER_ID` → `IMPERSONATE` → Hardhat first signer) lives in `src/js/utils/signers.ts`.
