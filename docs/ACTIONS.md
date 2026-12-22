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

The Talos runner image registers the `setPrices*` actions for scheduled runs
and "Run now". Use Talos to run these actions manually.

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

In automatic tranche mode on Ethena, USDC and WETH, a current buy price above
the effective ceiling triggers an update even if the DEX target is already
below that ceiling and the price difference is within tolerance.

`setPricesWETH` uses the Lido pricing profile and 1Inch for `STETH,WSTETH`, and
the EtherFi pricing profile and Kyber for `EETH,WEETH`. It processes all four
bases unless `--bases` is supplied. Explicit price, liquidity, aggregator,
range, tolerance, and quote-amount flags apply to every selected base.

Enable WETH ladder pricing with `--tranche true`. The Lido and Ether.fi
schedules can each set their own flags. For a mixed run, prefix any of the
following flags with `lido-` or `etherfi-` to override the shared value for
that pair of bases. For example, `--lido-tranche-pct 20` sets a separate 20%
cap for each of stETH and wstETH.

| Shared flag          | Default              | Meaning                                                 |
| -------------------- | -------------------- | ------------------------------------------------------- |
| `--ladder`           | `50:2.5,70:3.5,85:5` | Minimum discount in bps at each utilisation percentage  |
| `--ladder-step`      | 0.25                 | Discount rounding step in bps                           |
| `--tranche-pct`      | 35                   | Percentage of available WETH per base                   |
| `--tranche-step`     | 1                    | Rounding step in WETH                                   |
| `--tranche-min`      | 1                    | Minimum cap in WETH, limited by available WETH          |
| `--min-quote-amount` | 1                    | Minimum DEX quote in WETH, even when the cap is smaller |
| `--cap-tolerance`    | 0.25                 | Refresh when consumption exceeds 25% or the cap shrinks |

All four bases share WETH liquidity and use the same block for utilisation.
The caps can add up to more than the available WETH. As with USDC, tranche
mode replaces `--amount` and `--buy-amount`. The adapter converts the WETH quote
to base units for the sell direction. The lower of the ladder ceiling and
`--max-buy-price` applies to automatic pricing. An explicit buy/sell price pair
bypasses automatic pricing and retains the tranche cap.

```sh
TALOS_RUNNER=true pnpm hardhat setPricesWETH --network mainnet --tranche true --dryrun true \
  --lido-ladder '50:1,70:2,85:3' --lido-tranche-pct 20 \
  --etherfi-ladder '50:2,70:3,85:5' --etherfi-tranche-pct 15
```

To leave WETH tranche mode, remove `--tranche true` from the schedule and run
the non-tranche command **once** with `--restore-buy-cap true` for the affected
bases. Keep the normal quote size (for example, `--amount 30`) and pricing
settings. This restores unlimited buys even if prices are unchanged and
preserves the remaining sell cap unless you supply `--sell-amount`. Omit
`--buy-amount` for this run. Do not leave the reset flag on the schedule.
Swaps decrement even an unlimited cap, so routine runs ignore that difference
and removing `--tranche true` alone can leave a consumed cap in place.

Every `allocate*` action accepts an optional `--threshold` in the ARM's
liquidity asset and defaults to: Lido `100 WETH`, Ethena
`30,000 USDe`, USDC `15,000 USDC`, WETH `100 WETH`, OETH `100 WETH`. The threshold skips small liquidity
deltas; the ARM contract determines the actual amount allocated.

The allocation actions also accept an optional `--max-gas-price` in gwei. It
defaults to `5` for Lido, Ethena, USDC, and WETH, and `500` for OETH.

The following Ethereum actions accept `--max-gas-price` in whole gwei. The
ceiling applies to the initial transaction and Talos nonce-queue replacements.
The runner's Ethereum cap (`NONCE_QUEUE_MAX_GAS_PRICE_GWEI_CHAIN_1`) takes
precedence when it is lower. Use whole gwei for the runner cap. An unset value or
`0` leaves the action cap in effect, and fractional or invalid values fail the
action before submission. If the estimated price exceeds the ceiling before
submission, the action logs the skip.

