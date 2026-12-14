import { createHash } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { Surreal } from "surrealdb";

// One SDK for all typed values. Isolated rehearsals install the same pins at the root.
export async function privateEngine() {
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
    surrealdb: "2.2.2", "@surrealdb/node": "3.2.0", "@surrealdb/node-native": "3.3.5",
    "@surrealdb/node-native-darwin-arm64": "3.3.5",
  })) {
    const pkg = new URL(name + "/", modules);
    if (!import.meta.resolve(name).startsWith(pkg.href) || existsSync(new URL("node_modules", pkg)) ||
        JSON.parse(readFileSync(new URL("package.json", pkg), "utf8")).version !== pin) throw Error("embedded_pin_mismatch");
  }
  if (process.env.NAPI_RS_NATIVE_LIBRARY_PATH || process.env.NAPI_RS_FORCE_WASI || process.env.NAPI_RS_WASI_FLAVOR) throw Error("embedded_pin_mismatch");
  const platform = new URL("@surrealdb/node-native-darwin-arm64/", modules);
  const digest = name => createHash("sha256").update(readFileSync(new URL(name, platform))).digest("hex");
  if (digest("LICENSE") !== "98a94ac615f88370865016487b436fa404560910bd329794ed7502277a94b805" ||
      digest("surrealdb-node.darwin-arm64.node") !== "51056a3eebcc453095921d16d1c9e8f19bbe7598f15a4091afd6863649e84441") {
    throw Error("embedded_pin_mismatch");
  }
  const { createNodeEngines, engineVersion } = await import("@surrealdb/node");
  if (engineVersion() !== "3.3.5") throw Error("embedded_pin_mismatch");
  return new Surreal({ engines: createNodeEngines() });
}
