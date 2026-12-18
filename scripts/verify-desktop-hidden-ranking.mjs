#!/usr/bin/env node
/**
 * Isolated end-to-end verification driver for desktop search hidden-row invariance.
 * Exercises the real built `apps/mac` `minni` binary (`minni serve --port <ephemeral>`)
 * over loopback HTTP JSON-RPC `/mcp` using bundled CSQLite, disposable invented data,
 * and isolated HOME/TMPDIR/MINNI_DATA_DIR under `.styrir/runs/`.
 */
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, "..");

/**
 * Pure evaluator seam comparing two desktop search arms across authorized payloads,
 * multi-page pagination, filtered search, truncated snippets, metadata, intentional
 * denials, and access_log counts.
 */
export function evaluateDesktopSearchInvariance(before, after, options = {}) {
  const forbiddenSentinels = Array.isArray(options.forbiddenSentinels) ? options.forbiddenSentinels : [];
  const diffs = [];

  if (before.cloudRawStatus !== after.cloudRawStatus) diffs.push("cloudRawStatus");
  if (before.cloudRawText !== after.cloudRawText) diffs.push("cloudRawText");
  if (JSON.stringify(before.cloudRawIds) !== JSON.stringify(after.cloudRawIds)) diffs.push("cloudRawIds");
  if (JSON.stringify(before.cloudRawPages) !== JSON.stringify(after.cloudRawPages)) diffs.push("cloudRawPages");
  if (before.cloudFilteredText !== after.cloudFilteredText) diffs.push("cloudFilteredText");
  if (before.cloudLongText !== after.cloudLongText) diffs.push("cloudLongText");
  if (before.cloudSummaryStatus !== after.cloudSummaryStatus) diffs.push("cloudSummaryStatus");
  if (before.cloudSummaryText !== after.cloudSummaryText) diffs.push("cloudSummaryText");
  if (before.unauthStatus !== after.unauthStatus) diffs.push("unauthStatus");
  if (before.tierDeniedRpcCode !== after.tierDeniedRpcCode) diffs.push("tierDeniedRpcCode");
  if (JSON.stringify(before.accessLogDelta) !== JSON.stringify(after.accessLogDelta)) diffs.push("accessLogDelta");

  const deliveredText = [
    after.cloudRawText ?? "",
    ...(Array.isArray(after.cloudRawPages) ? after.cloudRawPages : []),
    after.cloudFilteredText ?? "",
    after.cloudLongText ?? "",
    after.cloudSummaryText ?? "",
  ].join("\n");

  for (const sentinel of forbiddenSentinels) {
    if (sentinel && deliveredText.includes(sentinel)) {
      diffs.push(`forbiddenSentinel:${sentinel}`);
    }
  }

  return { ok: diffs.length === 0, diffs };
}

