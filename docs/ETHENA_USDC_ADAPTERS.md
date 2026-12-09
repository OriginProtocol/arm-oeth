# Ethena assets on the USDC ARM

`USDeAssetAdapter` and `SUSDeAssetAdapter` implement `IAssetAdapter` for the USDC
`MultiAssetARM`. Both return USDC from `asset()`. USDe and sUSDe have 18 decimals;
USDC has 6. Register USDe with `peggedToLiquidityAsset=true` and sUSDe with
`peggedToLiquidityAsset=false`, so sUSDe valuation uses its current exchange rate.

## Redemption flow

1. The ARM operator calls `requestBaseAssetRedeem(base, shares)`. USDe is pulled
   into its adapter. For sUSDe, the adapter reads `cooldownDuration()` on every
   request. At zero it calls ERC4626 `withdraw` for the rounded USDe amount,
   burning only the required shares from the ARM. At a positive duration it
   creates a clone of its shared `EthenaUnstaker` implementation and starts a
   native cooldown. Each clone has its own cooldown in Ethena, so subsequent
   requests cannot extend earlier cooldowns.
2. For a native cooldown, the adapter operator calls `claimUnstake(requestId)`
   when it matures or immediately if Ethena turns cooldowns off by setting the
   duration to zero. This moves the underlying USDe into the adapter. Zero-day
   requests skip this step.
3. Obtain a USDC/USDe redemption RFQ for the request's **entire** `usdeAmount`,
   using the adapter proxy as both benefactor and beneficiary. The operator calls
   `authorizeOrder(requestId, order)` with the exact RFQ order. The adapter checks
   the asset, addresses, amount, expiry, nonce and minimum USDC output. Nonces
   must be non-zero, fit in 64 bits and never be reused within an adapter.
4. After the authorization transaction confirms, POST that exact order to Ethena's
   `/order?signature=0x&signature_type=EIP1271` endpoint. The on-chain signature
   struct uses signature type `1` and empty signature bytes. The adapter's
   EIP-1271 callback approves only the authorized order hash, computed by the
   production minting contract. Ethena's privileged relayer burns the USDe and
   transfers the quoted USDC atomically.
5. When `orderExecuted(requestId)` is true, the ARM operator calls
   `claimBaseAssetRedeem(base, shares)`. Claims must match one or more **whole**
   requests at the front of that adapter's FIFO queue. The adapter transfers the
   sum of their quoted USDC outputs, leaving other requests' funds untouched.

A zero-day sUSDe withdrawal removes the staking delay. USDC settlement still
requires an RFQ and execution by Ethena's relayer. The ARM LP claim delay is
independent of this protocol redemption flow.

Each adapter stores `expectedRedeemFeeBps` and `expectedRedeemGasUSDC`. The
owner or operator can update both atomically with
`setExpectedRedeemCosts(feeBps, gasUSDC)`. For example, `5` means 5 bps (0.05%)
and `700_000` means 0.70 USDC of fixed gas costs per request. The gas estimate
is capped at 10 USDC per request. The proportional estimate can equal
`maxRedeemFeeBps` only when the fixed gas estimate is zero. A positive gas
estimate requires the proportional estimate to be below the maximum.

The existing `requestRedeem(shares)` interface calculates and freezes net USDC:

```solidity
assetsExpected = usdeAmount * (10_000 - expectedRedeemFeeBps) / (10_000 * 1e12)
    - expectedRedeemGasUSDC;
```

Each request is capped at **10 million underlying USDe**. For sUSDe, the
adapter converts the cap to shares at the current exchange rate. Excess
USDe or sUSDe stays in the ARM for later requests. The cap limits the size
of a single RFQ. Available Ethena capacity can still be lower.

The adapters round the RFQ amount down to nine significant digits to match
Ethena's live RFQ amounts. For example, 1,000.123459 USDe is queued as
1,000.12345 USDe. A USDe request transfers and queues only the rounded amount,
leaving the remainder in the ARM. A zero-cooldown sUSDe request withdraws
exactly the rounded USDe amount and leaves the unused sUSDe shares in the ARM.
With a native cooldown, the adapter cools down the capped share amount, queues
the rounded USDe amount, and returns the USDe remainder to the ARM at
`claimUnstake`.
Gas is deducted once per request. Requests revert atomically if estimated
proceeds are zero or below the minimum output accepted at authorization.
Updating the estimates affects only new requests.

