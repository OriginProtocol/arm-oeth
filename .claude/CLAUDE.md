# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Automated Redemption Manager (ARM) by Origin Protocol. Solidity smart contracts that manage swapping and liquidity provision for LST/LRT pairs using a dual-pricing AMM model with async withdrawals.

**ARM Contracts:**
- **LidoARM** - stETH/WETH on Ethereum
- **EthenaARM** - sUSDe/USDe on Ethereum
- **OriginARM** - OETH/WETH on Ethereum (the OS/wS ARM on Sonic is retired)

**Networks:** Ethereum mainnet and Base. Base has no ARM yet. To add a network, follow `docs/ADDING_A_NETWORK.md`.

## Build & Test Commands

```bash
make install          # foundryup + soldeer + pnpm
make                  # forge fmt && forge build (Solar)
make test             # All tests except Fuzzer, with --fail-fast -vvv
make test-c-TestName  # Run specific test contract
make test-f-funcName  # Run specific test function
make test-unit        # Unit tests only (test/unit/**)
make test-fork        # Fork tests only (test/fork/**)
make test-smoke       # Smoke tests only (test/smoke/**)
make test-invariants  # All invariant/fuzz tests (Lido, Origin, Ethena)
make gas              # Gas report
make coverage         # LCOV coverage report
```

Linting: `forge fmt --check` (Solidity), `pnpm lint` (JS), `pnpm prettier:check` (JS)

### Compilers: Solar for build/test, solc for deployments

- Build and test with **Solar** (`solar:0.3.1`, ~1s full build vs ~12s for solc). The `make` targets above already do it.
  By hand, add `--use solar:0.3.1` to every forge command: `forge build --use solar:0.3.1`, `forge test --use solar:0.3.1 ...`.
- Deploy and simulate with **solc 0.8.36** only (the `foundry.toml` default): `make deploy-mainnet`, `make simulate`, etc.
  They wipe `out/` and `cache/`, rebuild with solc and check every artifact before running the script.
- Exceptions that stay on solc 0.8.36:
  - Medusa (EthenaARM, nightly CI only): crytic-compile under Solar is untested. The Foundry EthenaARM invariants
    (`make test-invariant-ethena` and their CI step) run on Solar.
  - The nightly CI run (`.github/workflows/nightly.yml`) tests everything with solc, as a safety net for tests that
    pass wrongly under Solar.
- CI reads the Foundry, Solar and solc versions from the `Makefile` (`FOUNDRY`, `SOLAR`, `SOLC`): bump them there
  and nowhere else.
- On pull requests, CI runs the fork and smoke tests of each chain on a block pinned for about a day
  (`FORK_BLOCK_NUMBER_MAINNET`, `FORK_BLOCK_NUMBER_BASE`), with the RPC responses cached, and runs them again on the latest block if they
  fail there. The nightly run always forks the latest block.
- Smoke tests run with isolation off (`FOUNDRY_ISOLATE=false`, set by `make test-smoke`, `make test` and CI): on
  forge 1.10.1 and later, the deployment of script 046 runs out of gas under isolate mode. This is independent of the
  compiler. `make coverage`, `make gas`, `make snapshot` and `pnpm test` skip the smoke tests.
- `out/` and `cache/` are shared by both compilers and forge reuses whatever is there. Before a hand-typed
  `forge script` (with or without `--broadcast`), run `forge clean` and pass `--use 0.8.36`, or Solar bytecode is deployed.
- Never set `FOUNDRY_SOLC` or `DAPP_SOLC` in `.env` or the shell: they override `--use`.
- Gas reports and `.gas-snapshot` numbers under Solar are not the gas of the deployed (solc) bytecode.
- In tests, read the current block with `vm.getBlockTimestamp()` / `vm.getBlockNumber()` around `vm.warp`/`vm.roll`,
  not `block.timestamp` / `block.number`. Solar treats them as constant within a function and may reuse a value read
  earlier (even in an earlier branch): `vm.warp(block.timestamp + 100)` twice can move time only once, and a
  `block.timestamp` saved before a warp can read the post-warp value.
  Exception: the handlers in `test/invariants/EthenaARM` are shared with Medusa, which has no `vm.getBlockTimestamp`.
  There, read the time with `clock.time()` (`helpers/Clock.sol`, an external call), never `block.timestamp`.

## Environment Setup

Copy `.env.example` to `.env` and set `MAINNET_URL` (Ethereum RPC) and `BASE_URL` (Base RPC). Fork tests require these RPC endpoints.

