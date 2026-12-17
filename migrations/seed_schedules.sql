-- migrations/seed_schedules.sql
-- Apply against the shared automaton Postgres.
-- Commands match the original cron/cron-jobs.ts; the container's runContainer
-- spawns them via sh -c in workdir /app.

-- Remove schedules for retired ARM actions, superseded pricing jobs, and per-ARM pause actions.
DELETE FROM schedules
WHERE product = 'arm-oeth'
  AND name IN (
    'mainnet_auto_request_usd_withdraw',
    'mainnet_auto_claim_usd_withdraw',
    'mainnet_collect_usd_fees',
    'mainnet_allocate_usd',
    'mainnet_set_prices_usd',
    'mainnet_set_prices_usdc',
    'mainnet_set_prices_weth',
    'mainnet_auto_request_etherfi_withdraw',
    'mainnet_auto_claim_etherfi_withdraw',
    'mainnet_collect_etherfi_fees',
    'mainnet_allocate_etherfi',
    'mainnet_set_prices_etherfi',
    'mainnet_pause_usd',
    'mainnet_pause_lido',
    'mainnet_pause_etherfi',
    'mainnet_pause_ethena',
    'mainnet_pause_usdc'
  );

-- Opt the default existing USDC request schedule into registered-base discovery.
UPDATE schedules
SET command = 'cd /app && pnpm hardhat autoRequestUSDCWithdraw --network mainnet --bases all'
WHERE product = 'arm-oeth'
  AND name = 'mainnet_auto_request_usdc_withdraw'
  AND command = 'cd /app && pnpm hardhat autoRequestUSDCWithdraw --network mainnet';