The ARM's existing request interface records this net amount in its pending
assets, recognizing estimated costs immediately. On claim, it removes the frozen
estimate and receives actual USDC; any difference increases or reduces
`totalAssets()`. Settlement alone does not update the estimate, so a changed RFQ
can still leave NAV temporarily inaccurate until ARM claim.
`maxRedeemFeeBps` bounds the total RFQ discount, including quoted gas costs:
`10 = 0.1%`, `100 = 1%`. The owner can tune it up to 100. Output checks round down
to USDC atomic units. Requests worth less than one atomic unit are rejected.
With the deployment estimates, 1,000 USDe meets the limit: 1 USDC of gas
is 10 bps. A later RFQ can still fall below the authorization minimum if actual
costs exceed the estimates.

If an RFQ expires or is rejected, call `cancelOrder(requestId, expectedOrderHash)` before authorizing
its replacement with a fresh nonce and RFQ ID. Cancellation revokes the old
EIP-1271 hash. The supplied hash must match the request's current authorization
at transaction execution, so a delayed cancellation cannot revoke a replacement
order. An executed order cannot be cancelled, and unexpected failures
from the minting contract's nonce reader propagate instead of being treated as
successful settlement. Donated USDC cannot make an unexecuted order claimable.

If the FIFO head remains unquotable, the ARM operator or owner can manually run
`unwindUSDCEthenaWithdraw --network mainnet --base USDE --request-id <id> --order-hash <hash>`.
Use the adapter's `nextPendingIndex()` and the order hash in `requests(id)`, or
the zero hash if there is no authorization. The adapter checks both values,
revokes any unexecuted authorization, returns the request's USDe only to the
ARM, and advances the queue. The task encodes the expected request ID and order
hash for the existing ARM claim entry point. The adapter reports the original
pending valuation and zero USDC received, and the ARM clears that valuation in
the same transaction. For sUSDe, a pending cooldown must be claimable and can be
released during the unwind. USDe must be registered on the ARM for the returned
balance to be valued. Executed orders remain claimable through normal settlement.

## Deployment and activation

`045_DeployUSDCEthenaAdaptersScript` deploys new adapter proxies with unwind
support bound to the existing USDC ARM. Their owner is
the current USDC ARM owner, and their operator is Talos. It initializes a
10 bps maximum RFQ discount, a 0 bps expected
proportional fee and a fixed 1 USDC gas estimate per request. These are tunable
estimates and limits, not a statement of Ethena's actual fees. Its `_fork()`
path rehearses the owner's `addBaseAsset` transactions, with parity cross prices
and both swap limits at zero. On mainnet the ARM owner submits the registration
transactions before activation.

Before opening swap limits:

- Have Ethena whitelist **each new adapter proxy** as a benefactor. Whitelisting
  the old Ethena ARM or its adapter does not whitelist these new addresses.
- Confirm the RFQ fees and minimum order sizes for these addresses, test the
  EIP-1271 API flow, and set appropriate buy discounts and fee limits.
- Configure the USDC request, Ethena settlement and USDC claim actions described
  below. Their signer must be an operator or owner of the ARM and the adapters.

The legacy Ethena ARM and its adapter are not upgraded by this deployment.
Draining its positions, stopping its schedules, disabling its swaps and moving
liquidity into the USDC ARM are separate operational migration steps. New
requests and orders are isolated from the legacy adapter's storage and queue.

## Talos withdrawal actions

The USDC request and claim actions default to the Paxos bases `PYUSD,USDG`.
Select `--bases USDE,SUSDE` for Ethena or use `--bases all` to discover all
supported bases registered on-chain. The settlement action defaults to
discovering registered Ethena bases. A failed on-chain discovery read stops
the action and reports the error. If discovery succeeds but finds unsupported
bases, the action processes supported bases first, then fails with the list of
bases it skipped. Settlement ignores registered Paxos bases during discovery.

Run these as separate recurring Talos actions, in this order:

```sh
pnpm hardhat autoRequestUSDCWithdraw --network mainnet --bases USDE,SUSDE
pnpm hardhat settleUSDCEthenaWithdraw --network mainnet
pnpm hardhat autoClaimUSDCWithdraw --network mainnet --bases USDE,SUSDE
```

- **Request:** checks inventory and liquidity thresholds, then calls the existing
  `requestBaseAssetRedeem(base, shares)`. The adapter calculates net expected USDC
  from its configured fee and gas estimates. The task simulates the request
  before sending and skips automatically sized requests rejected by those checks.
  `--min-amount` (default 100) and `--threshold-amount`
  (default 1000) are in base-token units; USDe/sUSDe amounts have 18 decimals and
  available USDC liquidity has 6. sUSDe selects its current cooldown mode on-chain.
