const axios = require("axios");
const { randomInt } = require("crypto");
const {
  Contract,
  Interface,
  ZeroHash,
  getAddress,
  formatUnits,
} = require("ethers");

const ETHENA_REDEEM_GAS_UNITS = 200000n; // Observed Ethena relayer redemption is about 193,000 gas.
const PRICE_FEED_ABI = [
  "function decimals() view returns (uint8)",
  "function latestRoundData() view returns (uint80,int256,uint256,uint256,uint80)",
];
const ETH_USD_FEED = "0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419";
const USDC_USD_FEED = "0x8fFfFfd4AfB6115b954Bd326cbe7B4BA576818f6";

const ORDER =
  "(string order_id,uint8 order_type,uint120 expiry,uint128 nonce,address benefactor,address beneficiary,address collateral_asset,uint128 collateral_amount,uint128 usde_amount)";
const ADAPTER_ABI = [
  "function arm() view returns (address)",
  "function asset() view returns (address)",
  "function usde() view returns (address)",
  "function minting() view returns (address)",
  "function totalRequests() view returns (uint256)",
  "function nextPendingIndex() view returns (uint256)",
  "function requests(uint256) view returns (uint256 shares,uint256 assetsExpected,uint256 usdeAmount,address unstaker,bytes32 orderHash,uint128 nonce,uint128 usdcAmount)",
  "function reservedNonces(uint128) view returns (bool)",
  "function convertToAssets(uint256 shares) view returns (uint256)",
  "function MAX_USDE_PER_REQUEST() view returns (uint256)",
  "function maxRedeemFeeBps() view returns (uint256)",
  "function expectedRedeemFeeBps() view returns (uint256)",
  "function expectedRedeemGasUSDC() view returns (uint256)",
  "function setExpectedRedeemCosts(uint256 feeBps,uint256 gasUSDC)",
  "function orderExecuted(uint256) view returns (bool)",
  "function claimUnstake(uint256)",
  "function cancelOrder(uint256 requestId,bytes32 expectedOrderHash)",
  "function encodeUnwindClaim(uint256 expectedRequestId,bytes32 expectedOrderHash) view returns (uint256)",
  `function authorizeOrder(uint256 requestId,${ORDER} order)`,
  "event OrderAuthorized(uint256 indexed requestId,bytes32 indexed orderHash,uint128 nonce,uint128 usdcAmount,uint120 expiry,string orderId)",
];
const MINTING_ABI = [
  `function hashOrder(${ORDER}) view returns (bytes32)`,
  "function verifyNonce(address,uint128) view returns (uint128,uint256,uint256)",
  "error InvalidNonce()",
];
const adapterInterface = new Interface(ADAPTER_ABI);
const legacyAuthorizationTopic = new Interface([
  "event OrderAuthorized(uint256 indexed requestId,bytes32 indexed orderHash,uint128 nonce,uint128 usdcAmount)",
]).getEvent("OrderAuthorized").topicHash;

const positiveInteger = (value, name, max = 100000) => {
  const n = Number(value);
  if (!Number.isSafeInteger(n) || n <= 0 || n > max) {
    throw new Error(`${name} must be an integer between 1 and ${max}`);
  }
  return n;
};

const atomicAmount = (value, name) => {
  if (typeof value !== "string" || !/^[0-9]+$/.test(value)) {
    throw new Error(`Invalid Ethena ${name}: expected an integer string`);
  }
  const amount = BigInt(value);
  if (amount <= 0n || amount >= 1n << 128n)
    throw new Error(`Invalid Ethena ${name}`);
  return amount;
};

async function readPrice(provider, address, block, maxAge, name) {
  const feed = new Contract(address, PRICE_FEED_ABI, provider);
  const overrides = { blockTag: block.number };
  const [decimals, [, price, , updatedAt]] = await Promise.all([
    feed.decimals(overrides),
    feed.latestRoundData(overrides),
  ]);
  const age = BigInt(block.timestamp) - updatedAt;
  if (price <= 0n || updatedAt === 0n || age < 0n || age > maxAge)
    throw new Error("Invalid or stale " + name + " price");
  return { price, decimals };
}

