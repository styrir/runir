import { spawn, spawnSync } from "node:child_process";
import { createServer } from "node:net";
import { cp, mkdtemp, mkdir, writeFile, rm, readFile } from "node:fs/promises";
import * as path from "node:path";
import * as os from "node:os";
import { folderProjectKey, makeGitFolderFixture, waitForBody } from "./hook-contract-git-fixture.js";

type HookName = string;

type HookRun = {
  code: number | null;
  stdout: string;
  stderr: string;
};

type CapturedRequest = {
  authorization: string;
  contentType: string;
  bodyRaw: string;
  bodyJson: any;
};

type HookReport = {
  hook: HookName;
  sentPayload: any;
  responseShape: any;
  pass: boolean;
  checks: string[];
  errors: string[];
};

type HookSummary = {
  passed: number;
  failed: number;
  reports: HookReport[];
  notes: string[];
};

async function allocatePort(): Promise<number> {
  return await new Promise<number>((resolve, reject) => {
    const srv = createServer();
    srv.on("error", reject);
    srv.listen(0, "127.0.0.1", () => {
      const addr = srv.address();
      if (!addr || typeof addr === "string") {
        reject(new Error("failed to allocate ephemeral port"));
        return;
      }
      const port = addr.port;
      srv.close((err) => (err ? reject(err) : resolve(port)));
    });
  });
}

async function waitForPort(port: number, timeoutMs = 5000): Promise<void> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    try {
      await new Promise<void>((resolve, reject) => {
        const sock = createServer();
        sock.once("error", reject);
        sock.listen(port, "127.0.0.1", () => {
          sock.close(() => resolve());
        });
      });
      // If we can bind, server isn't up yet.
      await new Promise((r) => setTimeout(r, 40));
    } catch {
      // bind failed -> port in use -> server likely up
      return;
    }
  }
  throw new Error(`mock server did not start on port ${port} within ${timeoutMs}ms`);
}

function startMockServer(mockScript: string, port: number) {
  const proc = spawn("python3", [mockScript, String(port)], {
    env: {
      ...process.env,
      MOCK_STATUS: "200",
      MOCK_BODY: '{"prependContext":"hello"}',
    },
    stdio: ["ignore", "ignore", "pipe"],
  });

  let pendingAuth = "";
  let pendingContentType = "";
  const requests: CapturedRequest[] = [];

  proc.stderr.setEncoding("utf8");
  proc.stderr.on("data", (chunk: string) => {
    for (const rawLine of chunk.split(/\r?\n/)) {
      const line = rawLine.trim();
      if (!line) continue;
      if (line.startsWith("Authorization:")) {
        pendingAuth = line.slice("Authorization:".length).trim();
      } else if (line.startsWith("Content-Type:")) {
        pendingContentType = line.slice("Content-Type:".length).trim();
      } else if (line.startsWith("Body:")) {
        const bodyRaw = line.slice("Body:".length).trim();
        let bodyJson: any = null;
        try {
          bodyJson = JSON.parse(bodyRaw);
        } catch {
          bodyJson = null;
        }
        requests.push({
          authorization: pendingAuth,
          contentType: pendingContentType,
          bodyRaw,
          bodyJson,
        });
        pendingAuth = "";
        pendingContentType = "";
      }
    }
  });

  return {
    proc,
    requests,
    async stop() {
      if (proc.killed) return;
      proc.kill("SIGTERM");
      await new Promise<void>((resolve) => {
        const timer = setTimeout(() => {
          if (!proc.killed) proc.kill("SIGKILL");
          resolve();
        }, 1200);
        proc.once("exit", () => {
          clearTimeout(timer);
          resolve();
        });
      });
    },
  };
}

async function waitForRequestCount(requests: CapturedRequest[], count: number, timeoutMs = 6000): Promise<void> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    if (requests.length >= count) return;
    await new Promise((r) => setTimeout(r, 50));
  }
  throw new Error(`timed out waiting for request #${count}; saw ${requests.length}`);
}

async function runHook(hookPath: string, input: unknown, env: Record<string, string>, timeoutMs = 8000): Promise<HookRun> {
  return await new Promise<HookRun>((resolve, reject) => {
    const child = spawn("bash", [hookPath], {
      env: { ...process.env, ...env },
      stdio: ["pipe", "pipe", "pipe"],
    });

    let stdout = "";
    let stderr = "";
    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", (c: string) => (stdout += c));
    child.stderr.on("data", (c: string) => (stderr += c));
    child.on("error", reject);

    const timer = setTimeout(() => {
      child.kill("SIGKILL");
      reject(new Error(`hook timed out: ${hookPath}`));
    }, timeoutMs);

    child.on("close", (code) => {
      clearTimeout(timer);
      resolve({ code, stdout, stderr });
    });

    child.stdin.write(JSON.stringify(input));
    child.stdin.end();
  });
}

