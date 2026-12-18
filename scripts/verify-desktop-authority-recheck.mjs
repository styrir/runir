#!/usr/bin/env node
/**
 * Isolated end-to-end verification driver for desktop pre-delivery authority recheck.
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
 * Pure evaluator seam asserting status, RPC error code, access_log delta,
 * forbidden stale tokens, and required tokens for a single MCP call observation.
 */
export function evaluateDesktopAuthorityTransition(spec, observation) {
  const failures = [];
  const text = typeof observation.text === "string" ? observation.text : "";

  if (spec.expectedStatus !== undefined && observation.status !== spec.expectedStatus) {
    failures.push(`status:${observation.status}!=${spec.expectedStatus}`);
  }
  if (spec.expectedRpcErrorCode !== undefined && observation.rpcErrorCode !== spec.expectedRpcErrorCode) {
    failures.push(`rpcErrorCode:${observation.rpcErrorCode}!=${spec.expectedRpcErrorCode}`);
  }
  if (spec.expectedAccessLogDelta !== undefined && observation.accessLogDeltaCount !== spec.expectedAccessLogDelta) {
    failures.push(`accessLogDelta:${observation.accessLogDeltaCount}!=${spec.expectedAccessLogDelta}`);
  }
  for (const token of spec.forbiddenTokens ?? []) {
    if (token && text.includes(token)) {
      failures.push(`leaked:${token}`);
    }
  }
  for (const token of spec.requiredTokens ?? []) {
    if (token && !text.includes(token)) {
      failures.push(`missing:${token}`);
    }
  }

  return { ok: failures.length === 0, failures };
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
        let approvedJSON = #"[{"client":"example-assistant","local":false,"provider":"openai"}]"#
        try approvedJSON.write(to: minniDir.appendingPathComponent("approved-clients.json"), atomically: true, encoding: .utf8)

        let store = try EventStore(directory: minniDir)
        let base: Int64 = 1_797_415_200_000

        func cap(_ id: String, ts: Int64, text: String, title: String, flags: [String] = []) throws {
            let input = EventInput(
                id: id, ts: ts, app: "SynthBrowser", bundleID: "dev.synth.browser",
                windowTitle: title, kind: "ax", text: text, source: "minni", flags: flags
            )
            _ = try store.insertCapturedEvent(input, content: try makeCaptured(input, config: config))
        }

        let anchorBase = "Shared anchor base\\n" + String(repeating: "anchorline ", count: 35)
        try cap("local-anchor", ts: base + 10_000, text: anchorBase, title: "Delta Window", flags: ["local-only"])
        try cap(
            "allowed-delta", ts: base + 11_000,
            text: anchorBase + "\\nauthprobe owner@example.test peer@other.test allowed delta payload",
            title: "Delta Window"
        )
        try cap(
            "withheld-item", ts: base + 12_000,
            text: "authprobe HIDDEN_LOCAL_ONLY_SECRET",
            title: "Local Only Window", flags: ["local-only"]
        )
        try store.insertSummary(
            id: "sum-1", start: base, end: base + 60_000,
            name: "Auth Summary", text: "authprobe summary recap",
            apps: ["SynthBrowser"], eventIDs: []
        )
        try store.insertConversation(
            id: "conv-1", name: "Auth Thread", type: "chat",
            created: base, updated: base + 20_000, annotations: [], flags: []
        )
        try store.insertMessage(
            id: "msg-vis", conversationID: "conv-1", role: "user",
            created: base + 15_000, text: "authprobe visible msg", sentiment: nil, flags: []
        )
        try store.insertMessage(
            id: "msg-hid", conversationID: "conv-1", role: "user",
            created: base + 16_000, text: "authprobe HIDDEN_MSG_SECRET", sentiment: nil, flags: ["local-only"]
        )

        let reg = try ConsumerRegistry(directory: minniDir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (cloudRaw, cloudRawTok) = try reg.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Synthetic cloud raw", reviewBy: review
        )
        let (cloudTier, cloudTierTok) = try reg.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Synthetic cloud tier downgrade", reviewBy: review
        )
        let (cloudApproved, cloudApprovedTok) = try reg.add(
            client: "example-assistant", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Synthetic approved client", reviewBy: review
        )
        let (localRaw, localRawTok) = try reg.add(
            client: "hermes", provider: "ollama", tiers: ["summaries", "raw"],
            local: true, termsNote: "Synthetic local raw", reviewBy: review
        )
        let (cloudRace, cloudRaceTok) = try reg.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Synthetic concurrent race consumer", reviewBy: review
        )
        try jsonOut([
            "cloudRaw": ["id": cloudRaw.id, "token": cloudRawTok],
            "cloudTier": ["id": cloudTier.id, "token": cloudTierTok],
            "cloudApproved": ["id": cloudApproved.id, "token": cloudApprovedTok],
            "localRaw": ["id": localRaw.id, "token": localRawTok],
            "cloudRace": ["id": cloudRace.id, "token": cloudRaceTok],
        ])
    } else if mode == "revoke" {
        guard args.count >= 3 else { throw MinniError.invalid("missing consumer id") }
        let reg = try ConsumerRegistry(directory: minniDir)
        try reg.revoke(args[2])
        try jsonOut(["revoked": args[2]])
    } else if mode == "downgrade-tier" {
        guard args.count >= 3 else { throw MinniError.invalid("missing consumer id") }
        let targetId = args[2]
        let consumersURL = minniDir.appendingPathComponent("consumers.json")
        let data = try Data(contentsOf: consumersURL)
        guard var list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw MinniError.invalid("consumers.json is not an array")
        }
        guard let idx = list.firstIndex(where: { ($0["id"] as? String) == targetId }) else {
            throw MinniError.invalid("consumer not found: \\(targetId)")
        }
        list[idx]["tiers"] = ["summaries"]
        let outData = try JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted, .sortedKeys])
        try outData.write(to: consumersURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: consumersURL.path)
        try jsonOut(["downgraded": targetId, "tiers": ["summaries"]])
    } else if mode == "clear-approved" {
        try "[]\\n".write(to: minniDir.appendingPathComponent("approved-clients.json"), atomically: true, encoding: .utf8)
        try jsonOut(["approvedClients": []])
    } else if mode == "narrow-owner-emails" {
        try DataDirectory.updateConfig(at: minniDir) { $0.ownerEmails = [] }
        try jsonOut(["ownerEmails": []])
    } else if mode == "access-log" {
        let recs = try EventStore.reading(directory: minniDir) { ro in
            try ro.accessRecords().map { r -> [String: Any] in
                ["id": r.id, "tool": r.tool, "resultCount": r.resultCount, "withheldCount": r.withheldCount]
            }
        }
        try jsonOut(["count": recs.count, "records": recs])
    } else if mode == "integrity" {
        let counts = try EventStore.reading(directory: minniDir) { ro -> [String: Any] in
            [
                "events": try ro.count("events"),
                "summaries": try ro.count("summaries"),
                "messages": try ro.count("messages"),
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
      timeout: 10_000,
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
        const rpcErrorCode = typeof json?.error?.code === "number" ? json.error.code : null;
        resolve({ status: res.statusCode ?? 0, json, rpcErrorCode, text });
      });
    });
    req.on("timeout", () => {
      req.destroy(new Error("MCP HTTP request timed out after 10000ms"));
    });
    req.on("error", reject);
    req.end(raw);
  });
}