const HELPER_SWIFT = `import Foundation
import CSQLite
import MinniCore

func jsonOut(_ obj: Any) throws {
    let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

func makeCaptured(_ input: EventInput, config: MinniConfig) throws -> CapturedContent {
    let gate = CaptureGate(config: config)
    let app = AppIdentity(bundleID: input.bundleID, name: input.app)
    let win = WindowMetadata(title: input.windowTitle, url: input.url, webAreaURLs: input.url.map { [$0] } ?? [])
    guard let content = try gate.capture(app: app, window: win, read: { _ in input.text }) else {
        throw MinniError.invalid("Capture gate refused synthetic event \\(input.id)")
    }
    return content
}

do {
    let args = Array(CommandLine.arguments.dropFirst())
    guard args.count >= 2 else { throw MinniError.invalid("usage: helper <mode> <minniDir> [arg]") }
    let mode = args[0]
    let minniDir = URL(fileURLWithPath: args[1], isDirectory: true)
    if mode != "access-log" && mode != "integrity" {
        try DataDirectory.prepare(minniDir)
    }

    if mode == "init" {
        _ = try DataDirectory.loadConfig(at: minniDir)
        var config = MinniConfig()
        config.ownerEmails = ["owner@example.test"]
        config.appDecisions = [
            "dev.synth.browser": AppDecision(decision: .allow, name: "SynthBrowser", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: minniDir) { $0 = config }
        let store = try EventStore(directory: minniDir)
        let base: Int64 = 1_797_415_200_000

        func cap(_ id: String, ts: Int64, text: String, title: String, flags: [String] = []) throws {
            let input = EventInput(
                id: id, ts: ts, app: "SynthBrowser", bundleID: "dev.synth.browser",
                windowTitle: title, kind: "ax", text: text, source: "minni", flags: flags
            )
            _ = try store.insertCapturedEvent(input, content: try makeCaptured(input, config: config))
        }

        // Two visible cloud events with inverted alpha/beta term frequencies.
        try cap("ev-fts-a", ts: base + 60_000, text: "ftsprobe alpha_term alpha_term beta_term ordinary event A", title: "FTS A")
        try cap("ev-fts-b", ts: base + 120_000, text: "ftsprobe alpha_term beta_term beta_term ordinary event B", title: "FTS B")

        // Equal-score same-timestamp tie group for pagination and tie invariance.
        try cap("ev-tie-1", ts: base + 180_000, text: "tietoken equal relevance marker", title: "Tie Window A")
        try cap("ev-tie-2", ts: base + 180_000, text: "tietoken equal relevance marker", title: "Tie Window B")
        try cap("ev-tie-3", ts: base + 180_000, text: "tietoken equal relevance marker", title: "Tie Window C")

        // Useful ranking pair: older focused exact-phrase doc must outrank newer long noisy doc.
        try cap("ev-rank-strong", ts: base + 200_000, text: "rankprobe client retry rule client retry rule", title: "Client Retry Rule")
        try cap(
            "ev-rank-noisy", ts: base + 900_000,
            text: "rankprobe " + String(repeating: "filler ", count: 120) + "client " + String(repeating: "noise ", count: 120) + "rule retry",
            title: "Misc Log"
        )

        // Long visible event (> 2,000 chars) to verify snippet truncation & contact masking invariance.
        let longText = "longprobe owner@example.test peer@other.test " + String(repeating: "detail ", count: 320) + "TAIL_BEYOND_2000"
        try cap("ev-long-trunc", ts: base + 210_000, text: longText, title: "Long Event")

        // Visible summary for tier-1 summary-only consumer.
        try store.insertSummary(
            id: "sum-vis-1", start: base, end: base + 60_000,
            name: "Visible Summary", text: "ftsprobe alpha_term beta_term summary recap",
            apps: ["SynthBrowser"], eventIDs: []
        )

        let reg = try ConsumerRegistry(directory: minniDir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (cloudRaw, cloudRawTok) = try reg.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Synthetic cloud raw", reviewBy: review
        )
        let (cloudSum, cloudSumTok) = try reg.add(
            client: "grok", provider: "xai", tiers: ["summaries"],
            local: false, termsNote: "Synthetic cloud summaries", reviewBy: review
        )
        let (localRaw, localRawTok) = try reg.add(
            client: "hermes", provider: "ollama", tiers: ["summaries", "raw"],
            local: true, termsNote: "Synthetic local raw", reviewBy: review
        )
        try jsonOut([
            "cloudRaw": ["id": cloudRaw.id, "token": cloudRawTok],
            "cloudSum": ["id": cloudSum.id, "token": cloudSumTok],
            "localRaw": ["id": localRaw.id, "token": localRawTok],
            "initialEvents": try store.count("events"),
            "initialSummaries": try store.count("summaries"),
        ])
    } else if mode == "add-40-partial" {
        let config = try DataDirectory.loadConfig(at: minniDir)
        let store = try EventStore(directory: minniDir)
        let base: Int64 = 1_797_415_200_000
        for idx in 1...40 {
            let input = EventInput(
                id: "ev-hidden-fts-\\(idx)", ts: base + 300_000 + Int64(idx * 1000),
                app: "SynthBrowser", bundleID: "dev.synth.browser", windowTitle: "Hidden FTS \\(idx)",
                kind: "ax",
                text: "ftsprobe alpha_term alpha_term alpha_term HIDDEN_PARTIAL_LOCAL \\(idx)",
                source: "minni", flags: ["local-only"]
            )
            _ = try store.insertCapturedEvent(input, content: try makeCaptured(input, config: config))
        }
        try jsonOut(["addedPartialWithheld": 40])
    } else if mode == "add-40-matching" {
        // Strictly forbidden data only (no authorized visible rows inserted here).
        let config = try DataDirectory.loadConfig(at: minniDir)
        let store = try EventStore(directory: minniDir)
        let base: Int64 = 1_797_415_200_000
        try store.insertConversation(
            id: "conv-hidden-parent", name: "Private Thread", type: "chat",
            created: base, updated: base, annotations: [], flags: ["local-only"]
        )
        for idx in 1...40 {
            let flag = idx % 3 == 0 ? "contains-excluded-source" : (idx % 2 == 0 ? "audio" : "local-only")
            let hiddenInput = EventInput(
                id: "ev-hidden-match-\\(idx)", ts: base + 400_000 + Int64(idx * 1000),
                app: "SynthBrowser", bundleID: "dev.synth.browser", windowTitle: "Hidden Match \\(idx)",
                kind: idx % 5 == 0 ? "audio" : "ax",
                text: "ftsprobe alpha_term beta_term tietoken longprobe rankprobe client retry rule HIDDEN_FULL_MATCH \\(idx)\\nAPI_KEY=synth-hidden-key-\\(idx)",
                source: "minni", flags: [flag]
            )
            _ = try store.insertCapturedEvent(hiddenInput, content: try makeCaptured(hiddenInput, config: config))
            try store.insertSummary(
                id: "sum-hidden-match-\\(idx)", start: base, end: base + 60_000,
                name: "ftsprobe alpha_term beta_term",
                text: "ftsprobe alpha_term beta_term tietoken longprobe HIDDEN_SUMMARY \\(idx)",
                apps: ["SynthBrowser"], eventIDs: [], flags: [flag]
            )
            try store.insertMessage(
                id: "msg-hidden-match-\\(idx)", conversationID: "conv-hidden-parent", role: "user",
                created: base + Int64(idx),
                text: "ftsprobe alpha_term beta_term tietoken longprobe HIDDEN_MESSAGE \\(idx)",
                sentiment: nil, flags: idx % 2 == 0 ? [flag] : []
            )
        }
        try jsonOut(["addedMatchingWithheld": 120])
    } else if mode == "add-delta-anchor" {
        // Older visible keyframe -> withheld local-only keyframe -> visible delta on the same window.
        let config = try DataDirectory.loadConfig(at: minniDir)
        let store = try EventStore(directory: minniDir)
        let base: Int64 = 1_797_415_200_000
        let olderText = "Older unrelated screen\\n" + String(repeating: "history ", count: 40)
        let olderIn = EventInput(
            id: "older-visible-anchor", ts: base - 700_000, app: "SynthBrowser", bundleID: "dev.synth.browser",
            windowTitle: "Delta Window", kind: "ax", text: olderText, source: "minni"
        )
        let anchorText = "Shared anchor context\\n" + String(repeating: "background ", count: 40)
        let anchorIn = EventInput(
            id: "local-anchor", ts: base + 500_000, app: "SynthBrowser", bundleID: "dev.synth.browser",
            windowTitle: "Delta Window", kind: "ax", text: anchorText, source: "minni", flags: ["local-only"]
        )
        let deltaIn = EventInput(
            id: "visible-delta", ts: base + 501_000, app: "SynthBrowser", bundleID: "dev.synth.browser",
            windowTitle: "Delta Window", kind: "ax", text: anchorText + "\\ndeltaprobe visible delta line", source: "minni"
        )
        _ = try store.insertCapturedEvent(olderIn, content: try makeCaptured(olderIn, config: config))
        _ = try store.insertCapturedEvent(anchorIn, content: try makeCaptured(anchorIn, config: config))
        _ = try store.insertCapturedEvent(deltaIn, content: try makeCaptured(deltaIn, config: config))
        try jsonOut(["addedDeltaAnchorGroup": 3])
    } else if mode == "add-visible-top" {
        let config = try DataDirectory.loadConfig(at: minniDir)
        let store = try EventStore(directory: minniDir)
        let base: Int64 = 1_797_415_200_000
        let input = EventInput(
            id: "ev-fts-top", ts: base + 600_000,
            app: "SynthBrowser", bundleID: "dev.synth.browser", windowTitle: "ftsprobe alpha_term beta_term",
            kind: "ax",
            text: "ftsprobe alpha_term beta_term ftsprobe alpha_term beta_term visible positive addition",
            source: "minni"
        )
        _ = try store.insertCapturedEvent(input, content: try makeCaptured(input, config: config))
        try jsonOut(["addedVisibleTop": true])
    } else if mode == "revoke" {
        guard args.count >= 3 else { throw MinniError.invalid("missing consumer id") }
        let reg = try ConsumerRegistry(directory: minniDir)
        try reg.revoke(args[2])
        try jsonOut(["revoked": args[2]])
    } else if mode == "access-log" {
        let recs = try EventStore.reading(directory: minniDir) { ro in
            try ro.accessRecords().map { r -> [String: Any] in
                ["id": r.id, "tool": r.tool, "resultCount": r.resultCount, "withheldCount": r.withheldCount]
            }
        }
        try jsonOut(["count": recs.count, "records": recs])
    } else if mode == "integrity" {
        let counts = try EventStore.reading(directory: minniDir) { ro -> [String: Any] in
            let ev = try ro.count("events")
            let su = try ro.count("summaries")
            let ms = try ro.count("messages")
            let deltaCloud = try ro.search("deltaprobe", includeRaw: true, includeWithheld: false)
            return [
                "events": ev,
                "summaries": su,
                "messages": ms,
                "readOnlyDeltaIds": deltaCloud.map(\\.id),
                "readOnlyDeltaAnchor": deltaCloud.first?.anchorId as Any,
            ]
        }
        let (check, version) = try ReadOnlyStore.withConnection(directory: minniDir, duringCleanup: false) { db -> (String, String) in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA integrity_check;", -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw MinniError.database("prepare integrity_check failed")
            }
            defer { sqlite3_finalize(stmt) }
            var result = ""
            if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) {
                result = String(cString: ptr)
            }
            return (result, String(cString: sqlite3_libversion()))
        }
        var out = counts
        out["integrityCheck"] = check
        out["sqliteVersion"] = version
        try jsonOut(out)
    } else {
        throw MinniError.invalid("unknown mode \\(mode)")
    }
} catch {
    fputs("helper error: \\(error)\\n", stderr)
    exit(1)
}
`;