- **Settlement:** releases eligible sUSDe cooldowns, gets a USDC/USDe RFQ for each
  whole request, validates its addresses, exact amount and fee bound, confirms
  `authorizeOrder`, then submits that exact order with EIP-1271 to Ethena's API.
  `--max-requests` defaults to 20 settlement attempts per adapter per run.
  Already-executed requests awaiting a claim do not count toward the limit.
  `--order-ttl` defaults to 120 seconds and cannot exceed 900 seconds.
- **Claim:** sums only whole executed requests in the contiguous FIFO prefix,
  then claims their shares through the ARM. For Ethena, `--min-amount` (default
  100) is the quoted USDC proceeds, including RFQ fees. `--max-requests` defaults
  to 20 per adapter. A later executed request cannot bypass an unsettled head.

Settlement runs reconstruct authorized orders from the adapter's event and
queued request, including authorizations made through a Safe or batch call.
They verify the reconstructed hash against the active authorization. For older
events, direct authorizations can still be recovered from transaction calldata.
Settlement runs leave pending API orders alone, resubmit an unexpired order not found by the API,
and revoke expired/rejected/reverted orders before obtaining a fresh RFQ and
nonce. API timeouts or unexpected failures leave the authorization for the next
run to reconcile. Only on-chain nonce consumption makes an order claimable.
If settlement fails for one request, the action logs its base and request ID
and continues through the rest of the batch and the other selected bases. It
exits with an error after the run if any request or base failed.
Recovery searches the last 10,000 blocks in chunks; increase `--lookback-blocks`
if an authorization predates that window. `ETHENA_API_URL` can override the
default `https://public.api.ethena.fi` endpoint.

The action tests use a simulated API and do not submit live orders. Production
activation still requires each adapter's Ethena whitelisting and validation of
the API flow with Ethena.

## Pricing

`setPricesUSDCUSDE` and `setPricesUSDCSUSDE` support the same opt-in
`--tranche true` utilisation ladder as the PYUSD/USDG pricing actions. Tranches
and buy caps use USDC units; sUSDe reference prices are normalized by its live
adapter exchange rate. Each asset has an independent configurable tranche over
the ARM's shared liquidity. See [Talos pricing parameters](ACTIONS.md) for
defaults, dry-run examples, and cap refresh behaviour. Pricing actions and
tranche mode must be enabled explicitly in the relevant schedules.

## Verification

The unit suite uses a real USDC `MultiAssetARM` with both adapters, including
1,000-run randomized USDe accounting coverage. It exercises both cooldown modes,
mode changes, isolated native cooldowns, FIFO and batch claims, fixed request
valuations, fixed gas deductions across request sizes, configuration changes,
positive and negative claim reconciliation, requests too small to cover costs,
RFQ fee losses, authorization validation, cancellation, replay and nonce-alias
rejection, and access control.

The fork suite pins mainnet block `26,531,928` and executes against the deployed
USDe, sUSDe and Ethena mint/redeem contracts. It impersonates the Ethena admin to
whitelist the new test adapters and assign a test relayer, and tests USDe,
zero-day sUSDe, and native-cooldown sUSDe settlement. It does not call the live
API or submit live orders.

The USDC Ethena smoke suite runs the full deployment manager on a mainnet fork
and resolves the adapter proxies produced by script 045. It can run before
mainnet deployment. It checks proxy implementations, ownership/operator,
immutables, allowances, base registration and initial zero swap limits; swaps
in both directions after local activation; and full USDe, zero-day sUSDe, and
one-day native-cooldown sUSDe redemption into USDC, including RFQ fee losses and
queue cleanup. Ethena whitelisting and relayer permissions are impersonated only
inside the local settlement tests. No live deployments or orders are submitted.
The existing Paxos smoke suite continues to cover PYUSD/USDG.

```sh
forge test --match-contract Unit_EthenaUSDCAssetAdapter_Test
forge test --match-contract Fork_EthenaUSDCAssetAdapter_Test
FORK_BLOCK_NUMBER_MAINNET=26531928 forge test --match-contract Fork_USDCEthenaARM_Smoke_Test
```

Omit `FORK_BLOCK_NUMBER_MAINNET` to rehearse against the latest mainnet state.

Protocol references: [Ethena mint/redeem API](https://docs.ethena.fi/api-documentation/overview),
[production mint/redeem ABI](https://gist.github.com/mcevoyinit/0660818e968a6a46603e06fa80b20d40),
and [verified production contract](https://eth.blockscout.com/address/0xe3490297a08d6fC8Da46Edb7B6142E4F461b62D3?tab=contract).
