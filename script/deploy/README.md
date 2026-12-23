# Deployment Framework

Foundry deployment orchestrator for Ethereum Mainnet (`chainId = 1`). See [`DeployManager.s.sol`](./DeployManager.s.sol), [`helpers/DeploymentTypes.sol`](./helpers/DeploymentTypes.sol), and [`mainnet/000_Example.s.sol`](./mainnet/000_Example.s.sol) for implementation details and the full script template.

## Prerequisites

1. `make install` (Foundry, Soldeer, `pnpm`) and `cp .env.example .env`.
2. Set `MAINNET_URL`, `DEPLOYER_ADDRESS`, and `ETHERSCAN_API_KEY` as needed.
3. Import the encrypted deployer key once: `cast wallet import deployerKey --interactive` (key name must be `deployerKey`).

## Adding a Deployment Script

1. Copy [`mainnet/000_Example.s.sol`](./mainnet/000_Example.s.sol) into `script/deploy/mainnet/`.
2. Match all three identifiers (enforced by `make check-repo`):
   - File: `NNN_DescriptiveName.s.sol`
   - Contract: `$NNN_DescriptiveName`
   - Base constructor arg: `AbstractDeployScript("NNN_DescriptiveName")`
3. Implement `_execute()` (record contracts with `_recordDeployment`, and call `.initialize(...)` on any newly deployed `Proxy`), optional `_buildGovernanceProposal()`, and `_fork()` (must be idempotent for scripts with `proposalId == 1, tsGovernance == 0`).
4. Keep JSON-decoded structs in `DeploymentTypes.sol` (`Execution`, `Contract`, `Root`) alphabetically ordered by field name (enforced by `make check-repo`).

## Verify, Simulate, and Deploy

```bash
make check-repo       # validate script naming, proxy init, JSON schema, and struct order
make test-smoke       # replay all scripts + simulate governance on fork
make simulate         # mainnet dry-run using solc (writes build/deployments-fork-*.json)
make deploy-mainnet   # broadcast + verify on mainnet using solc
```

## After Deployment

Commit the updated `build/deployments-1.json`. If the script created a governance proposal, submit the printed `propose()` calldata. `.github/workflows/update-deployments.yml` runs `make update-deployments` daily (or run it manually) to populate `proposalId` and `tsGovernance`.

### Fast pause roles (deployment 044)

`044_UpgradeARMsPauseRolesScript` deploys new WETH and USDC ARM implementations.
Submit the generated governance proposal to upgrade the Timelock-owned WETH ARM.
The 5/8 multisig separately calls `USDC_ARM.upgradeToAndCall(USDC_ARM_IMPL, data)`,
using `USDC_ARM_IMPL` from `build/deployments-1.json` and
`data = abi.encodeCall(AbstractARM.setPauseRoles, (MULTISIG_2_OF_8, MULTISIG_5_OF_8))`.
This sets the roles atomically with each upgrade. Verify both ARMs report the 2/8 as
`guardian` and the 5/8 as `adminMultisig`, and confirm the USDC Safe transaction before
considering the deployment complete. Ethena ARM is no longer supported and is excluded from
implementation deployment and upgrades. Lido and EtherFi are also outside this upgrade's scope.

### Direct Morpho Blue markets (deployment 046)

`046_DeployUSDCMorphoBlueMarketsScript` deploys nine proxies, each with its own implementation
and immutable Morpho market parameters. Broadcasting deploys the wrappers; registering them is
a separate 5/8 multisig action. The deployment's `_fork()` simulates this registration for testing.

After deployment, the 5/8 multisig calls `USDC_ARM.addMarkets(address[])` with these nine proxy
addresses from `build/deployments-1.json` (use the entries without the `_IMPL` suffix):

- `USDC_ARM_MORPHO_BLUE_OETH`
- `USDC_ARM_MORPHO_BLUE_WBTC`
- `USDC_ARM_MORPHO_BLUE_CBBTC_64D65C9A`
- `USDC_ARM_MORPHO_BLUE_MF_ONE`
- `USDC_ARM_MORPHO_BLUE_WSTETH`
- `USDC_ARM_MORPHO_BLUE_WETH`
- `USDC_ARM_MORPHO_BLUE_WFALCONX`
- `USDC_ARM_MORPHO_BLUE_PST`
- `USDC_ARM_MORPHO_BLUE_PRIME`

