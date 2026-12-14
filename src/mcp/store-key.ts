import { readFileSync } from "node:fs";

// Credential separation applies even when the store tenant is absent.
export function resolveStoreApiKey(env: NodeJS.ProcessEnv): string | undefined {
  const direct = env.RUNIR_API_KEY?.trim();
  if (direct) return direct;
  const filePath = env.RUNIR_ENV_FILE?.trim();
  if (!filePath) return undefined;
  try {
    const prefix = "RUNIR_API_KEY=";
    for (const line of readFileSync(filePath, "utf8").split(/\r?\n/)) {
      const trimmed = line.trim();
      if (!trimmed || trimmed.startsWith("#") || !trimmed.startsWith(prefix)) {
        continue;
      }
      const raw = trimmed.slice(prefix.length).trim();
      const unquoted = raw.match(/^(["'])(.*)\1$/)?.[2] ?? raw;
      return unquoted.trim() || undefined;
    }
  } catch {
    // Missing file is a normal miss when RUNIR_ENV_FILE is set incorrectly.
    return undefined;
  }
  return undefined;
}