function assertCheck(condition: boolean, okLabel: string, errLabel: string, report: HookReport) {
  if (condition) report.checks.push(okLabel);
  else report.errors.push(errLabel);
}

function parseJsonSafe(raw: string): any {
  try {
    return JSON.parse(raw);
  } catch {
    return null;
  }
}

function readArg(prefix: string): string | null {
  return process.argv.find((arg) => arg.startsWith(prefix))?.slice(prefix.length) ?? null;
}

function hasFlag(flag: string): boolean {
  return process.argv.includes(flag);
}

function resolveMarkdownPath(repoRoot: string, stem: string): string | null {
  const explicitPath = readArg("--markdown-out=");
  if (explicitPath) {
    return path.isAbsolute(explicitPath) ? explicitPath : path.join(repoRoot, explicitPath);
  }

  if (!hasFlag("--markdown")) return null;

  const timestamp = new Date().toISOString().replace(/:/g, "-").replace(/\.\d{3}Z$/, "Z");
  return path.join(repoRoot, ".styrir/analysis/testing", `${stem}-${timestamp}.md`);
}

function renderJson(value: unknown): string {
  return JSON.stringify(value ?? null, null, 2);
}

function toMarkdown(summary: HookSummary): string {
  const lines: string[] = [
    "# ClaudeCode Hook Contract Report",
    "",
    `- generatedAt: ${new Date().toISOString()}`,
    `- passed: ${summary.passed}`,
    `- failed: ${summary.failed}`,
    "",
    "## Notes",
    ...summary.notes.map((note) => `- ${note}`),
    "",
    "## Hook checks",
    "",
  ];

  for (const report of summary.reports) {
    lines.push(`### ${report.hook} — ${report.pass ? "✅ PASS" : "❌ FAIL"}`);
    lines.push("");
    lines.push("#### Checks");
    for (const check of report.checks) lines.push(`- ✅ ${check}`);
    if (report.errors.length > 0) {
      lines.push("#### Errors");
      for (const err of report.errors) lines.push(`- ❌ ${err}`);
    }
    lines.push("");
    lines.push("#### Sent payload");
    lines.push("```json");
    lines.push(renderJson(report.sentPayload));
    lines.push("```");
    lines.push("");
    lines.push("#### Response shape");
    lines.push("```json");
    lines.push(renderJson(report.responseShape));
    lines.push("```");
    lines.push("");
  }

  return lines.join("\n");
}

async function maybeWriteMarkdownReport(repoRoot: string, summary: HookSummary): Promise<string | null> {
  const markdownPath = resolveMarkdownPath(repoRoot, "hook-contract-report-claudecode");
  if (!markdownPath) return null;
  await mkdir(path.dirname(markdownPath), { recursive: true });
  await writeFile(markdownPath, toMarkdown(summary), "utf8");
  return markdownPath;
}