| Actions | Default (gwei) |
| --- | ---: |
| `autoRequestLidoWithdraw`, `autoClaimLidoWithdraw`, `collectLidoFees` | 5 |
| `autoRequestEthenaWithdraw`, `collectEthenaFees` | 5 |
| `autoClaimEthenaWithdraw`, `autoRequestUSDCWithdraw`, `autoClaimUSDCWithdraw` | 10 |
| `collectUSDCFees`, `collectWETHFees` | 5 |
| `autoRequestWETHLidoWithdraw`, `autoClaimWETHLidoWithdraw`, `autoRequestWETHEtherFiWithdraw`, `autoClaimWETHEtherFiWithdraw` | 5 |
| `setPricesLido`, `setPricesEthena`, `setPricesUSDCPYUSD`, `setPricesUSDCUSDG`, `setPricesWETH` | 30 |
| `setARMBufferAction --arm ethena` | 50 |
| `setLiquidityProviderCapsAction --arm usdc` | 30 |

The two manual actions accept an explicit `--max-gas-price` for any supported
ARM. Their defaults apply only to the ARM listed above.

Fee collection: the `collect*Fees` actions call `collectFees()`, which pays the ARM's `feeCollector`. For the Lido, WETH, Ethena and USDC ARMs that is the Origin FeeSplitter (`0xbbE5…0464`), which `feeSplitterDistribute` forwards to the OGN buyback.

## Lido ARM — mainnet

| Action                    | Cron                    | Description                            |
| ------------------------- | ----------------------- | -------------------------------------- |
| `autoRequestLidoWithdraw` | `29,58 12-23,0-8 * * *` | Request Lido withdrawals from Lido ARM |
| `autoClaimLidoWithdraw`   | `32 0,12 * * *`         | Claim Lido withdrawals from Lido ARM   |
| `collectLidoFees`         | `30 12 * * *`           | Collect fees from Lido ARM             |
| `allocateLido`            | `38,08 * * * *`         | Allocate liquidity for Lido ARM        |
| `setPricesLido`           | `*/30 * * * *`          | Set prices for Lido ARM                |

## Ethena ARM — mainnet

| Action                      | Cron          | Description                                 |
| --------------------------- | ------------- | ------------------------------------------- |
| `autoRequestEthenaWithdraw` | `12 * * * *`  | Request Ethena withdrawals from Ethena ARM  |
| `autoClaimEthenaWithdraw`   | `40 * * * *`  | Claim Ethena withdrawals from Ethena ARM    |
| `collectEthenaFees`         | `45 23 * * *` | Collect fees from Ethena ARM                |
| `allocateEthena`            | `28 * * * *`  | Allocate liquidity for Ethena ARM           |
| `setPricesEthena`           | `*/2 * * * *` | Set prices for Ethena ARM (tranche pricing) |

## USDC ARM — mainnet

Both Ethena adapters queue gross USDe value in USDC units. The sUSDe adapter
returns USDe to the ARM once the FIFO head is ready. The USDe adapter uses its live
cross price as the minimum net RFQ payout and retries below-floor quotes. If a
price increase invalidates an authorization, settlement verifies the order has
yet to execute, cancels it and requotes.