async function estimateRedeemGasUSDC(provider) {
  const [block, { gasPrice }] = await Promise.all([
    provider.getBlock("latest"),
    provider.getFeeData(),
  ]);
  if (!block || gasPrice == null || gasPrice <= 0n)
    throw new Error("Ethereum gas price unavailable");

  const [eth, usdc] = await Promise.all([
    readPrice(provider, ETH_USD_FEED, block, 7200n, "ETH/USD"),
    readPrice(provider, USDC_USD_FEED, block, 90000n, "USDC/USD"),
  ]);
  const numerator =
    ETHENA_REDEEM_GAS_UNITS *
    gasPrice *
    eth.price *
    10n ** (6n + usdc.decimals);
  const denominator = usdc.price * 10n ** (18n + eth.decimals);
  return (numerator + denominator - 1n) / denominator;
}

// https://docs.ethena.fi/api-documentation/overview
const createEthenaClient = (
  baseURL = process.env.ETHENA_API_URL || "https://public.api.ethena.fi",
  transport,
) => {
  const http = axios.create({
    baseURL,
    timeout: 15000,
    validateStatus: () => true,
    ...(transport ? { adapter: transport } : {}),
  });
  const checked = (response) => {
    if (
      response.status < 200 ||
      response.status >= 300 ||
      response.data?.error
    ) {
      throw new Error(
        `Ethena API HTTP ${response.status}: ${JSON.stringify(response.data)}`,
      );
    }
    return response.data;
  };
  return {
    redeemFeeBps: async (benefactor) => {
      const { fees } = checked(
        await http.get("/fees", { params: { benefactor } }),
      );
      const fee = fees?.find(({ token }) => token === "USDC")?.fee_bps;
      if (!Number.isSafeInteger(fee) || fee < 0)
        throw new Error("Ethena USDC redemption fee unavailable");
      return BigInt(fee);
    },
    quote: async (benefactor, amount) =>
      checked(
        await http.get("/rfq", {
          params: {
            pair: "USDC/USDe",
            side: "REDEEM",
            size: formatUnits(amount, 18),
            benefactor,
          },
        }),
      ),
    status: async (orderId) => {
      const response = await http.get("/order-confirmation", {
        params: { order_id: orderId },
      });
      const status = response.data?.status;
      if (
        (response.status === 200 &&
          ["executed", "reverted"].includes(status)) ||
        (response.status === 202 && status === "pending") ||
        (response.status === 400 && status === "rejected") ||
        (response.status === 404 && status === "not_found")
      )
        return status;
      checked(response);
      throw new Error(`Unexpected Ethena order status: ${status}`);
    },
    submit: async (order) => {
      if (BigInt(order.nonce) > BigInt(Number.MAX_SAFE_INTEGER)) {
        throw new Error("Ethena API nonce exceeds safe JSON integer");
      }
      const response = await http.post(
        "/order",
        {
          ...order,
          order_type: "REDEEM",
          expiry: Number(order.expiry),
          nonce: Number(order.nonce),
          collateral_amount: order.collateral_amount.toString(),
          usde_amount: order.usde_amount.toString(),
        },
        { params: { signature: "0x", signature_type: "EIP1271" } },
      );
      if (response.status === 202 && response.data?.status === "pending")
        return response.data;
      return checked(response);
    },
  };
};

