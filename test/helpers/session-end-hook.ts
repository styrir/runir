import { spawn, type ChildProcess } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createServer, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import os from "node:os";
import path from "node:path";

const HOOK = path.join(os.homedir(), ".claude/hooks/runir-session-end.sh");

export const transcripts = path.resolve("test/fixtures/session-capture");

export async function startSessionEndHookFixture() {
  const home = mkdtempSync(path.join(os.tmpdir(), "runir-session-end-"));
  const workers = new Map<ChildProcess, Promise<unknown>>();
  const requests: Array<{ url: string; payload: Record<string, unknown> }> = [];
  const reply = (response: ServerResponse, status: number) => {
    response.writeHead(status, { "Content-Type": "application/json" });
    response.end(JSON.stringify({ ok: status === 200 }));
  };
  let endResponse = (response: ServerResponse) => reply(response, 200);
  const server = createServer(async (request, response) => {
    const chunks: Buffer[] = [];
    for await (const chunk of request) chunks.push(chunk);
    const url = request.url ?? "";
    requests.push({ url, payload: JSON.parse(Buffer.concat(chunks).toString("utf8")) });
    if (request.method === "POST" && url === "/hooks/capture") reply(response, 200);
    else if (request.method === "POST" && url === "/hooks/session-end") endResponse(response);
    else reply(response, 404);
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const baseUrl = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;

  return {
    home,
    requests,
    stateFile: path.join(home, "session-end-state.json"),
    workerLog: () => readFileSync(path.join(home, ".claude/state/runir/session-end.log"), "utf8"),
    failSessionEnd(status: number) {
      endResponse = (response) => reply(response, status);
    },
    holdSessionEnd(): Promise<ServerResponse> {
      return new Promise((resolve) => { endResponse = resolve; });
    },
    run(event: Record<string, unknown>) {
      const child = spawn("bash", [HOOK], {
        cwd: home,
        detached: true,
        // The worker redirects stdout/stderr. An inherited extra pipe keeps the
        // child close event pending until the worker and its children exit.
        stdio: ["pipe", "pipe", "pipe", "pipe"],
        env: {
          PATH: process.env.PATH,
          HOME: home,
          TMPDIR: home,
          STATE_DIR: home,
          RUNIR_USER_ID: "test-user",
          RUNIR_API_KEY: "test-hook-key",
          RUNIR_BASE: `${baseUrl}/unexpected-fallback`,
          RUNIR_CAPTURE_URL: `${baseUrl}/hooks/capture`,
          RUNIR_SESSION_END_URL: `${baseUrl}/hooks/session-end`,
          RUNIR_SPARSE_THRESHOLD: "0",
          RUNIR_CAPTURE_TIMEOUT: "1",
          RUNIR_SESSION_END_TIMEOUT: "3",
        },
      });
      let stdout = "";
      child.stdout.setEncoding("utf8");
      child.stdout.on("data", (text: string) => { stdout += text; });
      child.stderr.resume();
      const parent = Promise.all([once(child, "exit"), once(child.stdout, "end")]).then(([[status]]) => {
        if (status !== 0) throw new Error(`Session-end hook exited with status ${status}`);
        return stdout;
      });
      const closed = new Promise((resolve) => child.once("close", resolve));
      workers.set(child, closed);
      void closed.then(() => workers.delete(child));
      child.stdin.end(JSON.stringify({ cwd: home, hook_event_name: "Stop", ...event }));
      return { parent, finished: () => closed.then(() => parent) };
    },
    async close() {
      await Promise.all([...workers].map(async ([child, closed]) => {
        if (child.pid) {
          try { process.kill(-child.pid, "SIGKILL"); }
          catch (error) { if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error; }
        }
        await closed;
      }));
      const closed = new Promise<void>((resolve, reject) => {
        server.close((error) => { if (error) reject(error); else resolve(); });
      });
      server.closeAllConnections();
      await closed;
      rmSync(home, { recursive: true, force: true });
      const fallback = requests.find(({ url }) => url.startsWith("/unexpected-fallback"));
      if (fallback) throw new Error(`Hook used fallback endpoint: ${fallback.url}`);
    },
  };
}
