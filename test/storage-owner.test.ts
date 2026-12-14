import { once } from "node:events";
import { spawn } from "node:child_process";
import { constants, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, unlinkSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { expect, it, vi } from "vitest";
import { openServiceStorage } from "../src/storage/service-storage.js";

// Worker-local process.env is not necessarily the environment used by os.homedir().
let home: string;
vi.mock("node:os", async (load) => ({ ...await load<typeof import("node:os")>(), homedir: () => home }));

it("binds legacy external startup and refuses lost identity without installing an addon", async () => {
  const probe = createServer().listen(0, "127.0.0.1");
  await once(probe, "listening");
  const address = probe.address();
  probe.close();
  await once(probe, "close");
  if (!address || typeof address === "string") throw Error("no test port");
  const endpoint = `127.0.0.1:${address.port}`;
  const config = { url: `http://${endpoint}`, username: "root", password: "synthetic", namespace: "probe", database: "probe" };
  const sandbox = mkdtempSync(join(tmpdir(), "storage-owner-"));
  home = sandbox;
  const server = spawn("surreal", ["start", "--bind", endpoint, "--user", "root", "--pass", config.password, "memory"],
    { env: { HOME: home, PATH: process.env.PATH }, timeout: 30_000, killSignal: "SIGKILL" });
  const exit = once(server, "exit");
  try {
    vi.stubEnv("SURREAL_URL", config.url).stubEnv("RUNIR_STORAGE_MODE", undefined).stubEnv("RUNIR_CONFIRM_FRESH", undefined);
    let log = "";
    for await (const chunk of server.stdout.iterator({ destroyOnReturn: false })) {
      log += chunk;
      if (log.includes(`Started web server on ${endpoint}`)) break;
    }
    expect(log).toContain(`Started web server on ${endpoint}`);
    const db = await openServiceStorage(config);
    await db.close();
    const file = join(home, ".runir-storage", "binding.json");
    expect(readFileSync(file, "utf8")).not.toContain(config.password);
    home = join(sandbox, "second");
    mkdirSync(home);
    const second = join(home, ".runir-storage");
    await expect(openServiceStorage(config)).rejects.toThrow("storage_binding_unconfirmed");
    expect(existsSync(second)).toBe(false);
    mkdirSync(second, { mode: 0o700 });
    copyFileSync(file, join(second, "binding.json"), constants.COPYFILE_EXCL);
    await (await openServiceStorage(config)).close();
    home = sandbox;
    vi.stubEnv("SURREAL_URL", undefined);
    await expect(openServiceStorage({ ...config, database: "other" })).rejects.toThrow("storage_conflict");
    vi.stubEnv("RUNIR_STORAGE_MODE", "embedded");
    await expect(openServiceStorage(config)).rejects.toThrow("storage_conflict");
    vi.stubEnv("RUNIR_STORAGE_MODE", undefined);
    const reopened = await openServiceStorage(config);
    try { await reopened.query("DELETE runir_binding:owner;"); } finally { await reopened.close(); }
    await expect(openServiceStorage(config)).rejects.toThrow("bound_store_missing");
    unlinkSync(file);
    await expect(openServiceStorage(config)).rejects.toThrow("ambiguous_install");
  } finally {
    vi.unstubAllEnvs();
    server.kill("SIGKILL");
    await exit;
    rmSync(sandbox, { recursive: true, force: true });
  }
});
