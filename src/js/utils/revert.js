const { AbiCoder, isError } = require("ethers");

const abiCoder = AbiCoder.defaultAbiCoder();

function tryParseJson(value) {
  if (typeof value !== "string") return undefined;
  try {
    return JSON.parse(value);
  } catch {
    return undefined;
  }
}

function findRevertData(err) {
  const seen = new Set();
  const queue = [err];

  while (queue.length > 0) {
    const item = queue.shift();
    if (!item || seen.has(item)) continue;
    seen.add(item);

    if (typeof item === "string") {
      const parsed = tryParseJson(item);
      if (parsed) queue.push(parsed);
      continue;
    }

    if (typeof item !== "object") continue;

    if (typeof item.data === "string" && item.data.startsWith("0x")) {
      return item.data;
    }

    queue.push(
      item.data,
      item.error,
      item.info,
      item.body,
      item.cause,
      item.receipt,
    );
    if (item.info?.error) queue.push(item.info.error);
  }

  return undefined;
}

function decodeErrorString(data) {
  if (!data?.startsWith("0x08c379a0")) return undefined;
  try {
    const [reason] = abiCoder.decode(["string"], `0x${data.slice(10)}`);
    return reason;
  } catch {
    return undefined;
  }
}

function getRevertReason(error) {
  if (isError(error, "CALL_EXCEPTION") && error.reason != null) {
    return error.reason;
  }
  return decodeErrorString(findRevertData(error));
}

function decodeRevertData(data) {
  if (data === "0x") return "empty revert data";

  const reason = decodeErrorString(data);
  if (reason !== undefined) return `Error("${reason}")`;

  if (data.startsWith("0x4e487b71")) {
    try {
      const [code] = abiCoder.decode(["uint256"], `0x${data.slice(10)}`);
      return `Panic(${code})`;
    } catch {
      // Keep the raw data in the diagnostic if the panic payload is malformed.
    }
  }

  return `custom/unknown error selector ${data.slice(0, 10)} data ${data}`;
}

function describeRevert(err) {
  const data = findRevertData(err);
  return data ? decodeRevertData(data) : undefined;
}

module.exports = { describeRevert, getRevertReason };
