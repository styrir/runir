import { existsSync, readFileSync } from "node:fs";
import { Surreal } from "surrealdb";

// Private flat install only: all stores and typed query values must share one SDK.
export async function privateEngine() {
  const modules = new URL("../../node_modules/", import.meta.url);
  for (const [name, pin] of Object.entries({
    surrealdb: "2.2.2", "@surrealdb/node": "3.2.0", "@surrealdb/node-native": "3.3.5",
    "@surrealdb/node-native-darwin-arm64": "3.3.5",
  })) {
    const pkg = new URL(name + "/", modules);
    if (!import.meta.resolve(name).startsWith(pkg.href) || existsSync(new URL("node_modules", pkg)) ||
        JSON.parse(readFileSync(new URL("package.json", pkg), "utf8")).version !== pin) throw Error("embedded_pin_mismatch");
  }
  if (process.env.NAPI_RS_NATIVE_LIBRARY_PATH) throw Error("embedded_pin_mismatch");
  const { createNodeEngines, engineVersion } = await import("@surrealdb/node");
  if (engineVersion() !== "3.3.5") throw Error("embedded_pin_mismatch");
  return new Surreal({ engines: createNodeEngines() });
}