function findCPageLayoutModuleMap(macDir) {
  const candidates = [
    path.join(macDir, ".build", "out", "Intermediates.noindex", "GeneratedModuleMaps", "CPageLayout.modulemap"),
    path.join(macDir, ".build", "arm64-apple-macosx", "debug", "CPageLayout.build", "module.modulemap"),
    path.join(macDir, ".build", "x86_64-apple-macosx", "debug", "CPageLayout.build", "module.modulemap"),
  ];
  for (const candidate of candidates) {
    if (fs.existsSync(candidate)) return candidate;
  }
  return null;
}

async function freePort() {
  return await new Promise((resolve, reject) => {
    const server = net.createServer();
    server.listen(0, "127.0.0.1", () => {
      const addr = server.address();
      const port = typeof addr === "object" && addr ? addr.port : 0;
      server.close(() => resolve(port));
    });
    server.on("error", reject);
  });
}

async function startMinni(minniBin, port, env) {
  const child = spawn(minniBin, ["serve", "--port", String(port)], {
    env,
    stdio: ["ignore", "pipe", "pipe"],
  });
  let out = "";
  child.stdout.on("data", (d) => { out += d.toString("utf8"); });
  child.stderr.on("data", (d) => { out += d.toString("utf8"); });
  const deadline = Date.now() + 8000;
  while (Date.now() < deadline) {
    if (child.exitCode !== null) throw new Error(`minni exited early (${child.exitCode}): ${out}`);
    const ready = await new Promise((resolve) => {
      const sock = net.connect(port, "127.0.0.1", () => {
        sock.destroy();
        resolve(true);
      });
      sock.on("error", () => resolve(false));
    });
    if (ready) return { child, port, getOut: () => out };
    await new Promise((r) => setTimeout(r, 40));
  }
  child.kill("SIGTERM");
  throw new Error(`minni did not become ready on 127.0.0.1:${port}: ${out}`);
}

