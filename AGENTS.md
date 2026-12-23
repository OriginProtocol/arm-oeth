# AGENTS.md

Guidance for coding agents working in `originprotocol/arm-oeth`. (`CLAUDE.md` symlinks here.)

## Commands

- Build / format: `make` (`forge fmt && forge build` using Solar)
- Static repo checks: `make check-repo` (deploy script naming/proxy-init, `DeploymentTypes.sol` alphabetical order, `deployments-*.json` schema, Solidity hygiene & custom-error selectors, doc links)
- Tests: `make test`, `make test-unit`, `make test-fork`, `make test-smoke`, `make test-invariants`
- Deploy / simulate: `make simulate`, `make deploy-mainnet` (requires `MAINNET_URL` in `.env`)
- JS lint: `pnpm lint && pnpm prettier:check`
- Dependencies: Soldeer (`foundry.toml`) for Solidity, `pnpm` (never `yarn`) for JS.

## Compilers: Solar for build/test, solc for deployments

- Build and test with **Solar** (`solar:0.3.1`). The `make` targets above already pass it; by hand add `--use solar:0.3.1`.
- Deploy and simulate with **solc 0.8.36** only (`make deploy-mainnet`, `make simulate`). They wipe `out/` and `cache/` and rebuild with solc. Before a hand-typed `forge script`, run `forge clean` and pass `--use 0.8.36` or Solar bytecode is deployed.
- Never set `FOUNDRY_SOLC` or `DAPP_SOLC` in `.env` or the shell: they override `--use`.
- CI reads `FOUNDRY`, `SOLAR`, and `SOLC` from the `Makefile`: bump versions there and nowhere else.
- Smoke tests run with `FOUNDRY_ISOLATE=false` (set by `make test-smoke`, `make test`, and CI) because script `046` runs out of gas under isolate mode on Forge 1.10.1 and later. `make coverage`, `make gas`, `make snapshot`, and `pnpm test` skip smoke tests.
- Gas reports and `.gas-snapshot` under Solar do not match deployed solc bytecode; Medusa and `.github/workflows/nightly.yml` stay on solc 0.8.36.
- **Solar test gotcha**: around `vm.warp` / `vm.roll`, read `vm.getBlockTimestamp()` / `vm.getBlockNumber()`, not `block.timestamp` / `block.number` (Solar may treat them as constant within a function). Exception: `test/invariants/EthenaARM` handlers shared with Medusa use `clock.time()` (`helpers/Clock.sol`).

## Conventions

- **Scheduled actions (Talos)**: cron/manual actions live in `src/js/tasks/actions/*.ts`, are scheduled in `migrations/seed_schedules.sql`, and are catalogued in `docs/ACTIONS.md`. Update `docs/ACTIONS.md` in the same change when adding, removing, or changing a scheduled action.
- Prefer flat structure with early returns over deeply nested `if/else` blocks.
- Custom errors under `src/contracts` must include their canonical 4-byte ABI selector comment (`error SomeError(); // 0x12345678`, using ABI types like `uint8` for enums) — enforced by `make check-repo`.

### Solidity Formatting and NatSpec

- Keep consecutive `require` statements together. Leave one blank line after the last check when another statement follows in the same block.
- Leave one blank line before an `emit` or `return` when it follows another statement in the same block.
- Add NatSpec to functions of every visibility, constructors, and public state variables. Document each named parameter with `@param` and describe returned values with `@return`.
- Give concrete unit examples for scaled or non-obvious values. For example, `500 = 5% fee`, `0.1e18 = 10% buffer`, and `1e6 = 1 USDC`.
