type Observation = {
  operation: "assemble" | "deliver";
  outcome: "ok" | "empty" | "denied" | "unavailable" | "invalid";
  elapsedMs: number;
  truncated: boolean;
};

// Service-local event counts, not a request trace. Never retain observations
// or introduce per-principal dimensions, even as hashed labels.
export function createContextDiagnostics() {
  const operations = { assemble: 0, deliver: 0 };
  const outcomes = { ok: 0, empty: 0, denied: 0, unavailable: 0, invalid: 0 };
  const latencyMs = { upTo100: 0, upTo500: 0, upTo2000: 0, over2000: 0 };
  let truncations = 0;

  function observe({ operation, outcome, elapsedMs, truncated }: Observation) {
    if (
      typeof operation !== "string" || !Object.hasOwn(operations, operation) ||
      typeof outcome !== "string" || !Object.hasOwn(outcomes, outcome) ||
      !Number.isFinite(elapsedMs) || elapsedMs < 0 ||
      typeof truncated !== "boolean"
    ) return;

    operations[operation]++;
    outcomes[outcome]++;
    if (elapsedMs <= 100) latencyMs.upTo100++;
    else if (elapsedMs <= 500) latencyMs.upTo500++;
    else if (elapsedMs <= 2000) latencyMs.upTo2000++;
    else latencyMs.over2000++;
    if (truncated) truncations++;
  }

  function snapshot() {
    return {
      operations: { ...operations },
      outcomes: { ...outcomes },
      latencyMs: { ...latencyMs },
      truncations,
    };
  }

  return { observe, snapshot };
}
