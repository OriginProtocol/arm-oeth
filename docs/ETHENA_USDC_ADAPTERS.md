# Ethena assets on the USDC ARM

`USDeAssetAdapter` and `SUSDeAssetAdapter` implement `IAssetAdapter` for the USDC
`MultiAssetARM`. Both return USDC from `asset()`. USDe and sUSDe have 18 decimals;
USDC has 6. Register USDe with `peggedToLiquidityAsset=true` and sUSDe with
`peggedToLiquidityAsset=false`, so sUSDe valuation uses its current exchange rate.

## Redemption flow

1. The ARM operator calls `requestBaseAssetRedeem(base, shares)`. USDe is pulled
   into its adapter. For sUSDe, the adapter reads `cooldownDuration()` on every
   request. At zero it calls ERC4626 `redeem` and holds USDe immediately. At a
   positive duration it creates an isolated `EthenaUnstaker` and starts a native
   cooldown; subsequent requests cannot extend earlier cooldowns.
2. For a native cooldown, the adapter operator calls `claimUnstake(requestId)`
   after maturity. This moves the underlying USDe into the adapter. Existing
   cooldowns still require their original maturity even if cooldowns are later
   disabled. Zero-day requests skip this step.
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

The original expected USDC amount is frozen at request time, before RFQ fees.
On claim, the ARM removes that expected value from its pending assets and
receives the actual USDC output. The difference reduces `totalAssets()`.
`maxRedeemFeeBps` bounds the total RFQ discount, including quoted gas costs:
`10 = 0.1%`, `100 = 1%`. The owner can tune it up to 100. Output checks round down
to USDC atomic units. Requests worth less than one atomic unit are rejected.
Small requests may need to be avoided operationally because fixed RFQ gas fees
can exceed the configured discount limit.

If an RFQ expires or is rejected, call `cancelOrder(requestId)` before authorizing
its replacement with a fresh nonce and RFQ ID. Cancellation revokes the old
EIP-1271 hash. An executed order cannot be cancelled, and unexpected failures
from the minting contract's nonce reader propagate instead of being treated as
successful settlement. Donated USDC cannot make an unexecuted order claimable.

## Deployment and activation

`046_DeployUSDCEthenaAdaptersScript` deploys new adapter proxies and implementations
bound to the existing USDC ARM. Their owner is the current USDC ARM owner; their
operator is Talos. It initializes a 10 bps maximum RFQ discount. Its `_fork()`
path rehearses the owner's `addBaseAsset` transactions, with parity cross prices
and both swap limits at zero. On mainnet those registration transactions must
be submitted by the ARM owner separately.

Before opening swap limits:

- Have Ethena whitelist **each new adapter proxy** as a benefactor. Whitelisting
  the old Ethena ARM or its adapter does not whitelist these new addresses.
- Confirm the RFQ fees and minimum order sizes for these addresses, test the
  EIP-1271 API flow, and set appropriate buy discounts and fee limits.
- Arrange operator execution of the request, cooldown claim, RFQ authorization,
  API submission and FIFO USDC claim steps above. The existing USDC scheduled
  withdrawal actions process PYUSD/USDG through Paxos; they do not implement this
  Ethena flow. Do not pass USDe/sUSDe to the Paxos actions.

The legacy Ethena ARM and its adapter are not upgraded by this deployment.
Draining its positions, stopping its schedules, disabling its swaps and moving
liquidity into the USDC ARM are separate operational migration steps. New
requests and orders are isolated from the legacy adapter's storage and queue.

## Verification

The unit suite uses a real USDC `MultiAssetARM` with both adapters, including
1,000-run randomized USDe accounting coverage. It exercises both cooldown modes,
mode changes, isolated native cooldowns, FIFO and batch claims, fixed request
valuations, RFQ fee losses, authorization validation, cancellation, replay and
nonce-alias rejection, and access control.

The fork suite pins mainnet block `26,531,928` and executes against the deployed
USDe, sUSDe and Ethena mint/redeem contracts. It impersonates the Ethena admin to
whitelist the new test adapters and assign a test relayer, and tests USDe,
zero-day sUSDe, and native-cooldown sUSDe settlement. It does not call the live
API or submit live orders.

```sh
forge test --match-contract Unit_EthenaUSDCAssetAdapter_Test
forge test --match-contract Fork_EthenaUSDCAssetAdapter_Test
```

Protocol references: [Ethena mint/redeem API](https://docs.ethena.fi/api-documentation/overview),
[production mint/redeem ABI](https://gist.github.com/mcevoyinit/0660818e968a6a46603e06fa80b20d40),
and [verified production contract](https://eth.blockscout.com/address/0xe3490297a08d6fC8Da46Edb7B6142E4F461b62D3?tab=contract).