| Action                     | Cron           | Description                                                                       |
| -------------------------- | -------------- | --------------------------------------------------------------------------------- |
| `autoRequestUSDCWithdraw`  | `14 * * * *`   | The seeded schedule requests redemptions for all supported registered bases.      |
| `settleUSDCEthenaWithdraw` | `*/10 * * * *` | Claim ready sUSDe withdrawals and settle USDe RFQs independently in FIFO order.   |
| `unwindUSDCEthenaWithdraw` | Manual-only    | Return USDe from the USDe adapter’s unexecuted FIFO head to the USDC ARM.         |
| `autoClaimUSDCWithdraw`    | `44 * * * *`   | Claim settled Paxos redemptions. The settlement action claims Ethena redemptions. |
| `collectUSDCFees`          | `50 23 * * *`  | Collect fees from USDC ARM                                                        |
| `allocateUSDC`             | `26 * * * *`   | Allocate liquidity for USDC ARM                                                   |
| `setPricesUSDCPYUSD`       | `6 * * * *`    | Set PYUSD prices; optional tranche/ladder mode                                    |
| `setPricesUSDCUSDG`        | `6 * * * *`    | Set USDG prices; optional tranche/ladder mode                                     |
| `setPricesUSDCUSDE`        | `6 * * * *`    | Set USDe prices; optional tranche/ladder mode                                     |
| `setPricesUSDCSUSDE`       | `6 * * * *`    | Set sUSDe prices using its exchange rate; optional tranche/ladder mode            |

The request task defaults to `--bases PYUSD,USDG` when run manually.
Select `--bases USDE,SUSDE` for Ethena or `--bases all` to discover supported
registered bases. The claim task covers the Paxos bases only. Discovery reports unknown bases after processing known ones.
The USDe adapter caps each request at 10 million USDe. Automated requests skip
amounts the adapter rejects as too small, and USDe balances below
`--usde-min-amount` (default `5000`): Ethena nets a fixed cost out of each
redeem, so a small request cannot clear the cross-price floor.

The settlement action claims ready sUSDe requests without an RFQ. The ARM keeps
the returned USDe as inventory and uses the existing request thresholds to decide
when to redeem it for USDC. A cooling sUSDe head holds later sUSDe requests, and an
unquotable or unexecuted USDe head holds later USDe requests.

The settlement action unwinds a USDe FIFO head smaller than `--unwind-below`
once its quote is below the floor, so a small request cannot hold the settled
requests behind it. For any other stuck USDe FIFO head, run `unwindUSDCEthenaWithdraw` manually with
`--request-id`. Use the current head ID. See the
[Ethena adapter guide](ETHENA_USDC_ADAPTERS.md) for rollout and queue details.

The settlement action accepts the following flags.

| Flag             | Default | Description                                                                               |
| ---------------- | ------- | ----------------------------------------------------------------------------------------- |
| `--bases`        | `all`   | Discover registered Ethena bases or select `USDE`, `SUSDE`, or both.                      |
| `--max-requests` | `20`    | Limits for sUSDe FIFO claims, USDe settlement attempts, and already-executed USDe claims. |
| `--order-ttl`    | `120`   | RFQ validity in seconds, up to 900.                                                       |
| `--unwind-below` | `5000`  | Unwind a USDe FIFO head below this size once its quote is below the floor. `0` disables.  |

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

| Action                           | Description                                                               |
| -------------------------------- | ------------------------------------------------------------------------- |
| `pause`                          | Pause an Ethereum ARM (`--arm lido`, `ethena`, `oeth`, `usdc`, or `weth`) |
| `claimRedeem`                    | Claim matured LP redeem requests on behalf of users (`--arm`, `--ids`)    |
| `setActiveMarketAction`          | Set the active lending market (`--arm`, `--market`)                       |
| `unwindUSDCEthenaWithdraw`       | Unwind the USDe adapter's unexecuted FIFO head (`--request-id`)           |
| `setARMBufferAction`             | Set the ARM buffer (`--arm`, `--buffer`)                                  |
| `setLiquidityProviderCapsAction` | Set liquidity-provider caps (`--arm`, `--accounts`, `--cap`)              |
| `setTotalAssetsCapAction`        | Set the total-assets cap (`--arm`, `--cap`)                               |

The shared `pause`, `setARMBufferAction`, and `setLiquidityProviderCapsAction`
commands also accept `--arm etherfi` for the retired standalone proxy.
