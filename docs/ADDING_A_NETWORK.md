# Adding a network

How to add a new chain to this repo, using Base (chain 8453) as the example. Adding a network does not deploy an
ARM: it makes the repo able to deploy, test and automate one. What the first ARM needs is [at the end](#the-first-arm-on-the-network).

For how deployments work, see [script/deploy/ARCHITECTURE.md](../script/deploy/ARCHITECTURE.md).

## 1. Collect and verify the addresses

Start from `origin-dollar` (`contracts/utils/addresses.js`), which already runs on most chains. **Do not trust names or
comments: check every address on-chain.** On Base, a Safe commented as 2/8 turned out to be a 1-of-2.

```bash
# Multisigs: threshold and owners
cast call $SAFE "getThreshold()(uint256)" --rpc-url $BASE_URL
cast call $SAFE "getOwners()(address[])" --rpc-url $BASE_URL

# Timelock: delay, and who can propose and execute
cast call $TIMELOCK "getMinDelay()(uint256)" --rpc-url $BASE_URL
cast call $TIMELOCK "hasRole(bytes32,address)(bool)" $(cast keccak PROPOSER_ROLE) $SAFE --rpc-url $BASE_URL
cast call $TIMELOCK "hasRole(bytes32,address)(bool)" $(cast keccak EXECUTOR_ROLE) $SAFE --rpc-url $BASE_URL
```

Having the same address as on Ethereum proves nothing either. The Ethereum FeeSplitter, for example, has no code on Base.

Also measure the block time, which the CI needs. Compare the timestamps of two blocks 100,000 apart: Base produces about
5 blocks a second, not one every 2 seconds.

Then add the addresses to:

| File | What |
|------|------|
| `src/contracts/utils/Addresses.sol` | A library for the chain. Reuse the constant names of `Mainnet` when the role is the same |
| `src/js/utils/addresses.js` | The tokens and contracts used by the JS code |

## 2. Add the RPC endpoint

The variable is `<CHAIN>_URL`, and `FORK_BLOCK_NUMBER_<CHAIN>` pins fork tests to a block.

| File | What |
|------|------|
| `.env.example` | Both variables |
| `foundry.toml` | `[rpc_endpoints]` |
| `hardhat.config.js` | `networks`, with the `chainId` |
| `dockerfile-actions`, `docker-compose.yml` | The URL, for the Talos runner |

## 3. Extend the deployment framework

| File | What |
|------|------|
| `script/deploy/Base.s.sol` | `chainNames` (this file is the framework's base contract, not the Base chain) |
| `script/deploy/DeployManager.s.sol` | Chain ID to script folder, in `run()` |
| `script/deploy/<chain>/` | The folder, with an example script that has `skip = true` |
| `build/deployments-<chainId>.json` | `{"contracts": [], "executions": []}` |
| `Makefile` | `deploy-<chain>`, `NETWORK_URL_<chain>`, `test-fork-<chain>`, `test-smoke-<chain>` |

**Script names must be unique across all chains**, for example `000_ExampleBase` and not `000_Example`. When two files have
the same name, forge writes their artifacts to `out/<chain>/<name>.s.sol/`, but `DeployManager` reads
`out/<name>.s.sol/`: it fails to load the script, or loads a stale one.

## 4. Wire governance

`script/deploy/helpers/GovHelper.sol` picks the governance flow from the chain ID.

| Chain | Contract | Flow | ID stored in the deployment file |
|-------|----------|------|----------------------------------|
| Ethereum | Governor | propose → vote → queue → execute | Proposal ID |
| Base | TimelockController | schedule → wait 2 days → execute | Operation ID |

For another timelock chain, add the chain ID to `usesTimelock()`, and its timelock and proposer multisig to
`timelockConfig()`. A chain governed in another way needs its own flow. Unknown chains revert.

`script/automation/UpdateGovernanceMetadata.s.sol` fills in the ID and execution time after a proposal executes. For a new
timelock chain, set the RPC variable it passes to `find_timelock_execution_timestamp.sh`. That script reads historical
state, so the RPC must be an archive node.

## 5. Tests and CI

| File | What |
|------|------|
| `test/fork/<chain>/` | Check the addresses from step 1, and execute a proposal through `GovHelper` on the real timelock |
| `test/smoke/<chain>/` | An abstract test that overrides `_createFork()`, and a test that runs `DeployManager` |
| `.github/actions/fork-test/action.yml` | The chain's variables, and the number of blocks in a day |
| `.github/workflows/main.yml` | A matrix entry for fork and smoke tests. Exclude the new folder from the mainnet entries |
| `.github/workflows/nightly.yml` | The RPC secret |
| `.github/workflows/update-deployments.yml` | A step for the chain |

Add the `<CHAIN>_URL` secret to the GitHub repository **before merging**, or the new jobs fail.

## 6. Off-chain code

| File | What |
|------|------|
| `src/js/tasks/lib/action.ts` | `CHAIN_NAMES` |
| `src/js/utils/addressParser.js` | `ADDRESS_LIBRARIES`: chain ID to library in `Addresses.sol` |

Existing actions list the chains they support (`chains: [1]`). Leave them alone until an ARM needs them on the new chain.

## 7. Verify

```bash
make                                  # format and build
make test                             # every chain, including the new one
make simulate NETWORK=base            # dry run on the new chain
make simulate                         # mainnet still works
make update-deployments NETWORK=base  # reads governance, changes nothing yet
```

Update this file, `AGENTS.md`, `.claude/CLAUDE.md`, `README.md` and `script/deploy/` docs.

## The first ARM on the network

Adding the network leaves these for the first ARM:

- **Hardcoded addresses.** `MorphoMarket.sol` has the Ethereum MORPHO token as a constant, so `collectRewards()` reverts
  on other chains. Search `src/contracts` for address constants before reusing a contract.
- **Fees.** The FeeSplitter only exists on Ethereum, and `collectFees()` is a plain transfer: with the FeeSplitter address
  as fee collector on another chain, the fees are lost. See below for Base.
- **Automation.** Write or extend the actions in `src/js/tasks/actions/`, add their schedules to
  `migrations/seed_schedules.sql` and document them in `docs/ACTIONS.md`. The runner needs `<CHAIN>_URL`, and the Talos
  relayer needs gas on the chain.
- **Gas price limits.** `maxGasPrice` in `src/js/tasks/lib/action.ts` only knows Ethereum's limits.
- **Swap quotes.** Check that the 1inch and Kyber helpers support the chain and its tokens.

### ARM fees on Base

Set the fee collector to `Base.BUYBACK_OPERATOR`. That Safe hosts `BaseFeeBridgeModule` from `origin-dollar`, which bridges
fees over CCIP to the Ethereum FeeSplitter.

> **Required first:** the deployed module only bridges WETH that it redeemed from superOETHb. ARM fees arrive as WETH and
> would stay in the Safe. The module must be updated in `origin-dollar` to bridge that WETH too.

This works for an ARM with WETH as its liquidity asset. Any other fee asset needs its own route.
