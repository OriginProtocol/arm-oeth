# Ethena assets on the USDC ARM

The sUSDe adapter withdraws USDe from Ethena's staking vault and returns it to the
USDC ARM. The USDe adapter redeems USDe into USDC through Ethena's RFQ service.
Both adapters report USDC from `asset()` for ARM registration and record gross
pending value in six-decimal USDC units. Register USDe as pegged and sUSDe as
unpegged so the ARM uses the vault exchange rate to value sUSDe.

## sUSDe withdrawals

1. The ARM operator calls `requestBaseAssetRedeem(SUSDE, shares)`. The adapter
   requires USDe to be registered so the ARM will value the returned asset.
   With zero cooldown, it redeems the shares straight to the ARM in the same
   transaction: nothing is pending, nothing is queued and there is nothing to
   claim. With a positive cooldown, it starts a native
   `cooldownShares` for all the shares using a dedicated clone so later requests
   cannot reset it. The pending value is the cooled-down USDe rounded down to a
   USDC atomic unit.
2. Once a whole FIFO prefix is ready, the operator calls
   `claimBaseAssetRedeem(SUSDE, shares)`. The adapter releases any native cooldowns
   and sends the USDe to the ARM. The ARM removes the original pending sUSDe value
   in the same transaction. The claim reports zero USDC received. Ethena disabling
   cooldowns also makes outstanding native cooldowns claimable.

An sUSDe claim can clear while every USDe RFQ is below the floor. The returned USDe
joins the ARM's inventory and can be sold or queued later through the regular USDe
request action. LP withdrawals still depend on the ARM's available USDC liquidity.

## USDe RFQ settlement

1. Request redemption through the ARM. The adapter caps each request at 10 million
   USDe and rounds down to nine significant digits for Ethena RFQs. For example,
   1,000.123459 USDe queues as 1,000.12345 USDe. The rest stays in the ARM.
2. Obtain an Ethena USDe → USDC RFQ for the request's entire amount. Use the USDe
   adapter proxy as both benefactor and beneficiary. Call `authorizeOrder` with the
   exact RFQ. The adapter validates the parties, token, amount and nonce.
   Each nonce must be nonzero, fit in 64 bits and remain unique within the adapter.
3. Submit that order with EIP-1271 and an empty signature only after authorization
   confirms. Ethena's relayer burns USDe and pays the USDC atomically. The
   authorization and signature check both require the live USDe cross-price floor,
   rounded up to the nearest USDC atomic unit. At a cross price of 0.999, 1 million
   USDe requires a net payout of at least 999,000 USDC. The adapter owner can
   discount this floor with `setFloorTolerance`, up to 20 bps and zero by
   default, to absorb Ethena's redeem fee without lowering the mark. At 1 bp,
   5 million USDe requires 4,994,500.50 USDC instead of 4,995,000. A settlement
   below the mark steps NAV down by that shortfall at the claim.
4. After execution, claim through the ARM. Claims cover a whole FIFO prefix and pay
   the sum of the quoted USDC amounts. A later cross-price increase can invalidate a
   quote that has yet to settle. Executed orders remain claimable.

Talos retries below-floor quotes. If an authorization expires, is rejected or falls
below a raised floor, revoke the exact current hash via `cancelOrder` before
authorizing a fresh order and nonce. A verified execution prevents cancellation.
USDC donations do not make an unexecuted request claimable.

For an unexecuted FIFO head, the owner or operator can manually run
`unwindUSDCEthenaWithdraw --network mainnet --request-id <id>`.
Use the current head ID. Unwind revokes any live authorization, returns USDe to
the ARM and removes the pending value in the same transaction.

## Cross-price review

The two marks start at 0.999. At the sUSDe claim, the ARM switches from marking a
pending sUSDe withdrawal to marking the returned USDe. Equal marks are neutral
apart from USDC rounding. Keep both marks equal and update them in a single
Safe batch. A higher USDe mark creates a predictable NAV gain that new LPs can
share in at existing LPs' expense. A lower USDe mark reduces NAV on claim.
The ARM rejects lowering either mark with `TooManyBaseAssets` once the asset's
exposure reaches 0.000001 USDC (`MIN_LIQUIDITY`).

