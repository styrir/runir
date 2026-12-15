// OM-6 live smoke: runir_recall tool against a live service with a real semiote id.
// Required: RUNIR_USER_ID, RUNIR_ENV_FILE (the .env holding RUNIR_API_KEY) and
// RUNIR_SMOKE_MEMORY_ID (a memory id that user owns).
// Optional: RUNIR_BASE (default http://127.0.0.1:7700), RUNIR_SMOKE_CWD (default: current directory).
for (const name of ["RUNIR_USER_ID", "RUNIR_ENV_FILE", "RUNIR_SMOKE_MEMORY_ID"]) {
  if (!process.env[name]) {
    console.error(`${name} is required`);
    process.exit(2);
  }
}
process.env.RUNIR_BASE ||= "http://127.0.0.1:7700";
delete process.env.RUNIR_API_KEY;

const { default: runirMemory } = await import("./runir-memory-bundle.mjs?om6live=1");

const tools = new Map();
const messages = [];
runirMemory({
  on: () => {},
  registerCommand: () => {},
  registerTool: (tool) => tools.set(tool.name, tool),
  sendMessage: (msg) => messages.push(msg),
});

const ctx = {
  cwd: process.env.RUNIR_SMOKE_CWD ?? process.cwd(),
  mode: "print",
  sessionManager: { getSessionFile: () => "/x/om6-live.jsonl", getBranch: () => [] },
  ui: { setStatus: () => {}, theme: undefined },
  getContextUsage: () => undefined,
};

const REAL_ID = process.env.RUNIR_SMOKE_MEMORY_ID;
const t0 = Date.now();
const result = await tools
  .get("runir_recall")
  .execute("live1", { id: `semiote:${REAL_ID}`, lineage: true }, undefined, undefined, ctx);
console.log(`── runir_recall (${Date.now() - t0}ms) ──`);
console.log(result.content[0].text.split("\n").slice(0, 14).join("\n"));
console.log("...");
console.log(`text length: ${result.content[0].text.length}`);

// unknown id → honest not-found, no throw
const missing = await tools
  .get("runir_recall")
  .execute("live2", { id: "00000000-0000-0000-0000-000000000000" }, undefined, undefined, ctx);
console.log(`\n── unknown id ── ${missing.content[0].text.split("\n")[0]}`);