async function stopMinni(srv) {
  if (!srv || srv.child.exitCode !== null) return;
  srv.child.kill("SIGTERM");
  await new Promise((resolve) => {
    const timer = setTimeout(() => {
      try { srv.child.kill("SIGKILL"); } catch { /* ignore */ }
      resolve();
    }, 3000);
    srv.child.once("exit", () => {
      clearTimeout(timer);
      resolve();
    });
  });
}

async function mcpRpc(port, token, body) {
  const raw = JSON.stringify(body);
  return await new Promise((resolve, reject) => {
    const req = http.request({
      host: "127.0.0.1",
      port,
      path: "/mcp",
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "Content-Length": Buffer.byteLength(raw),
        ...(token ? { Authorization: `Bearer ${token}` } : {}),
      },
    }, (res) => {
      let text = "";
      res.on("data", (c) => { text += c.toString("utf8"); });
      res.on("end", () => {
        let json = null;
        try { json = JSON.parse(text); } catch { /* ignore */ }
        const contentText = json?.result?.content?.[0]?.text ?? null;
        let payload = null;
        if (typeof contentText === "string") {
          try { payload = JSON.parse(contentText); } catch { /* ignore */ }
        }
        resolve({ status: res.statusCode ?? 0, json, contentText, payload, text });
      });
    });
    req.on("error", reject);
    req.end(raw);
  });
}