## Architecture

### Contract Hierarchy

`AbstractARM.sol` is the core (~1000 LOC). It implements:
- Uniswap V2 Router compatible swap interface
- ERC-4626-like LP interface (deposit/requestRedeem/claimRedeem with async 10-min claim delay)
- Dual pricing: `traderate0` (buy), `traderate1` (sell), `crossPrice` (anchor). All scaled to 1e36
- Withdrawal queue with FIFO processing
- Performance fee collection
- Lending market allocation (deposit excess liquidity, withdraw on demand)

Concrete implementations (`LidoARM.sol`, `EthenaARM.sol`, `OriginARM.sol`) implement protocol-specific withdrawal and claim logic.

### Supporting Contracts

- **CapManager.sol** - Manages capital limits (total assets cap and per-LP caps)
- **EthenaUnstaker.sol** - Helper allowing multiple parallel sUSDe cooldowns for EthenaARM
- **ZapperARM.sol / ZapperLidoARM.sol** - Convenience wrappers for depositing native ETH
- **PendleOriginARMSY.sol** (`src/contracts/pendle/`) - Pendle SY adapter for ARM integration
- **Interfaces.sol** - Shared interface definitions
- **Addresses.sol** (`src/contracts/utils/`) - On-chain address registry

### Market Adapters (`src/contracts/markets/`)

`Abstract4626MarketWrapper.sol` wraps ERC-4626 lending markets (Morpho) so the ARM can deposit idle liquidity. Concrete: `MorphoMarket.sol`.

### Proxy Pattern

All ARMs are deployed behind `Proxy.sol` (EIP-1967) for upgradeability.

### Access Control

`Ownable.sol` provides base ownership with EIP-1967 storage slot for proxy admin. `OwnableOperable.sol` extends it with an operator role. Owner can set prices, manage markets, upgrade. Operator can execute operational tasks (request/claim withdrawals).

### Off-Chain Automation (`src/js/`)

- **`src/js/tasks/actions/`** - Talos scheduled actions.
- **`src/js/tasks/`** - Hardhat tasks for admin and operational jobs.
- **`src/js/utils/`** - Shared utilities (1Inch/Kyber integration, address parsing, pricing helpers).

**Scheduled actions (Talos):** the runner's cron/manual actions live in `src/js/tasks/actions/*.ts`, are scheduled in `migrations/seed_schedules.sql`, and are catalogued in `docs/ACTIONS.md`. When you add, remove, or change the behaviour of a scheduled action, update `docs/ACTIONS.md` in the same change.

## Deployment

Deployment scripts are in `script/deploy/` organized by chain (`mainnet/`, `base/`). Script names must be unique across chains. Governance goes through the Governor on Ethereum and the timelock on Base (`GovHelper.sol`). Numbered scripts (e.g. `038_DeployWETHARMScript.s.sol`) are auto-discovered and ordered by `DeployManager.s.sol`. See `script/deploy/ARCHITECTURE.md` for the full deployment framework documentation.

```bash
make deploy-mainnet          # Mainnet with verification
make deploy-base             # Base with verification
make simulate                # Dry run mainnet (default)
make simulate NETWORK=base   # Dry run Base
```

## Key Conventions

- Solidity `^0.8.23`, optimizer enabled (200 runs)
- Prices are always scaled to 1e36 (`PRICE_SCALE`)
- Fee scale is 10,000 = 100% (`FEE_SCALE`)
- `token0` = swap input (bought by ARM), `token1` = swap output (sold by ARM)
- `baseAsset` = the asset being redeemed (e.g., stETH), `liquidityAsset` = the LP/quote asset (e.g., WETH)
- Test base class: `test/Base.sol` with standard accounts (alice, bob, charlie) and shared setup
- Dependencies managed by Soldeer (configured in `foundry.toml [dependencies]` section, not npm) for Solidity libs
- Prefer flat structure with early returns over deeply nested if/else blocks

### Solidity Formatting and NatSpec

- Keep consecutive `require` statements together. Leave one blank line after the last check when another statement follows in the same block.
- Leave one blank line before an `emit` or `return` when it follows another statement in the same block.
- Add NatSpec to functions of every visibility, constructors, and public state variables. Document each named parameter with `@param` and describe returned values with `@return`.
- Give concrete unit examples for scaled or non-obvious values. For example, `500 = 5% fee`, `0.1e18 = 10% buffer`, and `1e6 = 1 USDC`.
