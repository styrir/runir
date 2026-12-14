import { createHash } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { Surreal } from "surrealdb";

// One SDK for all typed values. Isolated rehearsals install the same pins at the root.
export async function privateEngine() {
  if (process.env.SURREAL_EXPERIMENTAL_UPGRADE_FROM_3X) throw Error("Remove SURREAL_EXPERIMENTAL_UPGRADE_FROM_3X. Use an isolated export and restore instead.");
  try {
    return await loadEngine();
  } catch {
    throw Error("embedded_pin_mismatch: stop the service and rerun npm run setup with the original home and pinned runtime");
  }
}

async function loadEngine() {
  const local = new URL("../node_modules/", import.meta.url);
  const modules = existsSync(local) ? local : new URL("../../node_modules/", import.meta.url);
  for (const [name, pin] of Object.entries({
    surrealdb: "2.2.2", "@surrealdb/node": "3.2.0", "@surrealdb/node-native": "4.1.0",
    "@surrealdb/node-native-darwin-arm64": "4.1.0",
  })) {
    const pkg = new URL(name + "/", modules);
    if (!import.meta.resolve(name).startsWith(pkg.href) || existsSync(new URL("node_modules", pkg)) ||
        JSON.parse(readFileSync(new URL("package.json", pkg), "utf8")).version !== pin) throw Error("embedded_pin_mismatch");
  }
  if (process.env.NAPI_RS_NATIVE_LIBRARY_PATH || process.env.NAPI_RS_FORCE_WASI || process.env.NAPI_RS_WASI_FLAVOR) throw Error("embedded_pin_mismatch");
  const platform = new URL("@surrealdb/node-native-darwin-arm64/", modules);
  const digest = name => createHash("sha256").update(readFileSync(new URL(name, platform))).digest("hex");
  if (digest("LICENSE") !== "c6ced847ed26f18394b2bfdd73909f50b0a394d639305d592136014a5e6d262a" ||
      digest("surrealdb-node.darwin-arm64.node") !== "7172d4ce821c49b8e099595a0bb48ca56f02e14777753e31857e06274b1ed904") {
    throw Error("embedded_pin_mismatch");
  }
  const { createNodeEngines, engineVersion } = await import("@surrealdb/node");
  if (engineVersion() !== "4.1.0") throw Error("embedded_pin_mismatch");
  return new Surreal({ engines: createNodeEngines() });
}