async function main() {
  const repoRoot = process.cwd();
  const pluginSourceRoot = path.join(repoRoot, "plugins/runir-claudecode");

  const tmpHome = await mkdtemp(path.join(os.tmpdir(), "runir-claude-hook-contract-"));
  const installedPluginRoot = path.join(tmpHome, "installed/runir-claudecode");
  const tmpStateDir = path.join(tmpHome, ".claude/state/runir");
  await mkdir(tmpStateDir, { recursive: true });
  await cp(pluginSourceRoot, installedPluginRoot, {
    recursive: true,
    filter: (src) => !src.includes("__pycache__") && !src.endsWith(".pyc") && !src.endsWith(".DS_Store"),
  });

  const mockScript = path.join(installedPluginRoot, "hooks/test/mock_runir.py");

  const transcriptPath = path.join(tmpHome, "session.jsonl");
  const lines = [
    JSON.stringify({
      type: "user",
      message: { role: "user", content: "User says hello" },
      timestamp: "2026-04-20T10:00:00Z",
    }),
    JSON.stringify({
      type: "assistant",
      message: { role: "assistant", content: [{ type: "text", text: "Assistant says hi" }] },
      timestamp: "2026-04-20T10:00:05Z",
    }),
  ];
  await writeFile(transcriptPath, `${lines.join("\n")}\n`, "utf8");

  const openerHook = path.join(installedPluginRoot, "hooks/runir-opener.sh");
  const recallHook = path.join(installedPluginRoot, "hooks/runir-recall.sh");
  const captureHook = path.join(installedPluginRoot, "hooks/runir-capture.sh");
  const sessionEndHook = path.join(installedPluginRoot, "hooks/runir-session-end.sh");
  const hookManifest = JSON.parse(await readFile(path.join(installedPluginRoot, "hooks/hooks.json"), "utf8"));
  const hookCommands = Object.values<any>(hookManifest.hooks ?? {}).flatMap((groups: any[]) =>
    groups.flatMap((group) => (group?.hooks ?? []).map((hook: any) => hook.command))
  );

  const port = await allocatePort();
  const mock = startMockServer(mockScript, port);
  try {
    await waitForPort(port);

    const hookToken = `rhk_${"a".repeat(64)}`;
    const baseEnv = {
      HOME: tmpHome,
      RUNIR_USER_ID: "contract-user",
      RUNIR_HOOK_TOKEN: hookToken,
      RUNIR_CLIENT: "claudecode-contract-test",
      RUNIR_DEBUG: "1",
      RUNIR_RECALL_URL: `http://127.0.0.1:${port}/hooks/recall`,
      RUNIR_OPENER_URL: `http://127.0.0.1:${port}/hooks/recall`,
      RUNIR_CAPTURE_URL: `http://127.0.0.1:${port}/hooks/capture`,
      RUNIR_SESSION_END_URL: `http://127.0.0.1:${port}/hooks/session-end`,
      RUNIR_RECALL_TIMEOUT: "5",
      RUNIR_OPENER_TIMEOUT: "5",
      RUNIR_CAPTURE_TIMEOUT: "5",
      RUNIR_SESSION_END_TIMEOUT: "5",
      STATE_DIR: tmpStateDir,
      CLAUDE_PLUGIN_ROOT: installedPluginRoot,
    };

    const reports: HookReport[] = [];

    // 1a) opener on fresh startup — skips redundant retired opener HTTP call
    {
      const beforeCount = mock.requests.length;
      const run = await runHook(openerHook, {
        session_id: "sess-contract-startup",
        transcript_path: transcriptPath,
        cwd: "/tmp/contract-project",
        source: "startup",
      }, baseEnv);

      const report: HookReport = {
        hook: "SessionStart/opener (startup)",
        sentPayload: { requestDelta: mock.requests.length - beforeCount },
        responseShape: { stdout: run.stdout.trim() },
        pass: true,
        checks: [],
        errors: [],
      };

      assertCheck(run.code === 0, "exit code 0", `non-zero exit code: ${run.code}`, report);
      assertCheck(run.stdout.trim() === "", "no hook output on startup", `unexpected stdout: ${run.stdout.trim()}`, report);
      assertCheck(
        mock.requests.length === beforeCount,
        "fresh startup sends 0 /hooks/recall opener calls",
        `expected 0 HTTP calls on startup, got ${mock.requests.length - beforeCount}`,
        report,
      );

      report.pass = report.errors.length === 0;
      reports.push(report);
    }

    // 1b) opener on resume — still reactivates closed session
    {
      const beforeCount = mock.requests.length;
      const run = await runHook(openerHook, {
        session_id: "sess-contract-1",
        transcript_path: transcriptPath,
        cwd: "/tmp/contract-project",
        source: "resume",
      }, baseEnv);
      await waitForRequestCount(mock.requests, beforeCount + 1);
      const sent = mock.requests[beforeCount]!;
      const response = parseJsonSafe(run.stdout.trim());

      const report: HookReport = {
        hook: "SessionStart/opener (resume)",
        sentPayload: sent.bodyJson,
        responseShape: response,
        pass: true,
        checks: [],
        errors: [],
      };

      assertCheck(run.code === 0, "exit code 0", `non-zero exit code: ${run.code}`, report);
      assertCheck(sent.authorization === `Bearer ${hookToken}`, "Authorization bearer present", `bad Authorization: ${sent.authorization}`, report);
      assertCheck(sent.contentType.toLowerCase() === "application/json", "Content-Type application/json", `bad Content-Type: ${sent.contentType}`, report);
      assertCheck(sent.bodyJson?.sessionKind === "opener", "sessionKind opener", "missing/invalid sessionKind", report);
      assertCheck(sent.bodyJson?.resumeReason === "resume", "resumeReason resume", `bad resumeReason: ${sent.bodyJson?.resumeReason}`, report);
      assertCheck(sent.bodyJson?.sessionId === "sess-contract-1", "sessionId included", "missing sessionId", report);
      assertCheck(sent.bodyJson?.path === "/tmp/contract-project", "path included", "missing path", report);
      assertCheck(response?.hookSpecificOutput?.hookEventName === "SessionStart", "SessionStart hook output shape", "bad SessionStart hook output", report);
      assertCheck(response?.hookSpecificOutput?.additionalContext === "hello", "additionalContext injected", "missing additionalContext from opener", report);
      assertCheck(
        hookCommands.includes("${CLAUDE_PLUGIN_ROOT}/hooks/runir-opener.sh"),
        "hook manifest uses CLAUDE_PLUGIN_ROOT",
        "hook manifest does not use CLAUDE_PLUGIN_ROOT for opener",
        report
      );

      report.pass = report.errors.length === 0;
      reports.push(report);
    }

    // 2) recall + same-turn duplicate suppression + next-turn reset after Stop
    {
      const beforeCount = mock.requests.length;
      const run = await runHook(recallHook, {
        prompt: "What should I do next?",
        session_id: "sess-contract-1",
        transcript_path: transcriptPath,
        cwd: "/tmp/contract-project",
      }, baseEnv);
      await waitForRequestCount(mock.requests, beforeCount + 1);
      const sent = mock.requests[beforeCount]!;
      const response = parseJsonSafe(run.stdout.trim());

      // Same-turn duplicate fire (same session_id + normalized prompt before Stop) must send 0 extra calls and empty stdout
      const dupRun = await runHook(recallHook, {
        prompt: "  What   should I do next?  ",
        session_id: "sess-contract-1",
        transcript_path: transcriptPath,
        cwd: "/tmp/contract-project",
      }, baseEnv);
      const afterDupCount = mock.requests.length;

      // Distinct prompt in the same session still recalls normally
      const diffRun = await runHook(recallHook, {
        prompt: "Check staging deployment status.",
        session_id: "sess-contract-1",
        transcript_path: transcriptPath,
        cwd: "/tmp/contract-project",
      }, baseEnv);
      await waitForRequestCount(mock.requests, beforeCount + 2);
      const afterDiffCount = mock.requests.length;

      // Invalid RUNIR_RECALL_DEDUP_WINDOW_MS fails open (never suppresses recall) and =0 disables dedup
      const badEnvRun = await runHook(recallHook, {
        prompt: "Fail-open recall check.",
        session_id: "sess-contract-badenv",
        transcript_path: transcriptPath,
        cwd: "/tmp/contract-project",
      }, { ...baseEnv, RUNIR_RECALL_DEDUP_WINDOW_MS: "invalid-window" });
      await waitForRequestCount(mock.requests, beforeCount + 3);
      const zeroWindowRun = await runHook(recallHook, {
        prompt: "Check staging deployment status.",
        session_id: "sess-contract-1",
        transcript_path: transcriptPath,
        cwd: "/tmp/contract-project",
      }, { ...baseEnv, RUNIR_RECALL_DEDUP_WINDOW_MS: "0" });
      await waitForRequestCount(mock.requests, beforeCount + 4);
      const afterZeroWindowCount = mock.requests.length;

      // Interrupted turn (no Stop): same prompt suppressed inside window, recalls cleanly after latch ts_ms expires
      const intEnv = { ...baseEnv, RUNIR_RECALL_DEDUP_WINDOW_MS: "15000" };
      const intRun1 = await runHook(recallHook, {
        prompt: "Interrupted turn check.",
        session_id: "sess-contract-interrupt",
        transcript_path: transcriptPath,
        cwd: "/tmp/contract-project",
      }, intEnv);
      await waitForRequestCount(mock.requests, beforeCount + 5);
      const intDupRun = await runHook(recallHook, {
        prompt: "Interrupted turn check.",
        session_id: "sess-contract-interrupt",
        transcript_path: transcriptPath,
        cwd: "/tmp/contract-project",
      }, intEnv);
      const afterInterruptDupCount = mock.requests.length;
      const recallStatePath = path.join(tmpStateDir, "recall-turn-state.json");
      const recallState = JSON.parse(await readFile(recallStatePath, "utf8"));
      recallState.sessions["sess-contract-interrupt"].ts_ms -= 20_000;
      await writeFile(recallStatePath, JSON.stringify(recallState), "utf8");
      const intRun2 = await runHook(recallHook, {
        prompt: "Interrupted turn check.",
        session_id: "sess-contract-interrupt",
        transcript_path: transcriptPath,
        cwd: "/tmp/contract-project",
      }, intEnv);
      await waitForRequestCount(mock.requests, beforeCount + 6);
      const afterInterruptExpiryCount = mock.requests.length;

      const report: HookReport = {
        hook: "UserPromptSubmit/recall",
        sentPayload: sent.bodyJson,
        responseShape: response,
        pass: true,
        checks: [],
        errors: [],
      };

      assertCheck(run.code === 0, "exit code 0", `non-zero exit code: ${run.code}`, report);
      assertCheck(sent.authorization === `Bearer ${hookToken}`, "Authorization bearer present", `bad Authorization: ${sent.authorization}`, report);
      assertCheck(sent.bodyJson?.prompt === "What should I do next?", "prompt forwarded", "prompt not forwarded", report);
      assertCheck(sent.bodyJson?.sessionId === "sess-contract-1", "sessionId forwarded", "sessionId not forwarded", report);
      assertCheck(sent.bodyJson?.path === "/tmp/contract-project", "path forwarded", `path not forwarded correctly: ${sent.bodyJson?.path}`, report);
      assertCheck(response?.hookSpecificOutput?.hookEventName === "UserPromptSubmit", "UserPromptSubmit hook output shape", "bad UserPromptSubmit hook output", report);
      assertCheck(response?.hookSpecificOutput?.additionalContext === "hello", "additionalContext injected", "missing additionalContext from recall", report);
      assertCheck(dupRun.code === 0 && dupRun.stdout.trim() === "", "same-turn duplicate emits no duplicate payload", `duplicate stdout: ${dupRun.stdout.trim()}`, report);
      assertCheck(
        afterDupCount === beforeCount + 1,
        "same-turn duplicate makes 0 redundant HTTP calls",
        `expected request count ${beforeCount + 1} after duplicate, got ${afterDupCount}`,
        report,
      );
      assertCheck(
        diffRun.code === 0 && afterDiffCount === beforeCount + 2,
        "distinct prompt in same session still recalls",
        `expected request count ${beforeCount + 2} after distinct prompt, got ${afterDiffCount}`,
        report,
      );
      assertCheck(
        badEnvRun.code === 0 && badEnvRun.stdout.includes("hello"),
        "invalid RUNIR_RECALL_DEDUP_WINDOW_MS fails open",
        `bad env recall failed: ${badEnvRun.stdout}`,
        report,
      );
      assertCheck(
        zeroWindowRun.code === 0 && afterZeroWindowCount === beforeCount + 4,
        "RUNIR_RECALL_DEDUP_WINDOW_MS=0 disables dedup cleanly",
        `expected request count ${beforeCount + 4} with window=0, got ${afterZeroWindowCount}`,
        report,
      );
      assertCheck(
        intDupRun.code === 0 && intDupRun.stdout.trim() === "" && afterInterruptDupCount === beforeCount + 5,
        "interrupted turn (no Stop) suppresses duplicate inside active window",
        `expected request count ${beforeCount + 5} inside interrupt window, got ${afterInterruptDupCount}`,
        report,
      );
      assertCheck(
        intRun1.code === 0 && intRun2.code === 0 && intRun2.stdout.includes("hello") && afterInterruptExpiryCount === beforeCount + 6,
        "interrupted turn (no Stop) recalls same prompt after dedup window expires",
        `expected request count ${beforeCount + 6} after interrupt window expiry, got ${afterInterruptExpiryCount}`,
        report,
      );

      report.pass = report.errors.length === 0;
      reports.push(report);
    }

    // 3) capture (fire-and-forget) + clears same-turn latch so next turn can repeat a prompt
    {
      const beforeCaptureCount = mock.requests.length;
      const run = await runHook(captureHook, {
        session_id: "sess-contract-1",
        transcript_path: transcriptPath,
        cwd: "/tmp/contract-project",
        hook_event_name: "Stop",
        stop_hook_active: true,
        last_assistant_message: null,
      }, baseEnv);
      await waitForRequestCount(mock.requests, beforeCaptureCount + 1);
      const sent = mock.requests[beforeCaptureCount]!;

      // Repeat the exact last prompt of sess-contract-1 after Stop — must recall again
      const afterStopBeforeRecall = mock.requests.length;
      const repeatAfterStop = await runHook(recallHook, {
        prompt: "Check staging deployment status.",
        session_id: "sess-contract-1",
        transcript_path: transcriptPath,
        cwd: "/tmp/contract-project",
      }, baseEnv);
      await waitForRequestCount(mock.requests, afterStopBeforeRecall + 1);

      const report: HookReport = {
        hook: "Stop/capture",
        sentPayload: sent.bodyJson,
        responseShape: { stdout: run.stdout.trim() },
        pass: true,
        checks: [],
        errors: [],
      };

      assertCheck(run.code === 0, "exit code 0", `non-zero exit code: ${run.code}`, report);
      assertCheck(run.stdout.trim() === "", "no hook output (expected)", `unexpected stdout: ${run.stdout.trim()}`, report);
      assertCheck(sent.authorization === `Bearer ${hookToken}`, "Authorization bearer present", `bad Authorization: ${sent.authorization}`, report);
      assertCheck(Array.isArray(sent.bodyJson?.messages) && sent.bodyJson.messages.length === 2, "incremental messages captured", "capture did not send 2 messages", report);
      assertCheck(sent.bodyJson?.sessionId === "sess-contract-1", "sessionId included", "missing sessionId", report);
      assertCheck(sent.bodyJson?.path === "/tmp/contract-project", "path included", "missing path", report);
      assertCheck(
        repeatAfterStop.code === 0 && mock.requests.length === afterStopBeforeRecall + 1,
        "Stop clears turn latch so next turn recalls repeated prompt",
        `expected recall after Stop, got request delta ${mock.requests.length - afterStopBeforeRecall}`,
        report,
      );

      report.pass = report.errors.length === 0;
      reports.push(report);
    }

    // 4) session-end (fire-and-forget)
    const sessionEndCases = [
      { sessionId: "sess-contract-3", reason: "resume" },
      { sessionId: "sess-contract-4", reason: "prompt_input_exit" },
    ];
    for (const sessionEndCase of sessionEndCases) {
      const run = await runHook(sessionEndHook, {
        session_id: sessionEndCase.sessionId,
        transcript_path: transcriptPath,
        cwd: "/tmp/contract-project",
        hook_event_name: "SessionEnd",
        reason: sessionEndCase.reason,
      }, baseEnv);
      const started = Date.now();
      while (!mock.requests.some((request) => request.bodyJson?.sessionId === sessionEndCase.sessionId &&
             request.bodyJson?.terminationReason === sessionEndCase.reason)) {
        if (Date.now() - started > 6000) throw new Error(`timed out waiting for session-end ${sessionEndCase.sessionId}`);
        await new Promise((resolve) => setTimeout(resolve, 50));
      }
      const sent = mock.requests.find((request) => request.bodyJson?.sessionId === sessionEndCase.sessionId &&
        request.bodyJson?.terminationReason === sessionEndCase.reason)!;

      const report: HookReport = {
        hook: `SessionEnd/session-end (${sessionEndCase.reason})`,
        sentPayload: sent.bodyJson,
        responseShape: { stdout: run.stdout.trim() },
        pass: true,
        checks: [],
        errors: [],
      };

      assertCheck(run.code === 0, "exit code 0", `non-zero exit code: ${run.code}`, report);
      assertCheck(run.stdout.trim() === "", "no hook output (expected)", `unexpected stdout: ${run.stdout.trim()}`, report);
      assertCheck(sent.authorization === `Bearer ${hookToken}`, "Authorization bearer present", `bad Authorization: ${sent.authorization}`, report);
      assertCheck(Array.isArray(sent.bodyJson?.messages) && sent.bodyJson.messages.length === 2, "messages included", "session-end did not send messages", report);
      assertCheck(typeof sent.bodyJson?.messageOffset === "number" && sent.bodyJson.messageOffset === 2, "messageOffset included", `bad messageOffset: ${sent.bodyJson?.messageOffset}`, report);
      assertCheck(sent.bodyJson?.terminationReason === sessionEndCase.reason, "terminationReason included", `bad terminationReason: ${sent.bodyJson?.terminationReason}`, report);
      assertCheck(sent.bodyJson?.sessionId === sessionEndCase.sessionId, "sessionId included", "missing sessionId", report);
      assertCheck(sent.bodyJson?.path === "/tmp/contract-project", "path included", "missing path", report);

      report.pass = report.errors.length === 0;
      reports.push(report);
    }

    // 5) Working folder -> main checkout. Inside a git repository every hook also names the
    //    main checkout as gitRepoRoot, so a linked worktree or a subfolder resolves to the main
    //    checkout's project key. A folder outside git, or a failing git, keeps today's body.
    {
      const fx = await makeGitFolderFixture(path.join(tmpHome, "git-fixture"));
      const mainKey = folderProjectKey({ path: fx.main });
      const recallFrom = async (cwd: string, sessionId: string, env: Record<string, string> = baseEnv) => {
        const prompt = `Recall from ${sessionId}`;
        await runHook(recallHook, { prompt, session_id: sessionId, transcript_path: transcriptPath, cwd }, env);
        return waitForBody(mock.requests, (b) => b?.sessionId === sessionId && b?.prompt === prompt);
      };
      const worktreeRecall = await recallFrom(fx.worktree, "sess-git-worktree");
      const subfolderRecall = await recallFrom(fx.subfolder, "sess-git-subfolder");
      const mainRecall = await recallFrom(fx.main, "sess-git-main");
      const plainRecall = await recallFrom(fx.plain, "sess-git-plain");
      const failingRecall = await recallFrom(fx.worktree, "sess-git-failing", { ...baseEnv, PATH: fx.failingGitPath });
      await runHook(openerHook, { session_id: "sess-git-opener", transcript_path: transcriptPath, cwd: fx.worktree, source: "resume" }, baseEnv);
      const openerBody = await waitForBody(mock.requests, (b) => b?.sessionId === "sess-git-opener" && b?.sessionKind === "opener");
      await runHook(captureHook, {
        session_id: "sess-git-capture", transcript_path: transcriptPath, cwd: fx.subfolder,
        hook_event_name: "Stop", stop_hook_active: true, last_assistant_message: null,
      }, baseEnv);
      const captureBody = await waitForBody(mock.requests, (b) => b?.sessionId === "sess-git-capture" && Array.isArray(b?.messages));
      await runHook(sessionEndHook, {
        session_id: "sess-git-end", transcript_path: transcriptPath, cwd: fx.worktree,
        hook_event_name: "SessionEnd", reason: "prompt_input_exit",
      }, baseEnv);
      const endBody = await waitForBody(mock.requests, (b) => b?.sessionId === "sess-git-end" && b?.terminationReason === "prompt_input_exit");

      const report: HookReport = {
        hook: "Working folder -> main checkout project",
        sentPayload: { worktreeRecall, subfolderRecall, plainRecall, failingRecall },
        responseShape: { mainKey },
        pass: true,
        checks: [],
        errors: [],
      };
      const sameAsMain = (label: string, body: any, cwd: string) => assertCheck(
        body?.path === cwd && folderProjectKey(body) === mainKey,
        `${label} resolves to the main checkout's project key`,
        `${label}: key ${folderProjectKey(body)} != ${mainKey} (gitRepoRoot ${body?.gitRepoRoot})`,
        report,
      );
      sameAsMain("recall from a linked worktree", worktreeRecall, fx.worktree);
      sameAsMain("recall from a subfolder", subfolderRecall, fx.subfolder);
      sameAsMain("recall from the main checkout", mainRecall, fx.main);
      sameAsMain("opener from a linked worktree", openerBody, fx.worktree);
      sameAsMain("capture from a subfolder", captureBody, fx.subfolder);
      sameAsMain("session-end from a linked worktree", endBody, fx.worktree);
      assertCheck(
        plainRecall?.path === fx.plain && !("gitRepoRoot" in plainRecall),
        "folder outside git sends path only (unchanged)",
        `unexpected body ${JSON.stringify(plainRecall)}`,
        report,
      );
      assertCheck(
        failingRecall?.path === fx.worktree && !("gitRepoRoot" in failingRecall),
        "failing git falls back to path only (unchanged)",
        `unexpected body ${JSON.stringify(failingRecall)}`,
        report,
      );
      assertCheck(
        [worktreeRecall, subfolderRecall, mainRecall, openerBody, captureBody, endBody].every((b) => b && !("gitRemoteUrl" in b)),
        "no git remote sent",
        "a body carried gitRemoteUrl",
        report,
      );
      report.pass = report.errors.length === 0;
      reports.push(report);
    }

    // Direct http.sh auth & redaction helper contract check (env > file, malformed, owner-only, redaction)
    {
      const envTok = `rhk_${"1".repeat(64)}`;
      const fileTok = `rhk_${"2".repeat(64)}`;
      const storeTok = `rst_${"3".repeat(64)}`;
      const ctxTok = `rctx_${"4".repeat(64)}`;
      const envFile = path.join(tmpHome, "claude-auth.env");
      await writeFile(envFile, `RUNIR_HOOK_TOKEN=${fileTok}\nRUNIR_API_KEY=owner-file-key\n`, "utf8");
      const httpSh = path.join(installedPluginRoot, "hooks/lib/http.sh");
      const probe = (extraEnv: Record<string, string | undefined>) =>
        spawnSync("bash", ["-c", `source "${httpSh}"; printf '%s' "$(runir_resolve_hook_token)"`], {
          env: { PATH: process.env.PATH ?? "", ...extraEnv },
          encoding: "utf8",
        });
      const envWins = probe({ RUNIR_HOOK_TOKEN: envTok, RUNIR_ENV_FILE: envFile, RUNIR_API_KEY: "owner-env-key" });
      const fileOnly = probe({ RUNIR_ENV_FILE: envFile, RUNIR_API_KEY: "owner-env-key" });
      const malformed = probe({ RUNIR_HOOK_TOKEN: "rhk_short", RUNIR_ENV_FILE: envFile, RUNIR_API_KEY: "owner-env-key" });
      const wrongPrefix = probe({ RUNIR_HOOK_TOKEN: storeTok, RUNIR_ENV_FILE: envFile });
      const ownerOnlyFile = path.join(tmpHome, "owner-only.env");
      await writeFile(ownerOnlyFile, "RUNIR_API_KEY=owner-file-key\n", "utf8");
      const ownerOnly = probe({ RUNIR_ENV_FILE: ownerOnlyFile, RUNIR_API_KEY: "owner-env-key" });
      const absent = probe({});
      const redactRes = spawnSync(
        "bash",
        ["-c", `source "${httpSh}"; printf '%s' "Authorization: Bearer ${envTok} ${storeTok} ${ctxTok}" | runir_redact_bearer`],
        { env: { PATH: process.env.PATH ?? "" }, encoding: "utf8" },
      );

      const report: HookReport = {
        hook: "lib/http.sh auth+redaction",
        sentPayload: { checks: ["envWins", "fileOnly", "malformed", "wrongPrefix", "ownerOnly", "absent", "redact"] },
        responseShape: { redacted: redactRes.stdout.trim() },
        pass: true,
        checks: [],
        errors: [],
      };
      assertCheck(envWins.stdout === envTok, "process env RUNIR_HOOK_TOKEN wins over RUNIR_ENV_FILE", `got ${envWins.stdout}`, report);
      assertCheck(fileOnly.stdout === fileTok, "explicit RUNIR_ENV_FILE supplies RUNIR_HOOK_TOKEN", `got ${fileOnly.stdout}`, report);
      assertCheck(malformed.stdout === "", "malformed RUNIR_HOOK_TOKEN refused without fallback", `got ${malformed.stdout}`, report);
      assertCheck(wrongPrefix.stdout === "", "wrong-prefix rst_ token refused", `got ${wrongPrefix.stdout}`, report);
      assertCheck(ownerOnly.stdout === "", "owner RUNIR_API_KEY alone refused", `got ${ownerOnly.stdout}`, report);
      assertCheck(absent.stdout === "", "absent credentials return empty", `got ${absent.stdout}`, report);
      assertCheck(
        !redactRes.stdout.includes(envTok) && !redactRes.stdout.includes(storeTok) && !redactRes.stdout.includes(ctxTok) && redactRes.stdout.includes("[REDACTED]"),
        "runir_redact_secrets scrubs Bearer and scoped tokens",
        `leak in ${redactRes.stdout}`,
        report,
      );
      report.pass = report.errors.length === 0;
      reports.push(report);
    }

    const summary: HookSummary = {
      passed: reports.filter((r) => r.pass).length,
      failed: reports.filter((r) => !r.pass).length,
      reports,
      notes: [
        "Mock server response body was {\"prependContext\":\"hello\"}.",
        `Installed runtime representation: ${installedPluginRoot}`,
        "Authorization / Content-Type / Body were captured from plugins/runir-claudecode/hooks/test/mock_runir.py stderr output.",
      ],
    };

    const jsonOut = JSON.stringify(summary, null, 2);
    console.log(jsonOut);

    const markdownPath = await maybeWriteMarkdownReport(repoRoot, summary);
    if (markdownPath) {
      console.error(`markdown report: ${path.relative(repoRoot, markdownPath)}`);
    }

    if (summary.failed > 0) {
      process.exitCode = 1;
    }
  } finally {
    await mock.stop();
    await rm(tmpHome, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
}

main().catch((err) => {
  console.error(`runir-claudecode hook contract check failed: ${err instanceof Error ? err.stack ?? err.message : String(err)}`);
  process.exit(1);
});