The Origin multisig helper's Guard fails the review of a proposed cross-price
update if the final USDe and sUSDe marks differ. Athena checks the on-chain
pair once both markets are registered and alerts on any difference.
Matured claims remain available on-chain so a pricing mistake does not block
the sUSDe queue.

## Deployment and activation

Script 045 deploys adapter proxies owned by the USDC ARM owner, with Talos as
operator of the USDe adapter. The sUSDe adapter has no owner- or operator-gated
function. It checks that both Ethena markets are unregistered before proceeding.
The fork path rehearses the Safe registering USDe first and then sUSDe, both
with an initial cross price of 0.999 and zero swap limits. The existing legacy Ethena
ARM and its adapter have a separate migration and keep their existing queues.

Before opening swap limits, have Ethena whitelist the **USDe adapter proxy**,
confirm its RFQ fees and minimum order size, and test the EIP-1271 submission
flow. Configure the Talos action parameters and enable its schedules. The signer
must be the ARM and adapter operator or owner where required.

## Talos withdrawal actions

```sh
pnpm hardhat autoRequestUSDCWithdraw --network mainnet --bases all
pnpm hardhat settleUSDCEthenaWithdraw --network mainnet
```

The seeded request runs hourly and discovers registered bases. The task's manual
default remains `PYUSD,USDG`. Confirm any existing custom request schedule selects both Ethena bases. For sizing, the default minimum balance is 100
base tokens. Balances above 1,000 base tokens trigger a request regardless of
liquidity. Balances between those thresholds queue when available USDC is at most
100 USDC. USDe requests have their own 5,000 USDe minimum (`--usde-min-amount`),
because Ethena nets a fixed cost out of each redemption. USDe returned from sUSDe claims follows the same policy as all other
USDe in the ARM. The action simulates each request before sending.

The settlement action runs every ten minutes, discovers Ethena markets, and
processes them independently. It claims each ready sUSDe FIFO prefix through the
ARM without contacting Ethena's RFQ API. For USDe, it first claims already-executed
orders, then handles RFQs one FIFO head at a time. An asynchronous or below-floor
USDe head waits for the next run without stopping sUSDe. A below-floor head
smaller than 5,000 USDe (`--unwind-below`) is unwound to the ARM instead, and the
run moves on to the request behind it. The default limit is 20
sUSDe claims, 20 USDe settlement attempts, and 20 claims of already-executed USDe
requests per run.

The settlement action is the only one that claims Ethena requests. Authorized USDe
orders are recovered from on-chain events over the last 10,000 blocks and checked
against the current order hash. An authorization older than that window has
expired, so Talos revokes it and requests a fresh RFQ. The RFQ order TTL defaults
to 120 seconds and is capped at 900 seconds.

A valid pending API order is left alone. Talos resubmits a still-valid authorization
if the API has yet to receive it. An API timeout leaves the authorization for the
next run to reconcile. Only on-chain nonce consumption makes a USDe order
claimable. `ETHENA_API_URL` overrides the default RFQ endpoint when configured.

## Pricing

`setPricesUSDCUSDE` and `setPricesUSDCSUSDE` support the same opt-in
`--tranche true` utilisation ladder as the PYUSD/USDG pricing actions. Tranches
and buy caps use USDC units; sUSDe reference prices are normalized by its live
adapter exchange rate. Each asset has an independent configurable tranche over
the ARM's shared liquidity. See [Talos pricing parameters](ACTIONS.md) for
defaults, dry-run examples, and cap refresh behaviour. Pricing actions and
tranche mode must be enabled explicitly in the relevant schedules.

## Verification

Unit tests cover the sUSDe handoff during a below-floor USDe RFQ, cooldown changes,
FIFO claims, valuation, and RFQ settlement and recovery. Fork tests cover live
vault and minting contracts. The deployment smoke suite exercises both adapters
against the existing ARM and impersonates RFQ permissions on the fork for the
USDe adapter. Talos tests cover independent claims and failure recovery.

```sh
forge test --match-contract Unit_EthenaUSDCAssetAdapter_Test
forge test --match-contract Fork_EthenaUSDCAssetAdapter_Test
forge test --match-contract Fork_USDCEthenaARM_Smoke_Test
```

[Ethena mint/redeem API](https://docs.ethena.fi/api-documentation/overview)
