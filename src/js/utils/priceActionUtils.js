const legacyBaseMismatch = (error) =>
  error?.message?.startsWith("Legacy ") &&
  error.message.includes(" only supports ");

const runForBases = async ({
  bases,
  options,
  actionName,
  fn,
  continueOnError = false,
  skippedBases = [],
}) => {
  const results = [];
  const failures = [];
  for (const base of bases) {
    try {
      console.log(`${actionName} for ${options.armName} ARM ${base}`);
      results.push(
        await fn({
          ...options,
          base,
        }),
      );
    } catch (error) {
      if (legacyBaseMismatch(error)) {
        console.log(`Skipping ${base}: ${error.message}`);
        continue;
      }
      if (!continueOnError && skippedBases.length === 0) throw error;
      const message = `${actionName} for ${base} failed: ${error?.message ?? String(error)}`;
      console.error(message);
      failures.push(new Error(message, { cause: error }));
    }
  }
  const messages = [];
  if (failures.length > 0)
    messages.push(`failed for ${failures.length} base(s)`);
  if (skippedBases.length > 0) {
    const message = `skipped unsupported registered bases: ${skippedBases.join(", ")}`;
    messages.push(message);
    failures.push(new Error(message));
  }
  if (failures.length > 0)
    throw new AggregateError(
      failures,
      `${actionName} ${messages.join(" and ")}`,
    );
  return results;
};

const setPricesForBases = async ({ setPrices, bases, options }) =>
  runForBases({
    bases,
    options,
    actionName: "Setting prices",
    fn: (baseOptions) =>
      setPrices({
        ...options,
        base: baseOptions.base,
      }),
  });

module.exports = {
  runForBases,
  setPricesForBases,
};