const REQ_SEARCH = { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "search", arguments: { query: "authprobe" } } };
const REQ_TIMELINE = { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "timeline", arguments: { start: "2026-12-01T00:00:00Z", end: "2026-12-31T23:59:59Z" } } };
const REQ_GET_EVENTS = { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "get_events", arguments: { ids: ["allowed-delta", "withheld-item"] } } };
const REQ_GET_CONV = { jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "get_conversation", arguments: { id: "conv-1" } } };
const REQ_TOOLS_LIST = { jsonrpc: "2.0", id: 5, method: "tools/list", params: {} };
const REQ_BATCH = [
  { jsonrpc: "2.0", id: 10, method: "tools/call", params: { name: "search", arguments: { query: "authprobe" } } },
  { jsonrpc: "2.0", id: 11, method: "tools/call", params: { name: "get_events", arguments: { ids: ["allowed-delta"] } } },
];

const STALE_FORBIDDEN = [
  "allowed-delta",
  "allowed delta payload",
  "local-anchor",
  "anchorId",
  "nextCursor",
  "localOnlyWithheld",
  "owner@example.test",
  "peer@other.test",
  "HIDDEN_LOCAL_ONLY_SECRET",
  "HIDDEN_MSG_SECRET",
  "sum-1",
  "conv-1",
  "msg-vis",
  "get_events",
];