async function main() {
  const stamp = new Date().toISOString().replace(/[:.]/g, "-");
  const runDir = path.join(repoRoot, ".styrir", "runs", "desktop-hidden-ranking", stamp);
  const minniDir = path.join(runDir, "minni-data");
  const isoHome = path.join(runDir, "home");
  const isoTmp = path.join(runDir, "tmp");
  fs.mkdirSync(minniDir, { recursive: true });
  fs.mkdirSync(isoHome, { recursive: true });
  fs.mkdirSync(isoTmp, { recursive: true });

  const env = { ...process.env, HOME: isoHome, TMPDIR: isoTmp, MINNI_DATA_DIR: minniDir };
  const macDir = path.join(repoRoot, "apps", "mac");

  execFileSync("swift", ["build", "--disable-sandbox"], {
    cwd: macDir,
    env,
    stdio: "pipe",
  });
  const macBin = execFileSync("swift", ["build", "--disable-sandbox", "--show-bin-path"], {
    cwd: macDir,
    env,
    encoding: "utf8",
  }).trim();
  const minniBin = path.join(macBin, "minni");
  const readerBin = path.join(macBin, "runir-reader");
  const searchdBin = path.join(macBin, "runir-session-searchd");

  const helperSrc = path.join(runDir, "helper.swift");
  const helperBin = path.join(runDir, "helper");
  fs.writeFileSync(helperSrc, HELPER_SWIFT, "utf8");
  const cPageLayoutMap = findCPageLayoutModuleMap(macDir);
  const swiftcArgs = [
    "-I", macBin,
    "-I", path.join(macDir, "Sources", "CSQLite", "include"),
    "-I", path.join(macDir, "Sources", "CPageLayout", "include"),
    ...(cPageLayoutMap ? ["-Xcc", `-fmodule-map-file=${cPageLayoutMap}`] : []),
    helperSrc,
    path.join(macBin, "libMinniCore.a"),
    "-framework", "Security",
    "-framework", "LocalAuthentication",
    "-framework", "Network",
    "-o", helperBin,
  ];
  execFileSync("swiftc", swiftcArgs, { env, stdio: "pipe" });

  const runHelper = (mode, extra) => {
    const args = extra ? [mode, minniDir, extra] : [mode, minniDir];
    return JSON.parse(execFileSync(helperBin, args, { env, encoding: "utf8" }));
  };

  // Binary / SQLite / dependency boundary checks
  const checks = [];
  const assertCheck = (name, ok, detail = {}) => {
    checks.push({ name, ok: Boolean(ok), detail });
  };

  execFileSync("zsh", [
    path.join(macDir, "scripts", "check-sqlite.sh"), "--smoke", minniBin, readerBin,
  ], { env, stdio: "pipe" });
  const buildSmoke = execFileSync(minniBin, ["--build-smoke"], { env, encoding: "utf8" }).trim();
  assertCheck(
    "bundled_sqlite_smoke_minni_and_reader",
    buildSmoke.includes("ENABLE_FTS5") && buildSmoke.includes("SECURE_DELETE"),
    { sqliteBuildSmoke: buildSmoke.split("\n").slice(0, 4) },
  );

  execFileSync("zsh", [
    path.join(macDir, "scripts", "check-sqlite.sh"), searchdBin, helperBin,
  ], { env, stdio: "pipe" });
  assertCheck("bundled_sqlite_searchd_and_helper", true, { binaries: ["runir-session-searchd", "helper"] });

  execFileSync("zsh", [
    path.join(macDir, "scripts", "check-reader-dependencies.sh"), readerBin,
  ], { env, stdio: "pipe" });
  assertCheck("reader_dependency_fence", true, { binary: "runir-reader" });

  const responseCounts = {};
  const recordResp = (arm, consumer, endpoint, status) => {
    const key = `${arm}|${consumer}|${endpoint}|${status}`;
    responseCounts[key] = (responseCounts[key] ?? 0) + 1;
  };

  const tokens = runHelper("init");
  let activeSrv = null;

  async function probeArm(arm, rpcIdBase, prevLogCount) {
    const port = await freePort();
    activeSrv = await startMinni(minniBin, port, env);
    try {
      const cloudRaw = await mcpRpc(port, tokens.cloudRaw.token, {
        jsonrpc: "2.0", id: rpcIdBase, method: "tools/call",
        params: { name: "search", arguments: { query: "ftsprobe alpha_term beta_term" } },
      });
      recordResp(arm, "cloud-raw-codex", "POST /mcp search", cloudRaw.status);

      // Filtered search (apps + start/end range) invariance
      const cloudFiltered = await mcpRpc(port, tokens.cloudRaw.token, {
        jsonrpc: "2.0", id: rpcIdBase + 1, method: "tools/call",
        params: {
          name: "search",
          arguments: {
            query: "ftsprobe alpha_term beta_term",
            apps: ["SynthBrowser"],
            start: "2026-12-16T10:00:00Z",
            end: "2026-12-16T10:15:00Z",
          },
        },
      });
      recordResp(arm, "cloud-raw-codex", "POST /mcp search(filtered)", cloudFiltered.status);

      // Long truncated snippet + contact masking invariance
      const cloudLong = await mcpRpc(port, tokens.cloudRaw.token, {
        jsonrpc: "2.0", id: rpcIdBase + 2, method: "tools/call",
        params: { name: "search", arguments: { query: "longprobe" } },
      });
      recordResp(arm, "cloud-raw-codex", "POST /mcp search(long-snippet)", cloudLong.status);

      // Collect all tie pagination pages with limit=2 until nextCursor disappears
      const pages = [];
      let cursor = undefined;
      for (let i = 0; i < 6; i += 1) {
        const pageArgs = cursor
          ? { query: "tietoken", limit: 2, cursor }
          : { query: "tietoken", limit: 2 };
        const page = await mcpRpc(port, tokens.cloudRaw.token, {
          jsonrpc: "2.0", id: rpcIdBase + 10 + i, method: "tools/call",
          params: { name: "search", arguments: pageArgs },
        });
        recordResp(arm, "cloud-raw-codex", "POST /mcp search(paged)", page.status);
        pages.push(page.contentText ?? "");
        cursor = page.payload?.nextCursor;
        if (!cursor) break;
      }

      const cloudSummary = await mcpRpc(port, tokens.cloudSum.token, {
        jsonrpc: "2.0", id: rpcIdBase + 20, method: "tools/call",
        params: { name: "search", arguments: { query: "ftsprobe alpha_term beta_term" } },
      });
      recordResp(arm, "cloud-summary-grok", "POST /mcp search", cloudSummary.status);

      const unauth = await mcpRpc(port, "invalid-synthetic-token", {
        jsonrpc: "2.0", id: rpcIdBase + 21, method: "tools/call",
        params: { name: "search", arguments: { query: "ftsprobe alpha_term beta_term" } },
      });
      recordResp(arm, "unauthorized", "POST /mcp search(denied)", unauth.status);

      const tierDenied = await mcpRpc(port, tokens.cloudSum.token, {
        jsonrpc: "2.0", id: rpcIdBase + 22, method: "tools/call",
        params: { name: "get_events", arguments: { ids: ["ev-fts-a"] } },
      });
      recordResp(arm, "cloud-summary-grok", "POST /mcp get_events(denied)", tierDenied.status);

      await stopMinni(activeSrv);
      activeSrv = null;
      const logDump = runHelper("access-log");
      const accessLogDelta = logDump.records.slice(prevLogCount).map((r) => ({
        tool: r.tool,
        resultCount: r.resultCount,
        withheldCount: r.withheldCount,
      }));
      return {
        nextLogCount: logDump.count,
        obs: {
          cloudRawStatus: cloudRaw.status,
          cloudRawText: cloudRaw.contentText ?? "",
          cloudRawIds: (cloudRaw.payload?.items ?? []).map((x) => x.id),
          cloudRawLocalOnlyWithheld: cloudRaw.payload?.localOnlyWithheld ?? null,
          cloudRawPages: pages,
          cloudFilteredText: cloudFiltered.contentText ?? "",
          cloudLongText: cloudLong.contentText ?? "",
          cloudSummaryStatus: cloudSummary.status,
          cloudSummaryText: cloudSummary.contentText ?? "",
          cloudSummaryIds: (cloudSummary.payload?.items ?? []).map((x) => x.id),
          unauthStatus: unauth.status,
          tierDeniedRpcCode: tierDenied.json?.error?.code ?? null,
          accessLogDelta,
        },
      };
    } finally {
      if (activeSrv) {
        await stopMinni(activeSrv);
        activeSrv = null;
      }
    }
  }

  try {
    const arm1 = await probeArm("arm1-baseline", 100, 0);
    const arm2 = await probeArm("arm2-restart-only", 200, arm1.nextLogCount);

    const restartEval = evaluateDesktopSearchInvariance(arm1.obs, arm2.obs, {
      forbiddenSentinels: ["ev-hidden-", "HIDDEN_"],
    });
    assertCheck(
      "restart_only_control",
      restartEval.ok && arm1.obs.cloudRawStatus === 200 && arm1.obs.unauthStatus === 401 && arm1.obs.tierDeniedRpcCode === -32602,
      { diffs: restartEval.diffs, ids: arm1.obs.cloudRawIds },
    );

    // Arm 3: 40 partial-match local-only withheld events (forbidden data only)
    runHelper("add-40-partial");
    const arm3 = await probeArm("arm3-40-partial-withheld", 300, arm2.nextLogCount);
    const partialEval = evaluateDesktopSearchInvariance(arm2.obs, arm3.obs, {
      forbiddenSentinels: ["ev-hidden-fts-", "HIDDEN_PARTIAL_LOCAL"],
    });
    assertCheck("partial_withheld_invariance", partialEval.ok, {
      diffs: partialEval.diffs,
      idsBefore: arm2.obs.cloudRawIds,
      idsAfter: arm3.obs.cloudRawIds,
      withheldBefore: arm2.obs.cloudRawLocalOnlyWithheld,
      withheldAfter: arm3.obs.cloudRawLocalOnlyWithheld,
    });

    // Arm 4: 120 full-match withheld rows across events, summaries, and messages (strictly forbidden data only)
    runHelper("add-40-matching");
    const arm4 = await probeArm("arm4-120-matching-withheld", 400, arm3.nextLogCount);
    const matchingEval = evaluateDesktopSearchInvariance(arm2.obs, arm4.obs, {
      forbiddenSentinels: [
        "ev-hidden-fts-", "ev-hidden-match-", "sum-hidden-match-", "msg-hidden-match-",
        "HIDDEN_PARTIAL_LOCAL", "HIDDEN_FULL_MATCH", "HIDDEN_SUMMARY", "HIDDEN_MESSAGE",
        "synth-hidden-key-",
      ],
    });
    assertCheck("full_match_withheld_metadata_ties_pagination_invariance", matchingEval.ok, {
      diffs: matchingEval.diffs,
      idsBefore: arm2.obs.cloudRawIds,
      idsAfter: arm4.obs.cloudRawIds,
      withheldBefore: arm2.obs.cloudRawLocalOnlyWithheld,
      withheldAfter: arm4.obs.cloudRawLocalOnlyWithheld,
      pageCount: arm4.obs.cloudRawPages.length,
    });

    // Arm 5: visible positive change, delta anchor safety, useful ranking, local-only access, limits, rollback
    runHelper("add-delta-anchor");
    runHelper("add-visible-top");
    const port5 = await freePort();
    activeSrv = await startMinni(minniBin, port5, env);
    try {
      const positive = await mcpRpc(port5, tokens.cloudRaw.token, {
        jsonrpc: "2.0", id: 500, method: "tools/call",
        params: { name: "search", arguments: { query: "ftsprobe alpha_term beta_term" } },
      });
      recordResp("arm5-controls", "cloud-raw-codex", "POST /mcp search(positive)", positive.status);
      const posIds = (positive.payload?.items ?? []).map((x) => x.id);
      assertCheck(
        "visible_positive_change_control",
        positive.status === 200 && posIds[0] === "ev-fts-top" && JSON.stringify(posIds.slice(1)) === JSON.stringify(arm2.obs.cloudRawIds),
        { posIds, priorIds: arm2.obs.cloudRawIds },
      );

      const ranking = await mcpRpc(port5, tokens.cloudRaw.token, {
        jsonrpc: "2.0", id: 501, method: "tools/call",
        params: { name: "search", arguments: { query: "rankprobe client retry rule" } },
      });
      recordResp("arm5-controls", "cloud-raw-codex", "POST /mcp search(ranking)", ranking.status);
      const rankIds = (ranking.payload?.items ?? []).map((x) => x.id);
      assertCheck("useful_relevance_ranking", JSON.stringify(rankIds) === JSON.stringify(["ev-rank-strong", "ev-rank-noisy"]), { rankIds });

      const longSearch = await mcpRpc(port5, tokens.cloudRaw.token, {
        jsonrpc: "2.0", id: 502, method: "tools/call",
        params: { name: "search", arguments: { query: "longprobe" } },
      });
      recordResp("arm5-controls", "cloud-raw-codex", "POST /mcp search(limits)", longSearch.status);
      const longItem = longSearch.payload?.items?.[0] ?? {};
      assertCheck(
        "snippet_limit_and_contact_masking",
        longItem.id === "ev-long-trunc"
          && typeof longItem.snippet === "string"
          && longItem.snippet.length === 2000
          && longItem.truncated === true
          && longItem.snippet.includes("owner@example.test")
          && longItem.snippet.includes("[masked:email]")
          && !longItem.snippet.includes("peer@other.test"),
        { snippetLength: longItem.snippet?.length, truncated: longItem.truncated },
      );

      const badCursor = await mcpRpc(port5, tokens.cloudRaw.token, {
        jsonrpc: "2.0", id: 503, method: "tools/call",
        params: { name: "search", arguments: { query: "longprobe", cursor: Buffer.from("search:100001").toString("base64") } },
      });
      recordResp("arm5-controls", "cloud-raw-codex", "POST /mcp search(cursor-bound)", badCursor.status);
      assertCheck("cursor_upper_bound_enforced", badCursor.json?.error?.code === -32602, { error: badCursor.json?.error });

      const cloudDelta = await mcpRpc(port5, tokens.cloudRaw.token, {
        jsonrpc: "2.0", id: 504, method: "tools/call",
        params: { name: "search", arguments: { query: "deltaprobe" } },
      });
      recordResp("arm5-controls", "cloud-raw-codex", "POST /mcp search(delta-anchor)", cloudDelta.status);
      const cloudDeltaItem = cloudDelta.payload?.items?.[0] ?? {};
      assertCheck(
        "cloud_search_hides_withheld_delta_anchor_without_older_fallback",
        cloudDeltaItem.id === "visible-delta" && cloudDeltaItem.anchorId === undefined,
        { id: cloudDeltaItem.id, anchorId: cloudDeltaItem.anchorId ?? null },
      );

      const localSearch = await mcpRpc(port5, tokens.localRaw.token, {
        jsonrpc: "2.0", id: 505, method: "tools/call",
        params: { name: "search", arguments: { query: "ftsprobe alpha_term beta_term", limit: 200 } },
      });
      recordResp("arm5-controls", "local-raw-hermes", "POST /mcp search(local)", localSearch.status);
      const localIds = (localSearch.payload?.items ?? []).map((x) => x.id);
      assertCheck(
        "local_only_access_and_credential_masking",
        localSearch.status === 200
          && localIds.includes("ev-hidden-match-1")
          && localIds.includes("sum-hidden-match-1")
          && localIds.includes("msg-hidden-match-1")
          && !(localSearch.contentText ?? "").includes("synth-hidden-key-"),
        { localCount: localIds.length },
      );

      const localDelta = await mcpRpc(port5, tokens.localRaw.token, {
        jsonrpc: "2.0", id: 506, method: "tools/call",
        params: { name: "search", arguments: { query: "deltaprobe" } },
      });
      recordResp("arm5-controls", "local-raw-hermes", "POST /mcp search(local-delta)", localDelta.status);
      assertCheck(
        "local_search_retains_local_anchor",
        localDelta.payload?.items?.[0]?.anchorId === "local-anchor",
        { anchorId: localDelta.payload?.items?.[0]?.anchorId ?? null },
      );

      // Rollback: revoke cloudRaw consumer and verify immediate 401 on live minni serve while local stays authorized
      runHelper("revoke", tokens.cloudRaw.id);
      const revokedCloud = await mcpRpc(port5, tokens.cloudRaw.token, {
        jsonrpc: "2.0", id: 507, method: "tools/call",
        params: { name: "search", arguments: { query: "ftsprobe alpha_term beta_term" } },
      });
      recordResp("arm5-rollback", "cloud-raw-codex(revoked)", "POST /mcp search", revokedCloud.status);
      const stillLocal = await mcpRpc(port5, tokens.localRaw.token, {
        jsonrpc: "2.0", id: 508, method: "tools/call",
        params: { name: "search", arguments: { query: "deltaprobe" } },
      });
      recordResp("arm5-rollback", "local-raw-hermes", "POST /mcp search", stillLocal.status);
      assertCheck(
        "consumer_revocation_rollback",
        revokedCloud.status === 401 && stillLocal.status === 200,
        { revokedCloudStatus: revokedCloud.status, stillLocalStatus: stillLocal.status },
      );
    } finally {
      await stopMinni(activeSrv);
      activeSrv = null;
    }

    // Independent read-only SQLite integrity & row-count verification after server shutdown
    const integrity = runHelper("integrity");
    assertCheck(
      "sqlite_data_integrity_and_counts",
      integrity.integrityCheck === "ok"
        && integrity.events === 92
        && integrity.summaries === 41
        && integrity.messages === 40
        && JSON.stringify(integrity.readOnlyDeltaIds) === JSON.stringify(["visible-delta"])
        && integrity.readOnlyDeltaAnchor === null,
      integrity,
    );
  } finally {
    if (activeSrv) {
      await stopMinni(activeSrv);
      activeSrv = null;
    }
  }

  const passed = checks.filter((c) => c.ok).length;
  const failed = checks.filter((c) => !c.ok);
  const report = {
    revision: execFileSync("git", ["rev-parse", "HEAD"], { cwd: repoRoot, encoding: "utf8" }).trim(),
    passed,
    total: checks.length,
    ok: failed.length === 0,
    responseCounts,
    checks,
  };
  const reportPath = path.join(runDir, "report.json");
  fs.writeFileSync(reportPath, JSON.stringify(report, null, 2));
  console.log(JSON.stringify({ reportPath: path.relative(repoRoot, reportPath), ...report }, null, 2));
  if (failed.length > 0) process.exit(1);
}

const isEntrypoint = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isEntrypoint) {
  await main();
}
