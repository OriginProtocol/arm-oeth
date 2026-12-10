# Talos scheduled actions

Hardhat tasks the Talos runner (`runner.ts` → `@oplabs/talos-client`) runs on a cron
schedule, or on demand via the "Run now" button in the Talos admin UI. Each
action is defined in [`src/js/tasks/actions/<name>.ts`](../src/js/tasks/actions);
the canonical schedule — cron, enabled state, and per-row operational notes —
lives in [`migrations/seed_schedules.sql`](../migrations/seed_schedules.sql). See
[Automated Actions (Talos)](../README.md#automated-actions-talos) for how the
runner works.

> **Keep in sync** (see [`CLAUDE.md`](../CLAUDE.md)): update this file whenever a
> scheduled action is added, removed, or its behaviour changes.

Cron times are UTC. Enable state is managed in the database, not here.

The mainnet `setPrices*` actions use `--amount` as an explicit override for the
DEX swap amount when fetching the reference price quote. This is separate from `--buy-amount` and
`--sell-amount`, which set the buy-side liquidity-asset and sell-side base-asset
liquidity remaining on the Ethena, USDC, and WETH ARMs. If omitted, each limit is
set to the maximum `uint128` value. Liquidity amounts are token-denominated:
`1` is one liquidity or base token, with the appropriate token decimals applied
by the action.
When `--amount` is omitted, the DEX quote amount is the smaller of the
withdrawable ARM/market reserves and the corresponding price liquidity limit.
Non-tranche USDC pricing rounds that amount down to the precision both tokens
support and uses `--min-quote-amount` (default `1000` tokens) if the result is
smaller. Both sides use the same quote size. The floor applies only to reference
quotes. An explicit `--amount` is used unchanged in non-tranche mode.

`--buy-price` and `--sell-price` bypass DEX-derived pricing and set an exact
pair. Both must be supplied together; `--amount` is not used in this mode.

`setPricesEthena --tranche true` enables tranche pricing on the Ethena ARM:
the buy-side liquidity limit and the aggregator quote size are one tranche of
the available liquidity (`--tranche-pct` of `getReserves`, rounded to
`--tranche-step`, at least `--tranche-min`, or the whole liquidity below it),
and the maximum buy price follows a utilisation ladder. Utilisation is
`1 - available liquidity / (total assets - outstanding LP withdrawal requests)`:
both sides are net of `reservedWithdrawLiquidity`, so a redeem request alone
does not move the ladder. `--ladder` lists the minimum discount
below NAV in basis points at each utilisation level (`50:2.5,70:3.5,85:5` =
2.5 bps below 50% deployed, 3.5 bps at 70%, 5 bps from 85%), linearly
interpolated and quantised to `--ladder-step`. The aggregator quote can only
widen the discount beyond the ladder; `--max-buy-price` stays as an absolute
guard and must be looser than the ladder floor or the ladder is inert.
`--buy-amount` and `--amount` are ignored in this mode. The buy limit alone only
triggers a transaction once `--cap-tolerance` of the tranche has been consumed
or the tranche shrank; an uncapped sell limit decremented by swaps is left
alone. `--dryrun true` logs the targets without sending the transaction.
The schedule runs every 2 minutes: there is no on-chain watcher yet, so the
cron is what reopens a consumed tranche and moves the ladder after a burst of
fills (39% of the historical volume lands within 10 minutes of the previous
fill, 22% within 2). The cadence does not drive the number of transactions;
the price tolerance, the ladder quantisation and `--cap-tolerance` do.

The same opt-in mode is available on `setPricesUSDCPYUSD`, `setPricesUSDCUSDG`,
`setPricesUSDCUSDE`, and `setPricesUSDCSUSDE`. Existing schedules keep their
non-tranche behaviour until `--tranche true` is supplied. Defaults match Ethena:
35% of available liquidity per asset, a 25,000 USDC rounding step and minimum,
the ladder `50:2.5,70:3.5,85:5`, 0.25 bps discount notches, and a 25% cap refresh
tolerance. Each asset's settings can be overridden independently.

```sh
pnpm hardhat setPricesUSDCUSDE --network mainnet --tranche true --dryrun true
pnpm hardhat setPricesUSDCSUSDE --network mainnet --tranche true --tranche-pct 25 --ladder '50:2.5,70:3.5,85:5' --dryrun true
```

USDC tranche sizes, rounding steps, minimums, and buy limits are in USDC units
(6 decimals). DEX buy quotes use that USDC amount directly; sell quotes use its
adapter conversion into base-token units (6 decimals for PYUSD/USDG; 18 for
USDe/sUSDe). Each direction retains its token's full atomic precision, so a
fractional sUSDe amount is never parsed as 6-decimal USDC. The minimum quote
value is 1,000 USDC even when less liquidity is available. A low-liquidity tranche
still limits buys to the available liquidity. sUSDe DEX prices are normalized
by its adapter exchange rate: an ARM price of `1` means its USDC NAV, rather
than 1 USDC per raw sUSDe share. The other three bases use pegged prices.

All four actions use the same ARM-wide utilisation and shared available USDC,
but set independent per-asset buy caps. Their advertised caps can sum above
available liquidity; they do not reserve liquidity. Schedule-specific tranche
percentages can be used to tune exposure to each asset. Tranche mode overrides
explicit buy-cap and quote amounts, while an explicit buy/sell price pair still
bypasses DEX and ladder pricing. Automatic tranche pricing rejects a run if the
effective buy ceiling (the lower of the ladder price and `--max-buy-price`) is
below `--min-buy-price`. Ladder discounts do not automatically include Ethena
RFQ fees. Chain reads for each pricing run use one pinned block.

`setPricesWETH` uses the Lido pricing profile and 1Inch for `STETH,WSTETH`, and
the EtherFi pricing profile and Kyber for `EETH,WEETH`. It processes all four
bases unless `--bases` is supplied. Explicit price, liquidity, aggregator,
range, tolerance, and quote-amount flags apply to every selected base.

Every `allocate*` action accepts an optional `--threshold` in the ARM's
liquidity asset and defaults to: Lido `100 WETH`, EtherFi `20 WETH`, Ethena
`30,000 USDe`, USDC `15,000 USDC`, WETH `100 WETH`, OETH `100 WETH`. The threshold skips small liquidity
deltas; the ARM contract determines the actual amount allocated.

The allocation actions also accept an optional `--max-gas-price` in gwei. It
defaults to `5` for Lido, EtherFi, Ethena, USDC, and WETH, and `500` for OETH.

Fee collection: the `collect*Fees` actions call `collectFees()`, which pays the ARM's `feeCollector`. For the Lido, WETH, Ethena and USDC ARMs that is the Origin FeeSplitter (`0xbbE5…0464`), which `feeSplitterDistribute` forwards to the OGN buyback. The EtherFi ARM still pays the old buyback Safe.

## Lido ARM — mainnet

| Action                    | Cron                    | Description                            |
| ------------------------- | ----------------------- | -------------------------------------- |
| `autoRequestLidoWithdraw` | `29,58 12-23,0-8 * * *` | Request Lido withdrawals from Lido ARM |
| `autoClaimLidoWithdraw`   | `32 0,12 * * *`         | Claim Lido withdrawals from Lido ARM   |
| `collectLidoFees`         | `30 12 * * *`           | Collect fees from Lido ARM             |
| `allocateLido`            | `38,08 * * * *`         | Allocate liquidity for Lido ARM        |
| `setPricesLido`           | `*/30 * * * *`          | Set prices for Lido ARM                |

## EtherFi ARM — mainnet

| Action                     | Cron           | Description                                |
| -------------------------- | -------------- | ------------------------------------------ |
| `autoClaimEtherFiWithdraw` | `40 * * * *`   | Claim EtherFi withdrawals from EtherFi ARM |
| `collectEtherFiFees`       | `45 23 * * *`  | Collect fees from EtherFi ARM              |
| `allocateEtherFi`          | `52 * * * *`   | Allocate liquidity for EtherFi ARM         |
| `setPricesEtherFi`         | `2,32 * * * *` | Set prices for EtherFi ARM                 |

## Ethena ARM — mainnet

| Action                      | Cron          | Description                                 |
| --------------------------- | ------------- | ------------------------------------------- |
| `autoRequestEthenaWithdraw` | `12 * * * *`  | Request Ethena withdrawals from Ethena ARM  |
| `autoClaimEthenaWithdraw`   | `40 * * * *`  | Claim Ethena withdrawals from Ethena ARM    |
| `collectEthenaFees`         | `45 23 * * *` | Collect fees from Ethena ARM                |
| `allocateEthena`            | `28 * * * *`  | Allocate liquidity for Ethena ARM           |
| `setPricesEthena`           | `*/2 * * * *` | Set prices for Ethena ARM (tranche pricing) |

## USDC ARM — mainnet

Ethena requests queue gross USDe value. Settlement uses the selected base's
live ARM cross price as the minimum net USDC payout, including fee and gas
deductions. Quotes below that floor remain queued for retry. The USDe adapter
also supports unwind. If a price increase invalidates an authorized order,
settlement cancels it once it confirms the order has not executed, then requotes.

| Action                     | Cron          | Description                                                                         |
| -------------------------- | ------------- | ----------------------------------------------------------------------------------- |
| `autoRequestUSDCWithdraw`  | `14 * * * *`  | Submit Paxos redemptions by default. Queue Ethena redemptions when selected.        |
| `settleUSDCEthenaWithdraw` | `*/10 * * * *` | Settle Ethena RFQs and claim executed requests in FIFO order. |
| `unwindUSDCEthenaWithdraw` | Not scheduled | Return USDe from the USDe adapter’s unexecuted FIFO head to the USDC ARM. |
| `autoClaimUSDCWithdraw`    | `44 * * * *`  | Claim settled Paxos redemptions by default. Claim Ethena redemptions when selected. |
| `collectUSDCFees`          | `50 23 * * *` | Collect fees from USDC ARM                                                          |
| `allocateUSDC`             | `26 * * * *`  | Allocate liquidity for USDC ARM                                                     |
| `setPricesUSDCPYUSD`       | `6 * * * *`   | Set PYUSD prices; optional tranche/ladder mode                                      |
| `setPricesUSDCUSDG`        | `6 * * * *`   | Set USDG prices; optional tranche/ladder mode                                       |
| `setPricesUSDCUSDE`        | Not scheduled | Set USDe prices; optional tranche/ladder mode                                       |
| `setPricesUSDCSUSDE`       | Not scheduled | Set sUSDe prices using its exchange rate; optional tranche/ladder mode              |

Request and claim default to `--bases PYUSD,USDG`. Use `--bases USDE,SUSDE` to
opt in to Ethena or `--bases all` to discover all supported registered bases.
If discovery finds unsupported bases, the action processes supported bases
first, then fails with the list of bases it skipped.
The Ethena adapters cap each withdrawal request at 10 million underlying USDe.
Automatic requests skip amounts the adapter rejects as too small, including
when Hardhat returns raw revert data.
The settlement action claims executed requests at the head without a minimum
USDC amount before submitting an RFQ for the next head. If the head is still
cooling down or awaiting an acceptable quote or on-chain execution, settlement
stops for that adapter until the next run. The separate claim action remains
available for catch-up and defaults to 20 whole FIFO requests per Ethena
adapter. See the [Ethena rollout and scheduling instructions](ETHENA_USDC_ADAPTERS.md#talos-withdrawal-actions).

For a stuck USDe FIFO head, run `unwindUSDCEthenaWithdraw` manually with
`--base USDE`, `--request-id`, and `--order-hash`. Use the current head ID and
authorization hash. An unauthorized request uses the zero hash. Queued sUSDe
redemptions stay pending until they settle in USDC.
See the [cross-price floor and liquidity trade-off](ETHENA_USDC_ADAPTERS.md#cross-price-floor-and-liquidity-trade-off)
for what happens when quotes stay below the floor.

The settlement action accepts the following flags.

| Flag                | Default  | Description                                                          |
| ------------------- | -------- | -------------------------------------------------------------------- |
| `--bases`           | `all`    | Discover registered Ethena bases or select `USDE`, `SUSDE`, or both. |
| `--max-requests`    | `20`     | Per-adapter limits on settlement attempts and claims of previously executed requests. |
| `--order-ttl`       | `120`    | RFQ validity in seconds, up to 900.                                  |
| `--lookback-blocks` | `10_000` | Blocks to search when recovering an existing RFQ authorization.      |

## WETH ARM — mainnet

| Action                                                                                                                                                             | Cron                    | Description                                    |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ----------------------- | ---------------------------------------------- |
| `autoRequestWETHLidoWithdraw`                                                                                                                                      | `29,58 12-23,0-8 * * *` | Request stETH/wstETH withdrawals from WETH ARM |
| `autoClaimWETHLidoWithdraw`                                                                                                                                        | `32 0,12 * * *`         | Claim stETH/wstETH withdrawals for WETH ARM    |
| `autoRequestWETHEtherFiWithdraw`                                                                                                                                   | `10,40 * * * *`         | Request eETH/weETH withdrawals from WETH ARM   |
| `autoClaimWETHEtherFiWithdraw`                                                                                                                                     | `40 * * * *`            | Claim eETH/weETH withdrawals for WETH ARM      |
| `collectWETHFees`                                                                                                                                                  | `30 12 * * *`           | Collect fees from WETH ARM                     |
| `allocateWETH`                                                                                                                                                     | `38,08 * * * *`         | Allocate liquidity for WETH ARM                |
| `setPricesWETH --bases STETH,WSTETH --fee 0.6 --inch false --kyber true --tolerance 0.1 --amount 30 --offset 0.3 --max-buy-price 0.99996 --min-sell-price 0.99998` | `*/10 * * * *`          | Set WETH ARM prices for Lido base assets       |
| `setPricesWETH --bases EETH,WEETH --fee 0.6 --inch false --kyber true --tolerance 0.1 --amount 30 --offset 0.3 --max-buy-price 0.99996 --min-sell-price 0.99998`   | `2-59/10 * * * *`       | Set WETH ARM prices for Ether.fi base assets   |

## System

| Action        | Cron          | Description                                           |
| ------------- | ------------- | ----------------------------------------------------- |
| `healthcheck` | `*/5 * * * *` | Simple health check to verify the action system works |

## Manual-only — mainnet

Dispatched via "Run now"; the required flags are edited into the schedule's
command before each run (see notes in `seed_schedules.sql`).

| Action                           | Description                                                                          |
| -------------------------------- | ------------------------------------------------------------------------------------ |
| `pause`                          | Pause an Ethereum ARM (`--arm lido`, `etherfi`, `ethena`, `oeth`, `usdc`, or `weth`) |
| `claimRedeem`                    | Claim matured LP redeem requests on behalf of users (`--arm`, `--ids`)               |
| `setARMBufferAction`             | Set the ARM buffer (`--arm`, `--buffer`)                                             |
| `setLiquidityProviderCapsAction` | Set liquidity-provider caps (`--arm`, `--accounts`, `--cap`)                         |
| `setTotalAssetsCapAction`        | Set the total-assets cap (`--arm`, `--cap`)                                          |
