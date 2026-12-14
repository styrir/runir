import { execFileSync } from "node:child_process";
import { planServiceStorage } from "../src/storage/service-storage.ts";

function setup() {
  if (process.argv.length > 3 || (process.argv[2] && process.argv[2] !== "--fresh") || process.env.RUNIR_CONFIRM_FRESH) {
    throw Error("Use npm run setup [-- --fresh]. Remove RUNIR_CONFIRM_FRESH from persistent settings.");
  }
  if (process.argv[2] === "--fresh") process.env.RUNIR_CONFIRM_FRESH = "1";

  const { mode, source } = planServiceStorage();
  if (mode === "external") {
    if (source === "explicit") throw Error("Set SURREAL_URL and external credentials before setup.");
    console.log("External storage selected. Keep your SURREAL_* settings for npm start.");
    return;
  }
  if (!process.env.RUNIR_API_KEY?.trim()) throw Error("Set RUNIR_API_KEY before embedded setup.");
  console.log("SurrealDB 3.3.5 • Business Source License 1.1 • see docs/ops/storage-binding.md");
  // The application resolves one SDK under src. The external root lock stays unchanged.
  try {
    execFileSync(process.execPath, [process.env.npm_execpath, "ci", "--prefix", "src",
      "--ignore-scripts", "--no-audit", "--no-fund"], { stdio: "ignore" });
  } catch {
    throw Error("Embedded download or installation failed. Check npm registry access, cache and disk space, then retry setup.");
  }
  // Re-resolve the SDK in a clean process and recheck history before taking ownership.
  try {
    execFileSync(process.execPath, ["--import", "tsx/esm", "--input-type=module", "-e", `
      import { startStorage, db } from "./src/app/runtime.ts";
      await startStorage();
      await db.close();
    `], { stdio: "pipe", env: { ...process.env, RUNIR_STORAGE_MODE: "embedded" } });
  } catch (error) {
    const code = error.stderr?.toString().match(/^Error: (embedded_\w+|storage_\w+|bound_store_missing|ambiguous_install)\b/m)?.[1];
    throw Error(`${code ?? "embedded_setup_failed"}: stop other owners and check the engine, service home and binding in docs/ops/storage-binding.md`, { cause: error });
  }
  console.log("Embedded storage verified. Run npm start with the same service home.");
}

try {
  setup();
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