The mF-ONE/USDC and wFalconX/USDC markets use 91.5% LLTV (`0.915e18 = 91.5%`);
the other seven use 86% (`0.86e18 = 86%`). The partner market IDs are:

| Collateral | Morpho market ID |
| --- | --- |
| mF-ONE | `0xef2c308b5abecf5c8750a1aa82b47c558005feb7a03f4f8e1ad682d71ac8d0ba` |
| wFalconX | `0x2a0b893471c785a1f0fda00df7fca578b703eef7ae7186d2429c2824b5212467` |
| PST | `0x002278ea242ec722813b4fe3c8eeaa07dbc331c731cc0b4248a1bf0771f933ea` |
| PRIME | `0x755f954513d5f24aaf3d0cdc5e913a28383f8ea8ff85be9ffffa7371fb64d` |

Verify `supportedMarkets(proxy)` for all nine. Registration leaves `activeMarket` unchanged;
the operator can then call `setActiveMarket(proxy)` to select a market and allocate liquidity.
Once registration is confirmed on-chain, set this script's `tsGovernance` to `1` in the deployment
file so subsequent fork runs can skip its manual-action simulation.

### Direct Morpho Blue markets for the WETH ARM (deployment 048)

`048_DeployWETHMorphoBlueMarketsScript` deploys three proxies, each with its own implementation
and immutable Morpho market parameters, for the Morpho Blue markets the WETH ARM's MetaMorpho
vault (`MORPHO_WETH_VAULT`) supplies to. The proxies are owned by the Timelock, like the WETH ARM.
Broadcasting deploys the wrappers and prints a governance proposal. `WETH_ARM.addMarkets(address[])`
is owner-only and the WETH ARM is Timelock-owned, so registration goes through that proposal rather
than a Safe transaction. Fork runs simulate the proposal through the whole Governor lifecycle.

The proposal has a single action, `WETH_ARM.addMarkets(address[])`, with these three proxy
addresses from `build/deployments-1.json` (the entries without the `_IMPL` suffix):

| Deployment name | Collateral | LLTV | Morpho market ID |
| --- | --- | --- | --- |
| `WETH_ARM_MORPHO_BLUE_WSTETH_965` | wstETH | 96.5% (`0.965e18`) | `0xb8fc70e82bc5bb53e773626fcc6a23f7eefa036918d7ef216ecfb1950a94a85e` |
| `WETH_ARM_MORPHO_BLUE_WSTETH_945` | wstETH | 94.5% (`0.945e18`) | `0xd0e50cdac92fe2172043f5e0c36532c6369d24947e40968f34a5e8819ca9ec5d` |
| `WETH_ARM_MORPHO_BLUE_WEETH_945` | weETH | 94.5% (`0.945e18`) | `0x37e7484d642d90f14451f1910ba4b7b8e4c3ccdd0ec28f8b2bdb35479e472ba7` |

All three lend WETH and use the Adaptive Curve IRM. The wrappers' harvester is the 2/8 multisig,
like the existing WETH ARM MetaMorpho wrapper, and their Merkle distributor is `MERKLE_DISTRIBUTOR`.

`collectRewards(address[])` only accepts the harvester as caller, so for these wrappers the 2/8 submits
it. When the signer is not the harvester, `collectRewards --arm WETH` (or `--arm USDC`) sends nothing
and prints the transaction to submit from the harvester Safe.

Submit the proposal exactly as printed. Until `make update-deployments` records its execution, fork
runs replay it by proposal ID and stop once it is executed on-chain. If different calldata or a
different description were submitted, the replay would create a new proposal and revert with
`MarketAlreadySupported` once the markets are registered.

After execution, verify `supportedMarkets(proxy)` for all three. Registration leaves `activeMarket`
unchanged; the operator can then call `setActiveMarket(proxy)` to move the ARM's liquidity to one of
these markets. This redeems the whole position in the previous market first, so it reverts if that
market lacks liquidity. Before switching, check the `lending market liquidity shortfall` printed by
`npx hardhat snap --arm WETH` (`max(0, position value - maxWithdraw(arm))`) is zero, and simulate
`setActiveMarket(proxy)` from the operator account to confirm the full redemption and the allocation
succeed.