const buildOrder = async ({
  adapter,
  minting,
  quote,
  amount,
  timestamp,
  ttl = 120,
}) => {
  const address = await adapter.getAddress();
  if (
    !quote.rfq_id ||
    quote.side?.toUpperCase() !== "REDEEM" ||
    quote.pair?.toUpperCase() !== "USDC/USDE" ||
    getAddress(quote.collateral_asset_address) !==
      getAddress(await adapter.asset()) ||
    getAddress(quote.usde_address) !== getAddress(await adapter.usde()) ||
    getAddress(quote.minting_contract_address) !==
      getAddress(await minting.getAddress()) ||
    atomicAmount(quote.usde_amount, "usde_amount") !== amount
  ) {
    throw new Error("Ethena RFQ does not match the adapter request");
  }
  const received = atomicAmount(quote.collateral_amount, "collateral_amount");
  const minimum =
    (amount * (10000n - (await adapter.maxRedeemFeeBps()))) /
    (10000n * 10n ** 12n);
  if (received < minimum)
    throw new Error("Ethena RFQ exceeds adapter fee limit");
  let nonce;
  for (let i = 0; i < 10; i++) {
    const candidate = BigInt(Date.now()) * 1000n + BigInt(randomInt(1000));
    if (candidate > BigInt(Number.MAX_SAFE_INTEGER))
      throw new Error("Ethena API nonce exceeds safe JSON integer");
    if (!(await adapter.reservedNonces(candidate))) {
      // Unexpected upstream failures must propagate rather than being treated as nonce collisions.
      await minting.verifyNonce(address, candidate);
      nonce = candidate;
      break;
    }
  }
  if (nonce === undefined)
    throw new Error("Unable to choose an unused Ethena nonce");
  return {
    order_id: quote.rfq_id,
    order_type: 1,
    expiry: timestamp + positiveInteger(ttl, "orderTtl", 900),
    nonce,
    benefactor: address,
    beneficiary: address,
    collateral_asset: await adapter.asset(),
    collateral_amount: received,
    usde_amount: amount,
  };
};

// Reconstruct the RFQ from the adapter's event regardless of the transaction's entry point.
const recoverOrder = async ({
  adapter,
  minting,
  provider,
  id,
  request,
  lookbackBlocks = 10000,
}) => {
  const hash = request.orderHash;
  if (hash === ZeroHash) throw new Error("No authorized Ethena order");
  const address = await adapter.getAddress();
  const latest = await provider.getBlockNumber();
  const earliest = Math.max(
    0,
    latest - positiveInteger(lookbackBlocks, "lookbackBlocks", 10000000),
  );
  const topics = adapterInterface.encodeFilterTopics("OrderAuthorized", [
    id,
    hash,
  ]);
  topics[0] = [topics[0], legacyAuthorizationTopic];
  for (let toBlock = latest; toBlock >= earliest; toBlock -= 1000) {
    const logs = await provider.getLogs({
      address,
      topics,
      fromBlock: Math.max(earliest, toBlock - 999),
      toBlock,
    });
    if (!logs.length) continue;
    const log = logs[logs.length - 1];
    const event = adapterInterface.parseLog(log);
    let order;
    if (event) {
      order = {
        order_id: event.args.orderId,
        order_type: 1,
        expiry: event.args.expiry,
        nonce: event.args.nonce,
        benefactor: address,
        beneficiary: address,
        collateral_asset: await adapter.asset(),
        collateral_amount: event.args.usdcAmount,
        usde_amount: request.usdeAmount,
      };
    } else {
      // Earlier events omitted the order ID and expiry. Recover direct calls from calldata.
      const tx = await provider.getTransaction(log.transactionHash);
      if (!tx?.to || getAddress(tx.to) !== getAddress(address))
        throw new Error("Missing Ethena authorization transaction");
      const decoded = adapterInterface.parseTransaction({ data: tx.data });
      if (decoded?.name !== "authorizeOrder" || decoded.args.requestId !== id)
        throw new Error("Invalid Ethena authorization calldata");
      order = decoded.args.order.toObject();
    }
    if ((await minting.hashOrder(order)) !== hash)
      throw new Error("Recovered Ethena order hash mismatch");
    return order;
  }
  throw new Error(
    `Ethena authorization not found in ${lookbackBlocks} blocks; increase --lookback-blocks`,
  );
};

module.exports = {
  ADAPTER_ABI,
  MINTING_ABI,
  positiveInteger,
  createEthenaClient,
  estimateRedeemGasUSDC,
  buildOrder,
  recoverOrder,
};