INSERT INTO schedules (product, name, command, cron_expr, timezone, enabled, note) VALUES
('arm-oeth', 'healthcheck',                          'cd /app && pnpm hardhat healthcheck',                                       '*/5 * * * *',           'UTC', false, NULL),
('arm-oeth', 'mainnet_auto_request_lido_withdraw',   'cd /app && pnpm hardhat autoRequestLidoWithdraw --network mainnet',         '29,58 12-23,0-8 * * *', 'UTC', false, NULL),
('arm-oeth', 'mainnet_auto_claim_lido_withdraw',     'cd /app && pnpm hardhat autoClaimLidoWithdraw --network mainnet',           '32 0,12 * * *',         'UTC', false, NULL),
('arm-oeth', 'mainnet_auto_request_ethena_withdraw', 'cd /app && pnpm hardhat autoRequestEthenaWithdraw --network mainnet',       '12 * * * *',            'UTC', false, NULL),
('arm-oeth', 'mainnet_auto_claim_ethena_withdraw',   'cd /app && pnpm hardhat autoClaimEthenaWithdraw --network mainnet',         '40 * * * *',            'UTC', false, NULL),
('arm-oeth', 'mainnet_auto_request_usdc_withdraw',   'cd /app && pnpm hardhat autoRequestUSDCWithdraw --network mainnet --bases all',         '14 * * * *',            'UTC', false, NULL),
('arm-oeth', 'mainnet_settle_usdc_ethena_withdraw', 'cd /app && pnpm hardhat settleUSDCEthenaWithdraw --network mainnet',        '*/10 * * * *',          'UTC', false, NULL),
('arm-oeth', 'mainnet_auto_claim_usdc_withdraw',     'cd /app && pnpm hardhat autoClaimUSDCWithdraw --network mainnet',           '44 * * * *',            'UTC', false, NULL),
('arm-oeth', 'mainnet_collect_lido_fees',            'cd /app && pnpm hardhat collectLidoFees --network mainnet',                 '30 12 * * *',           'UTC', false, NULL),
('arm-oeth', 'mainnet_collect_ethena_fees',          'cd /app && pnpm hardhat collectEthenaFees --network mainnet',               '45 23 * * *',           'UTC', false, NULL),
('arm-oeth', 'mainnet_collect_usdc_fees',            'cd /app && pnpm hardhat collectUSDCFees --network mainnet',                 '50 23 * * *',           'UTC', false, NULL),
('arm-oeth', 'mainnet_allocate_lido',                'cd /app && pnpm hardhat allocateLido --network mainnet',                    '38,08 * * * *',         'UTC', false, NULL),
('arm-oeth', 'mainnet_allocate_ethena',              'cd /app && pnpm hardhat allocateEthena --network mainnet',                  '28 * * * *',            'UTC', false, NULL),
('arm-oeth', 'mainnet_allocate_usdc',                'cd /app && pnpm hardhat allocateUSDC --network mainnet',                    '26 * * * *',            'UTC', false, NULL),
('arm-oeth', 'mainnet_set_prices_lido',              'cd /app && pnpm hardhat setPricesLido --network mainnet',                   '*/30 * * * *',          'UTC', false, NULL),
('arm-oeth', 'mainnet_set_prices_ethena',            'cd /app && pnpm hardhat setPricesEthena --network mainnet',                 '4 * * * *',             'UTC', false, NULL),
('arm-oeth', 'mainnet_set_prices_usdc_pyusd',        'cd /app && pnpm hardhat setPricesUSDCPYUSD --network mainnet',              '6 * * * *',             'UTC', false, NULL),
('arm-oeth', 'mainnet_set_prices_usdc_usdg',         'cd /app && pnpm hardhat setPricesUSDCUSDG --network mainnet',               '6 * * * *',             'UTC', false, NULL),
('arm-oeth', 'mainnet_set_prices_usdc_usde',         'cd /app && pnpm hardhat setPricesUSDCUSDE --network mainnet',               '6 * * * *',             'UTC', false, NULL),
('arm-oeth', 'mainnet_set_prices_usdc_susde',        'cd /app && pnpm hardhat setPricesUSDCSUSDE --network mainnet',              '6 * * * *',             'UTC', false, NULL),
('arm-oeth', 'mainnet_auto_request_weth_lido_withdraw',   'cd /app && pnpm hardhat autoRequestWETHLidoWithdraw --network mainnet',    '29,58 12-23,0-8 * * *', 'UTC', false, NULL),
('arm-oeth', 'mainnet_auto_claim_weth_lido_withdraw',     'cd /app && pnpm hardhat autoClaimWETHLidoWithdraw --network mainnet',      '32 0,12 * * *',         'UTC', false, NULL),
('arm-oeth', 'mainnet_auto_request_weth_etherfi_withdraw','cd /app && pnpm hardhat autoRequestWETHEtherFiWithdraw --network mainnet', '10,40 * * * *',         'UTC', false, NULL),
('arm-oeth', 'mainnet_auto_claim_weth_etherfi_withdraw',  'cd /app && pnpm hardhat autoClaimWETHEtherFiWithdraw --network mainnet',   '40 * * * *',            'UTC', false, NULL),
('arm-oeth', 'mainnet_collect_weth_fees',                 'cd /app && pnpm hardhat collectWETHFees --network mainnet',                '30 12 * * *',           'UTC', false, NULL),
('arm-oeth', 'mainnet_allocate_weth',                     'cd /app && pnpm hardhat allocateWETH --network mainnet',                   '38,08 * * * *',         'UTC', false, NULL),
('arm-oeth', 'mainnet_set_prices_weth_lido',              'cd /app && pnpm hardhat setPricesWETH --bases STETH,WSTETH --network mainnet --fee 0.6 --inch false --kyber true --tolerance 0.1 --amount 30 --offset 0.3 --max-buy-price 0.99996 --min-sell-price 0.99998', '*/10 * * * *', 'UTC', false, NULL),
('arm-oeth', 'mainnet_set_prices_weth_etherfi',           'cd /app && pnpm hardhat setPricesWETH --bases EETH,WEETH --network mainnet --fee 0.6 --inch false --kyber true --tolerance 0.1 --amount 30 --offset 0.3 --max-buy-price 0.99996 --min-sell-price 0.99998', '2-59/10 * * * *', 'UTC', false, NULL),
-- Emergency pause action: manual-only (enabled=false). Edit `--arm` before
-- using "Run now". The supported Ethereum ARMs are lido, etherfi, ethena,
-- oeth, usdc, and weth. cron_expr is a placeholder and never fires while disabled.
('arm-oeth', 'Pause ARM - Mainnet',                  'cd /app && pnpm hardhat pause --arm lido --network mainnet',                 '0 0 * * *',             'UTC', false, NULL),
-- LP redeem claims on behalf of users: manual-only (enabled=false). The runner
-- dispatches `command` verbatim, so the required `--arm` and `--ids` flags must
-- be set before running, by editing this row's command. `lido` and `0` below are
-- placeholders. For ids, use a comma-separated list, eg --ids 12,13,14.
-- cron_expr is a placeholder that never fires while disabled.
('arm-oeth', 'mainnet_claim_redeem',                 'cd /app && pnpm hardhat claimRedeem --arm lido --ids 0 --network mainnet',         '0 0 * * *',             'UTC', false, NULL),
-- Unwind of a stuck USDe redemption on the USDC ARM: manual-only (enabled=false).
-- Edit `--request-id` to the current FIFO head of the USDe adapter before using
-- "Run now". The placeholder `999999999` is never the FIFO head, so an unedited
-- run reverts with "Adapter: head changed".
('arm-oeth', 'mainnet_unwind_usdc_ethena_withdraw',  'cd /app && pnpm hardhat unwindUSDCEthenaWithdraw --request-id 999999999 --network mainnet', '0 0 * * *',          'UTC', false, NULL),
-- Active lending market changes: manual-only (enabled=false). Edit `--arm` and
-- `--market` before using "Run now". The market must already be supported by the
-- ARM (addMarkets). The placeholder address below is not a supported market, so
-- an unedited run fails. The zero address removes the active market.
('arm-oeth', 'Set Active Market - Mainnet',          'cd /app && pnpm hardhat setActiveMarketAction --arm usdc --market 0x0000000000000000000000000000000000000001 --network mainnet', '0 0 * * *', 'UTC', false, NULL),
-- ARM buffer changes: manual-only (enabled=false). Edit `--arm` and `--buffer`
-- before using "Run now". 0.1 = 10% buffer, 1 = 100% buffer.
('arm-oeth', 'Set ARM Buffer - Mainnet',             'cd /app && pnpm hardhat setARMBufferAction --arm lido --buffer 0.1 --network mainnet', '0 0 * * *',          'UTC', false, NULL),
-- ARM cap changes: manual-only (enabled=false). Edit `--arm`, `--accounts`,
-- and/or `--cap` before using "Run now".
('arm-oeth', 'Set Liquidity Provider Caps - Mainnet','cd /app && pnpm hardhat setLiquidityProviderCapsAction --arm lido --accounts 0x0000000000000000000000000000000000000000 --cap 20000 --network mainnet', '0 0 * * *', 'UTC', false, NULL),
('arm-oeth', 'Set Total Assets Cap - Mainnet',       'cd /app && pnpm hardhat setTotalAssetsCapAction --arm lido --cap 100000 --network mainnet', '0 0 * * *',         'UTC', false, NULL)
ON CONFLICT (product, name) DO NOTHING;