async function main() {
  const stamp = new Date().toISOString().replace(/[:.]/g, "-");
  const runDir = path.join(repoRoot, ".styrir", "runs", "desktop-authority-recheck", stamp);
  const minniDir = path.join(runDir, "minni-data");
  const isoHome = path.join(runDir, "home");
  const isoTmp = path.join(runDir, "tmp");
  fs.mkdirSync(minniDir, { recursive: true });
  fs.mkdirSync(isoHome, { recursive: true });
  fs.mkdirSync(isoTmp, { recursive: true });

  const env = { ...process.env, HOME: isoHome, TMPDIR: isoTmp, MINNI_DATA_DIR: minniDir };
  const macDir = path.join(repoRoot, "apps", "mac");

  execFileSync("swift", ["build", "--disable-sandbox"], { cwd: macDir, env, stdio: "pipe" });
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

  const checks = [];
  const assertCheck = (name, ok, detail = {}) => {
    checks.push({ name, ok: Boolean(ok), detail });
  };

  // Binary, SQLite, and dependency fences.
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
  const recordResp = (arm, consumer, endpoint, status, rpcErrorCode = null) => {
    const key = `${arm}::${consumer}::${endpoint}`;
    if (!responseCounts[key]) responseCounts[key] = { authorized200: 0, denied401: 0, denied403: 0, rpcDenied: 0, other: 0 };
    if (status === 200 && rpcErrorCode === null) responseCounts[key].authorized200 += 1;
    else if (status === 200 && rpcErrorCode !== null) responseCounts[key].rpcDenied += 1;
    else if (status === 401) responseCounts[key].denied401 += 1;
    else if (status === 403) responseCounts[key].denied403 += 1;
    else responseCounts[key].other += 1;
  };

  const init = runHelper("init");
  const configPath = path.join(minniDir, "config.json");
  const port = await freePort();
  const srv = await startMinni(minniBin, port, env);

  const callAndCheck = async (checkName, arm, consumerName, token, endpoint, body, spec) => {
    const beforeLog = runHelper("access-log").count;
    const resp = await mcpRpc(port, token, body);
    const afterLog = runHelper("access-log").count;
    recordResp(arm, consumerName, endpoint, resp.status, resp.rpcErrorCode);
    const evalRes = evaluateDesktopAuthorityTransition(spec, {
      status: resp.status,
      text: resp.text,
      accessLogDeltaCount: afterLog - beforeLog,
      rpcErrorCode: resp.rpcErrorCode,
    });
    assertCheck(checkName, evalRes.ok, {
      arm,
      consumer: consumerName,
      endpoint,
      status: resp.status,
      rpcErrorCode: resp.rpcErrorCode,
      accessLogDelta: afterLog - beforeLog,
      failures: evalRes.failures,
    });
    return resp;
  };

  try {
    // Arm 1: Initial authorized success across search/detail/tools/list + unauthenticated denial control.
    await callAndCheck("arm1_unauth_denied_401", "arm1_initial", "unauth", null, "search", REQ_SEARCH, {
      expectedStatus: 401,
      forbiddenTokens: STALE_FORBIDDEN,
      expectedAccessLogDelta: 0,
    });
    await callAndCheck("arm1_cloud_raw_tools_list", "arm1_initial", "cloudRaw", init.cloudRaw.token, "tools/list", REQ_TOOLS_LIST, {
      expectedStatus: 200,
      requiredTokens: ["search", "timeline", "get_events", "get_conversation"],
      expectedAccessLogDelta: 0,
    });
    await callAndCheck("arm1_cloud_raw_search", "arm1_initial", "cloudRaw", init.cloudRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 200,
      requiredTokens: ["allowed-delta", "owner@example.test", "[masked:email]"],
      forbiddenTokens: ["peer@other.test", "HIDDEN_LOCAL_ONLY_SECRET", "local-anchor"],
      expectedAccessLogDelta: 1,
    });
    await callAndCheck("arm1_cloud_raw_timeline", "arm1_initial", "cloudRaw", init.cloudRaw.token, "timeline", REQ_TIMELINE, {
      expectedStatus: 200,
      requiredTokens: ["allowed-delta"],
      forbiddenTokens: ["HIDDEN_LOCAL_ONLY_SECRET", "withheld-item"],
      expectedAccessLogDelta: 1,
    });
    await callAndCheck("arm1_cloud_raw_get_events", "arm1_initial", "cloudRaw", init.cloudRaw.token, "get_events", REQ_GET_EVENTS, {
      expectedStatus: 200,
      requiredTokens: ["allowed-delta", "owner@example.test", "[masked:email]"],
      forbiddenTokens: ["peer@other.test", "HIDDEN_LOCAL_ONLY_SECRET", "withheld-item"],
      expectedAccessLogDelta: 1,
    });
    await callAndCheck("arm1_cloud_raw_get_conversation", "arm1_initial", "cloudRaw", init.cloudRaw.token, "get_conversation", REQ_GET_CONV, {
      expectedStatus: 200,
      requiredTokens: ["conv-1", "msg-vis"],
      forbiddenTokens: ["HIDDEN_MSG_SECRET", "msg-hid"],
      expectedAccessLogDelta: 1,
    });
    await callAndCheck("arm1_cloud_approved_search", "arm1_initial", "cloudApproved", init.cloudApproved.token, "search", REQ_SEARCH, {
      expectedStatus: 200,
      requiredTokens: ["allowed-delta"],
      forbiddenTokens: ["HIDDEN_LOCAL_ONLY_SECRET", "local-anchor"],
      expectedAccessLogDelta: 1,
    });
    await callAndCheck("arm1_cloud_tier_get_events", "arm1_initial", "cloudTier", init.cloudTier.token, "get_events", REQ_GET_EVENTS, {
      expectedStatus: 200,
      requiredTokens: ["allowed-delta"],
      forbiddenTokens: ["HIDDEN_LOCAL_ONLY_SECRET"],
      expectedAccessLogDelta: 1,
    });
    await callAndCheck("arm1_local_raw_search", "arm1_initial", "localRaw", init.localRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 200,
      requiredTokens: ["allowed-delta", "withheld-item"],
      expectedAccessLogDelta: 1,
    });

    // Arm 2: Live policy withdrawal via approved-clients.json (no server restart).
    runHelper("clear-approved");
    for (const [ep, body] of [
      ["search", REQ_SEARCH],
      ["timeline", REQ_TIMELINE],
      ["get_events", REQ_GET_EVENTS],
      ["get_conversation", REQ_GET_CONV],
      ["tools/list", REQ_TOOLS_LIST],
      ["batch", REQ_BATCH],
    ]) {
      await callAndCheck(`arm2_policy_withdrawn_${ep.replace("/", "_")}`, "arm2_policy_withdrawal", "cloudApproved", init.cloudApproved.token, ep, body, {
        expectedStatus: 401,
        forbiddenTokens: STALE_FORBIDDEN,
        expectedAccessLogDelta: 0,
      });
    }
    await callAndCheck("arm2_unaffected_local_search", "arm2_policy_withdrawal", "localRaw", init.localRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 200,
      requiredTokens: ["allowed-delta", "withheld-item"],
      expectedAccessLogDelta: 1,
    });

    // Arm 3: Live recipient tier downgrade (["summaries","raw"] -> ["summaries"], no server restart).
    runHelper("downgrade-tier", init.cloudTier.id);
    const arm3ToolsResp = await callAndCheck("arm3_tier_downgraded_tools_list", "arm3_tier_downgrade", "cloudTier", init.cloudTier.token, "tools/list", REQ_TOOLS_LIST, {
      expectedStatus: 200,
      requiredTokens: ["search", "timeline"],
      expectedAccessLogDelta: 0,
    });
    const arm3ToolNames = (arm3ToolsResp.json?.result?.tools ?? []).map((t) => t.name).sort();
    assertCheck(
      "arm3_tier_downgraded_tools_list_omits_raw_tools",
      JSON.stringify(arm3ToolNames) === JSON.stringify(["search", "timeline"]),
      { listedTools: arm3ToolNames },
    );
    const beforeTierDeniedEvents = runHelper("access-log").records.length;
    await callAndCheck("arm3_tier_downgraded_get_events_denied", "arm3_tier_downgrade", "cloudTier", init.cloudTier.token, "get_events", REQ_GET_EVENTS, {
      expectedStatus: 200,
      expectedRpcErrorCode: -32602,
      requiredTokens: ["raw tier required"],
      forbiddenTokens: STALE_FORBIDDEN,
      expectedAccessLogDelta: 1,
    });
    const afterTierDeniedEvents = runHelper("access-log").records.slice(beforeTierDeniedEvents);
    assertCheck(
      "arm3_tier_downgraded_get_events_audit_zero_counts",
      afterTierDeniedEvents.length === 1 && afterTierDeniedEvents[0].resultCount === 0 && afterTierDeniedEvents[0].withheldCount === 0,
      { records: afterTierDeniedEvents },
    );
    const beforeTierDeniedConv = runHelper("access-log").records.length;
    await callAndCheck("arm3_tier_downgraded_get_conversation_denied", "arm3_tier_downgrade", "cloudTier", init.cloudTier.token, "get_conversation", REQ_GET_CONV, {
      expectedStatus: 200,
      expectedRpcErrorCode: -32602,
      requiredTokens: ["raw tier required"],
      forbiddenTokens: STALE_FORBIDDEN,
      expectedAccessLogDelta: 1,
    });
    const afterTierDeniedConv = runHelper("access-log").records.slice(beforeTierDeniedConv);
    assertCheck(
      "arm3_tier_downgraded_get_conversation_audit_zero_counts",
      afterTierDeniedConv.length === 1 && afterTierDeniedConv[0].resultCount === 0 && afterTierDeniedConv[0].withheldCount === 0,
      { records: afterTierDeniedConv },
    );
    await callAndCheck("arm3_tier_downgraded_search_summaries_only", "arm3_tier_downgrade", "cloudTier", init.cloudTier.token, "search", REQ_SEARCH, {
      expectedStatus: 200,
      requiredTokens: ["sum-1"],
      forbiddenTokens: ["allowed-delta", "HIDDEN_LOCAL_ONLY_SECRET", "local-anchor"],
      expectedAccessLogDelta: 1,
    });

    // Arm 4: Live config.json ownerEmails narrowing (no server restart).
    runHelper("narrow-owner-emails");
    await callAndCheck("arm4_owner_email_narrowed_search", "arm4_config_narrow", "cloudRaw", init.cloudRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 200,
      requiredTokens: ["allowed-delta", "[masked:email]"],
      forbiddenTokens: ["owner@example.test", "peer@other.test", "HIDDEN_LOCAL_ONLY_SECRET", "local-anchor"],
      expectedAccessLogDelta: 1,
    });
    await callAndCheck("arm4_owner_email_narrowed_get_events", "arm4_config_narrow", "cloudRaw", init.cloudRaw.token, "get_events", REQ_GET_EVENTS, {
      expectedStatus: 200,
      requiredTokens: ["allowed-delta", "[masked:email]"],
      forbiddenTokens: ["owner@example.test", "peer@other.test", "HIDDEN_LOCAL_ONLY_SECRET", "withheld-item"],
      expectedAccessLogDelta: 1,
    });

    // Arm 5: Live denied / invalid / missing / symlinked config.json (fail-closed, no server restart).
    const validConfigBackup = fs.readFileSync(configPath, "utf8");
    const externalConfigPath = path.join(runDir, "external-config.json");
    fs.writeFileSync(externalConfigPath, validConfigBackup, "utf8");

    try {
      // 5a: Corrupt JSON config.json
      fs.writeFileSync(configPath, "{corrupt-json", "utf8");
      for (const [ep, body] of [
        ["search", REQ_SEARCH],
        ["timeline", REQ_TIMELINE],
        ["get_events", REQ_GET_EVENTS],
        ["get_conversation", REQ_GET_CONV],
        ["tools/list", REQ_TOOLS_LIST],
        ["batch", REQ_BATCH],
      ]) {
        await callAndCheck(`arm5a_corrupt_config_cloud_${ep.replace("/", "_")}`, "arm5_invalid_config", "cloudRaw", init.cloudRaw.token, ep, body, {
          expectedStatus: 403,
          forbiddenTokens: STALE_FORBIDDEN,
          expectedAccessLogDelta: 0,
        });
      }
      await callAndCheck("arm5a_corrupt_config_local_search", "arm5_invalid_config", "localRaw", init.localRaw.token, "search", REQ_SEARCH, {
        expectedStatus: 403,
        forbiddenTokens: STALE_FORBIDDEN,
        expectedAccessLogDelta: 0,
      });

      // 5b: Permission-denied (chmod 000) config.json
      fs.writeFileSync(configPath, validConfigBackup, "utf8");
      fs.chmodSync(configPath, 0o000);
      await callAndCheck("arm5b_unreadable_config_cloud_search", "arm5_invalid_config", "cloudRaw", init.cloudRaw.token, "search", REQ_SEARCH, {
        expectedStatus: 403,
        forbiddenTokens: STALE_FORBIDDEN,
        expectedAccessLogDelta: 0,
      });
      fs.chmodSync(configPath, 0o600);

      // 5c: Deleted config.json
      fs.unlinkSync(configPath);
      await callAndCheck("arm5c_deleted_config_cloud_search", "arm5_invalid_config", "cloudRaw", init.cloudRaw.token, "search", REQ_SEARCH, {
        expectedStatus: 403,
        forbiddenTokens: STALE_FORBIDDEN,
        expectedAccessLogDelta: 0,
      });

      // 5d: Symlinked config.json
      fs.symlinkSync(externalConfigPath, configPath);
      await callAndCheck("arm5d_symlink_config_cloud_search", "arm5_invalid_config", "cloudRaw", init.cloudRaw.token, "search", REQ_SEARCH, {
        expectedStatus: 403,
        forbiddenTokens: STALE_FORBIDDEN,
        expectedAccessLogDelta: 0,
      });
    } finally {
      try {
        const st = fs.lstatSync(configPath);
        if (st.isSymbolicLink()) {
          fs.unlinkSync(configPath);
        } else {
          fs.chmodSync(configPath, 0o600);
          fs.unlinkSync(configPath);
        }
      } catch { /* ignore */ }
      fs.writeFileSync(configPath, validConfigBackup, { encoding: "utf8", mode: 0o600 });
      fs.chmodSync(configPath, 0o600);
    }

    // Arm 6: Rollback & recovery + live consumer revocation (no server restart).
    await callAndCheck("arm6_rollback_cloud_raw_recovers_narrowed", "arm6_rollback_and_revoke", "cloudRaw", init.cloudRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 200,
      requiredTokens: ["allowed-delta", "[masked:email]"],
      forbiddenTokens: ["owner@example.test", "HIDDEN_LOCAL_ONLY_SECRET", "local-anchor"],
      expectedAccessLogDelta: 1,
    });
    await callAndCheck("arm6_rollback_local_raw_recovers", "arm6_rollback_and_revoke", "localRaw", init.localRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 200,
      requiredTokens: ["allowed-delta", "withheld-item"],
      expectedAccessLogDelta: 1,
    });
    await callAndCheck("arm6_rollback_withdrawn_approved_stays_denied", "arm6_rollback_and_revoke", "cloudApproved", init.cloudApproved.token, "search", REQ_SEARCH, {
      expectedStatus: 401,
      forbiddenTokens: STALE_FORBIDDEN,
      expectedAccessLogDelta: 0,
    });

    // Live consumer revocation of cloudRaw; unaffected localRaw stays 200.
    runHelper("revoke", init.cloudRaw.id);
    for (const [ep, body] of [
      ["search", REQ_SEARCH],
      ["timeline", REQ_TIMELINE],
      ["get_events", REQ_GET_EVENTS],
      ["get_conversation", REQ_GET_CONV],
      ["tools/list", REQ_TOOLS_LIST],
      ["batch", REQ_BATCH],
    ]) {
      await callAndCheck(`arm6_revoked_cloud_raw_${ep.replace("/", "_")}`, "arm6_rollback_and_revoke", "cloudRaw", init.cloudRaw.token, ep, body, {
        expectedStatus: 401,
        forbiddenTokens: STALE_FORBIDDEN,
        expectedAccessLogDelta: 0,
      });
    }
    await callAndCheck("arm6_unaffected_local_after_cloud_revoke", "arm6_rollback_and_revoke", "localRaw", init.localRaw.token, "get_events", REQ_GET_EVENTS, {
      expectedStatus: 200,
      requiredTokens: ["allowed-delta", "withheld-item"],
      expectedAccessLogDelta: 1,
    });

    // Arm 7: Concurrent live in-flight revocation against running minni serve.
    await callAndCheck("arm7_pre_race_authorized_200", "arm7_inflight_race", "cloudRace", init.cloudRace.token, "search", REQ_SEARCH, {
      expectedStatus: 200,
      requiredTokens: ["allowed-delta"],
      forbiddenTokens: ["owner@example.test", "HIDDEN_LOCAL_ONLY_SECRET", "local-anchor"],
      expectedAccessLogDelta: 1,
    });
    const raceLogsBefore = runHelper("access-log").count;
    const raceBodies = [REQ_SEARCH, REQ_GET_EVENTS, REQ_TIMELINE, REQ_GET_CONV];
    const racePromises = [];
    for (let i = 0; i < 16; i += 1) {
      const idx = i % raceBodies.length;
      racePromises.push(mcpRpc(port, init.cloudRace.token, raceBodies[idx]).then((r) => ({ ...r, kindIdx: idx })));
    }
    const revokeAsync = new Promise((resolve, reject) => {
      setTimeout(() => {
        const proc = spawn(helperBin, ["revoke", minniDir, init.cloudRace.id], { env, stdio: "pipe" });
        proc.on("error", reject);
        proc.on("exit", (code) => (code === 0 ? resolve() : reject(new Error(`revoke exited ${code}`))));
      }, 2);
    });
    const [raceResponses] = await Promise.all([Promise.all(racePromises), revokeAsync]);
    const raceLogsAfter = runHelper("access-log").count;
    const raceAccessLogDelta = raceLogsAfter - raceLogsBefore;
    let race200 = 0;
    let race401 = 0;
    let raceClean = true;
    for (const r of raceResponses) {
      recordResp("arm7_inflight_race", "cloudRace", "mixed", r.status, r.rpcErrorCode);
      if (r.status === 200) {
        race200 += 1;
        if (
          r.text.includes("HIDDEN_LOCAL_ONLY_SECRET") ||
          r.text.includes("HIDDEN_MSG_SECRET") ||
          r.text.includes("owner@example.test") ||
          r.text.includes("peer@other.test") ||
          (r.kindIdx === 0 && r.text.includes("local-anchor"))
        ) {
          raceClean = false;
        }
      } else if (r.status === 401) {
        race401 += 1;
        for (const tok of STALE_FORBIDDEN) {
          if (r.text.includes(tok)) raceClean = false;
        }
      } else {
        raceClean = false;
      }
    }
    assertCheck(
      "arm7_concurrent_inflight_revocation_clean",
      raceClean && raceResponses.length === 16 && race401 > 0 && raceAccessLogDelta === race200,
      {
        totalRequests: raceResponses.length,
        preRevoke200: race200,
        postRevoke401: race401,
        raceAccessLogDelta,
      },
    );
    await callAndCheck("arm7_post_race_revoked_401", "arm7_inflight_race", "cloudRace", init.cloudRace.token, "search", REQ_SEARCH, {
      expectedStatus: 401,
      forbiddenTokens: STALE_FORBIDDEN,
      expectedAccessLogDelta: 0,
    });
  } finally {
    await stopMinni(srv);
  }

  // Arm 8: Independent read-only SQLite integrity & audit log check after stopping minni serve.
  const integrity = runHelper("integrity");
  const finalAccessLog = runHelper("access-log");
  assertCheck(
    "arm8_readonly_sqlite_integrity_ok",
    integrity.integrityCheck === "ok" && integrity.events === 3 && integrity.summaries === 1 && integrity.messages === 2,
    { integrity, finalAccessLogCount: finalAccessLog.count },
  );

  const failed = checks.filter((c) => !c.ok);
  const report = {
    ok: failed.length === 0,
    totalChecks: checks.length,
    passedChecks: checks.length - failed.length,
    failedChecks: failed.length,
    responseCounts,
    integrity,
    finalAccessLogCount: finalAccessLog.count,
    checks,
  };
  const reportPath = path.join(runDir, "report.json");
  fs.writeFileSync(reportPath, `${JSON.stringify(report, null, 2)}\n`, "utf8");
  console.log(JSON.stringify({
    ok: report.ok,
    passedChecks: report.passedChecks,
    totalChecks: report.totalChecks,
    failed: failed.map((f) => ({ name: f.name, detail: f.detail })),
    reportPath: path.relative(repoRoot, reportPath),
    sqliteVersion: integrity.sqliteVersion,
    integrityCheck: integrity.integrityCheck,
    finalAccessLogCount: finalAccessLog.count,
    responseCounts,
  }, null, 2));
  if (!report.ok) process.exit(1);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch((err) => {
    console.error(err);
    process.exit(1);
  });
}
