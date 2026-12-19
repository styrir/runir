#!/usr/bin/env node
/**
 * Isolated end-to-end verification driver for cloud desktop contact masking
 * across summaries, snippets, follow-up reads, metadata, cursors, and errors
 * using the real built `apps/mac` `minni serve` binary and bundled CSQLite.
 *
 * Uses disposable invented synthetic contacts, ephemeral loopback ports, and
 * isolated HOME / TMPDIR / MINNI_DATA_DIR under `.styrir/runs/`. Never touches
 * port 7700, port 39410, live capture, or real user profiles.
 */
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, "..");

export function evaluateDesktopContactMasking({
  status,
  rawText,
  expectedStatus,
  expectedRpcErrorCode = null,
  requiredTokens = [],
  forbiddenTokens = [],
}) {
  const reasons = [];
  if (status !== expectedStatus) {
    reasons.push(`status ${status} !== expected ${expectedStatus}`);
  }
  let parsed = null;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    // Non-JSON responses are allowed only when expectedRpcErrorCode is null
  }
  if (expectedRpcErrorCode !== null) {
    const actualCode = parsed?.error?.code ?? null;
    if (actualCode !== expectedRpcErrorCode) {
      reasons.push(`rpc error code ${actualCode} !== expected ${expectedRpcErrorCode}`);
    }
  }
  for (const token of requiredTokens) {
    if (!rawText.includes(token)) {
      reasons.push(`missing required token: ${token}`);
    }
  }
  for (const token of forbiddenTokens) {
    if (rawText.includes(token)) {
      reasons.push(`leaked forbidden token: ${token}`);
    }
  }
  return { ok: reasons.length === 0, reasons };
}

const HELPER_SWIFT = `
import CSQLite
import Foundation
import MinniCore

func jsonOut(_ obj: Any) throws {
    let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

do {
    guard CommandLine.arguments.count >= 3 else { throw MinniError.invalid("usage: helper <mode> <minniDir> [arg]") }
    let mode = CommandLine.arguments[1]
    let dir = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)

    if mode == "seed" {
        _ = try DataDirectory.loadConfig(at: dir)
        var cfg = MinniConfig()
        cfg.ownerEmails = [" OWNER@north-synth.test "]
        cfg.appDecisions = [
            "dev.synth.mail": AppDecision(decision: .allow, name: "SynthMail", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: dir) { $0 = cfg }

        let store = try EventStore(directory: dir)
        let t0 = try Clock.parse("2026-12-16T10:15:00Z")
        let gate = CaptureGate(config: cfg)

        func cap(_ id: String, ts: Int64, text: String, title: String, flags: [String] = []) throws {
            let input = EventInput(
                id: id, ts: ts, app: "SynthMail", bundleID: "dev.synth.mail",
                windowTitle: title, url: "https://synth.example/peer@vendor-synth.test",
                kind: "ax", text: text, source: "minni", flags: flags
            )
            guard let content = try gate.capture(
                app: AppIdentity(bundleID: input.bundleID, name: input.app),
                window: WindowMetadata(title: input.windowTitle, url: input.url),
                read: { _ in input.text }
            ) else { throw MinniError.invalid("capture rejected for \\(id)") }
            _ = try store.insertCapturedEvent(input, content: content)
        }

        let benign = "build 2026-12-16 10:15:00 date 2026-12-16 port 39410 host 192.168.100.200 pi 3.1415926535 uuid a1b2c3d4-1234-4567-8901-abcdef123456"
        try store.insertSummary(
            id: "sum-cloud-contacts",
            start: t0, end: t0 + 60_000,
            name: "Sync peer@vendor-synth.test and (202) 555\\u{2013}0199",
            text: "cmprobe owner@north-synth.test peer@vendor-synth.test +1\\u{00A0}202\\u{00A0}555\\u{2011}0143 (202) 555-0199 202.555.0188 +44 (0) 20 7946 0192 \\(benign)",
            apps: ["Mail peer@vendor-synth.test"],
            eventIDs: []
        )
        try store.insertSummary(
            id: "sum-cursor-peer@vendor-synth.test",
            start: t0 - 5_000, end: t0 - 1_000,
            name: "Cursor contact id",
            text: "cmprobe cursor summary body",
            apps: ["SynthMail"],
            eventIDs: []
        )
        try store.insertSummary(
            id: "sum-local-only",
            start: t0 + 5_000, end: t0 + 15_000,
            name: "Private local note",
            text: "cmprobe withheld@local-synth.test +44 20 7946 0192",
            apps: ["SynthMail"],
            eventIDs: [],
            flags: ["local-only"]
        )
        try store.insertSummary(
            id: "sum-cred-only",
            start: t0 + 6_000, end: t0 + 7_000,
            name: "Cred check",
            text: "cmprobe sk-proj-abcdefghijklmnop peer@vendor-synth.test",
            apps: ["SynthMail"],
            eventIDs: []
        )

        try cap("ev-cloud-contacts", ts: t0 + 10_000, text: "cmprobe event owner@north-synth.test peer@vendor-synth.test (202) 555-0199 202.555.0188 \\(benign)", title: "Thread peer@vendor-synth.test")
        let anchorText = "cmprobe local anchor base withheld@local-synth.test\\n" + String(repeating: "anchorline ", count: 35)
        try cap("local-anchor", ts: t0 + 20_000, text: anchorText, title: "Delta Window", flags: ["local-only"])
        try cap("allowed-delta", ts: t0 + 25_000, text: anchorText + "\\ncmprobe allowed delta peer@vendor-synth.test", title: "Delta Window")

        try store.insertConversation(id: "conv-local-only", name: "LocalOnlyChat", type: "chat", created: t0, updated: t0 + 10_000, annotations: [], flags: ["local-only"])
        try store.insertMessage(id: "msg-in-local-conv", conversationID: "conv-local-only", role: "user", created: t0 + 1_000, text: "cmprobe convsecret@local-synth.test +1 202 555 0177", sentiment: nil)

        try store.insertConversation(id: "conv-allowed", name: "AllowedChat peer@vendor-synth.test", type: "chat", created: t0, updated: t0 + 10_000, annotations: [])
        try store.insertMessage(id: "msg-202-555-0144", conversationID: "conv-allowed", role: "user", created: t0 + 2_000, text: "cmprobe allowed msg owner@north-synth.test peer@vendor-synth.test", sentiment: nil)

        let reg = try ConsumerRegistry(directory: dir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (cs, csTok) = try reg.add(client: "grok", provider: "xai", tiers: ["summaries"], local: false, termsNote: "Synthetic cloud sum", reviewBy: review)
        let (cr, crTok) = try reg.add(client: "codex", provider: "openai", tiers: ["summaries", "raw"], local: false, termsNote: "Synthetic cloud raw", reviewBy: review)
        let (lr, lrTok) = try reg.add(client: "hermes", provider: "ollama", tiers: ["summaries", "raw"], local: true, termsNote: "Synthetic local raw", reviewBy: review)
        try jsonOut([
            "cloudSum": ["id": cs.id, "token": csTok],
            "cloudRaw": ["id": cr.id, "token": crTok],
            "localRaw": ["id": lr.id, "token": lrTok],
        ])
    } else if mode == "set-owner-emails" {
        let csv = CommandLine.arguments.count >= 4 ? CommandLine.arguments[3] : ""
        let emails = csv.isEmpty ? [] : csv.split(separator: ",").map(String.init)
        try DataDirectory.updateConfig(at: dir) { $0.ownerEmails = emails }
        try jsonOut(["ownerEmails": emails])
    } else if mode == "integrity" {
        let counts: [String: Any] = try EventStore.reading(directory: dir) { store in
            [
                "events": try store.count("events"),
                "summaries": try store.count("summaries"),
                "conversations": try store.count("conversations"),
                "messages": try store.count("messages"),
                "accessLog": try store.count("access_log"),
            ]
        }
        let (check, version) = try ReadOnlyStore.withConnection(directory: dir, duringCleanup: false) { db -> (String, String) in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA integrity_check;", -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw MinniError.database("integrity_check prepare failed")
            }
            defer { sqlite3_finalize(stmt) }
            var res = "unknown"
            if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) {
                res = String(cString: ptr)
            }
            return (res, String(cString: sqlite3_libversion()))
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
  return candidates.find((c) => fs.existsSync(c)) ?? null;
}

function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.listen(0, "127.0.0.1", () => {
      const addr = s.address();
      s.close(() => resolve(addr.port));
    });
    s.on("error", reject);
  });
}

async function stopMinni(proc) {
  if (!proc || proc.exitCode !== null || proc.signalCode !== null) return;
  proc.kill("SIGTERM");
  await new Promise((resolve) => {
    const timer = setTimeout(() => {
      try { proc.kill("SIGKILL"); } catch { /* ignore */ }
      resolve();
    }, 5_000);
    proc.once("exit", () => {
      clearTimeout(timer);
      resolve();
    });
  });
}

async function startMinni(minniBin, port, env) {
  const proc = spawn(minniBin, ["serve", "--port", String(port)], {
    env,
    stdio: ["ignore", "pipe", "pipe"],
  });
  proc.stdout.resume();
  let stderr = "";
  proc.stderr.on("data", (d) => { stderr += d.toString("utf8"); });
  try {
    await new Promise((resolve, reject) => {
      const deadline = Date.now() + 15_000;
      const poll = () => {
        if (proc.exitCode !== null || proc.signalCode !== null) {
          reject(new Error(`minni serve exited early (${proc.exitCode ?? proc.signalCode}): ${stderr}`));
          return;
        }
        if (Date.now() > deadline) {
          reject(new Error(`minni serve startup timeout: ${stderr}`));
          return;
        }
        const req = http.request({ hostname: "127.0.0.1", port, path: "/mcp", method: "GET", timeout: 1_000 }, (res) => {
          res.resume();
          if (res.statusCode === 405) resolve();
          else setTimeout(poll, 100);
        });
        req.on("timeout", () => { req.destroy(); });
        req.on("error", () => setTimeout(poll, 100));
        req.end();
      };
      poll();
    });
    return proc;
  } catch (err) {
    await stopMinni(proc);
    throw err;
  }
}

function postMCP(port, token, body) {
  return new Promise((resolve, reject) => {
    const raw = JSON.stringify(body);
    const headers = { "content-type": "application/json", "content-length": Buffer.byteLength(raw) };
    if (token) headers.authorization = `Bearer ${token}`;
    const req = http.request({ hostname: "127.0.0.1", port, path: "/mcp", method: "POST", headers, timeout: 15_000 }, (res) => {
      res.setEncoding("utf8");
      let data = "";
      res.on("data", (d) => { data += d; });
      res.on("error", reject);
      res.on("end", () => resolve({ status: res.statusCode, text: data }));
    });
    req.on("timeout", () => { req.destroy(new Error("HTTP request timed out")); });
    req.on("error", reject);
    req.write(raw);
    req.end();
  });
}

function parseInnerPayload(rawText) {
  const outer = JSON.parse(rawText);
  if (outer?.result?.content?.[0]?.text) {
    return JSON.parse(outer.result.content[0].text);
  }
  return outer;
}

async function run() {
  const stamp = new Date().toISOString().replace(/[:.]/g, "-");
  const runDir = path.join(REPO_ROOT, ".styrir", "runs", "desktop-contact-masking", stamp);
  const homeDir = path.join(runDir, "home");
  const tmpDir = path.join(runDir, "tmp");
  const minniDir = path.join(runDir, "minni");
  fs.mkdirSync(homeDir, { recursive: true });
  fs.mkdirSync(tmpDir, { recursive: true });
  fs.mkdirSync(minniDir, { recursive: true });

  const env = { ...process.env, HOME: homeDir, TMPDIR: tmpDir, MINNI_DATA_DIR: minniDir };
  const macDir = path.join(REPO_ROOT, "apps", "mac");

  execFileSync("swift", ["build", "--disable-sandbox"], { cwd: macDir, env, stdio: "pipe", timeout: 180_000 });
  const macBin = execFileSync("swift", ["build", "--disable-sandbox", "--show-bin-path"], {
    cwd: macDir, env, encoding: "utf8", timeout: 30_000,
  }).trim();

  const minniBin = path.join(macBin, "minni");
  const readerBin = path.join(macBin, "runir-reader");
  const searchdBin = path.join(macBin, "runir-session-searchd");

  const helperSrc = path.join(runDir, "helper.swift");
  const helperBin = path.join(runDir, "helper");
  fs.writeFileSync(helperSrc, HELPER_SWIFT, "utf8");
  const cPageMap = findCPageLayoutModuleMap(macDir);
  execFileSync("swiftc", [
    "-I", macBin,
    "-I", path.join(macDir, "Sources", "CSQLite", "include"),
    "-I", path.join(macDir, "Sources", "CPageLayout", "include"),
    ...(cPageMap ? ["-Xcc", `-fmodule-map-file=${cPageMap}`] : []),
    helperSrc,
    path.join(macBin, "libMinniCore.a"),
    "-framework", "Security",
    "-framework", "LocalAuthentication",
    "-framework", "Network",
    "-o", helperBin,
  ], { env, stdio: "pipe", timeout: 60_000 });

  execFileSync(path.join(macDir, "scripts", "check-sqlite.sh"), ["--smoke", minniBin, readerBin], { env, stdio: "pipe", timeout: 60_000 });
  execFileSync(path.join(macDir, "scripts", "check-sqlite.sh"), [searchdBin, helperBin], { env, stdio: "pipe", timeout: 60_000 });
  execFileSync(path.join(macDir, "scripts", "check-reader-dependencies.sh"), [readerBin], { env, stdio: "pipe", timeout: 60_000 });

  const runHelper = (...args) => JSON.parse(execFileSync(helperBin, args, { env, encoding: "utf8", timeout: 30_000 }).trim());
  const consumers = runHelper("seed", minniDir);

  const checks = [];
  const responseCounts = {};
  const bump = (arm, consumer, endpoint, status, rawText) => {
    const key = `${arm}::${consumer}::${endpoint}`;
    if (!responseCounts[key]) {
      responseCounts[key] = { authorized200: 0, denied401: 0, denied403: 0, rpcDenied: 0, other: 0 };
    }
    let rpcErr = false;
    try { rpcErr = Boolean(JSON.parse(rawText)?.error); } catch { /* ignore */ }
    if (status === 200 && !rpcErr) responseCounts[key].authorized200 += 1;
    else if (status === 401) responseCounts[key].denied401 += 1;
    else if (status === 403) responseCounts[key].denied403 += 1;
    else if (status === 200 && rpcErr) responseCounts[key].rpcDenied += 1;
    else responseCounts[key].other += 1;
  };
  const assertCheck = (name, ok, detail = {}) => {
    checks.push({ name, ok: Boolean(ok), detail });
  };

  const port = await freePort();
  const srv = await startMinni(minniBin, port, env);
  const onSignal = () => { try { srv.kill("SIGTERM"); } catch { /* ignore */ } process.exit(130); };
  process.once("SIGINT", onSignal);
  process.once("SIGTERM", onSignal);
  const BENIGN = "build 2026-12-16 10:15:00 date 2026-12-16 port 39410 host 192.168.100.200 pi 3.1415926535 uuid a1b2c3d4-1234-4567-8901-abcdef123456";
  const REQ_SEARCH = { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "search", arguments: { query: "cmprobe", limit: 30 } } };
  const REQ_TIMELINE = { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "timeline", arguments: { start: "2026-12-16T10:14:00Z", end: "2026-12-16T10:20:00Z", limit: 30 } } };
  const REQ_GET_EVENTS = { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "get_events", arguments: { ids: ["ev-cloud-contacts", "local-anchor", "allowed-delta"] } } };
  const REQ_CONV_LOCAL = { jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "get_conversation", arguments: { id: "conv-local-only" } } };
  const REQ_CONV_ALLOWED = { jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "get_conversation", arguments: { id: "conv-allowed", limit: 1 } } };

  const callCheck = async (name, arm, consumer, token, endpoint, body, spec) => {
    const res = await postMCP(port, token, body);
    bump(arm, consumer, endpoint, res.status, res.text);
    const ev = evaluateDesktopContactMasking({ status: res.status, rawText: res.text, ...spec });
    assertCheck(name, ev.ok, { status: res.status, reasons: ev.reasons });
    return res;
  };

  let anchorDistinctionObserved;
  try {
    // Arm 1: Initial authorized cloud/local calls + unauth denial control.
    await callCheck("arm1_unauth_denied_401", "arm1_initial", "unauth", null, "search", REQ_SEARCH, {
      expectedStatus: 401,
      forbiddenTokens: ["owner@north-synth.test", "peer@vendor-synth.test", "withheld@local-synth.test"],
    });
    await callCheck("arm1_cloudSum_raw_denied", "arm1_initial", "cloudSum", consumers.cloudSum.token, "get_events", REQ_GET_EVENTS, {
      expectedStatus: 200,
      expectedRpcErrorCode: -32602,
      requiredTokens: ["raw tier required"],
      forbiddenTokens: ["peer@vendor-synth.test", "withheld@local-synth.test"],
    });

    const csSearch = await callCheck("arm1_cloudSum_search_masks_summary_contacts", "arm1_initial", "cloudSum", consumers.cloudSum.token, "search", REQ_SEARCH, {
      expectedStatus: 200,
      requiredTokens: ["owner@north-synth.test", "[masked:email]", "[masked:phone]", BENIGN],
      forbiddenTokens: [
        "peer@vendor-synth.test", "202\u00A0555\u20110143", "0143", "555-0199", "([masked:phone]",
        "202.555.0188", "+44 (0)", "7946 0192", "withheld@local-synth.test", "sk-proj-abcdefghijklmnop",
      ],
    });
    const csSearchItem = parseInnerPayload(csSearch.text).items.find((i) => i.id === "sum-cloud-contacts");
    assertCheck("arm1_cloudSum_search_metadata_masked", csSearchItem?.name === "Sync [masked:email] and [masked:phone]" && csSearchItem?.app === "Mail [masked:email]", {
      name: csSearchItem?.name, app: csSearchItem?.app,
    });

    const crTimeline = await callCheck("arm1_cloudRaw_timeline_masks_all_contacts", "arm1_initial", "cloudRaw", consumers.cloudRaw.token, "timeline", REQ_TIMELINE, {
      expectedStatus: 200,
      requiredTokens: ["owner@north-synth.test", "[masked:email]", "[masked:phone]", BENIGN],
      forbiddenTokens: [
        "peer@vendor-synth.test", "202\u00A0555\u20110143", "0143", "555-0199", "([masked:phone]",
        "202.555.0188", "+44 (0)", "7946 0192", "withheld@local-synth.test", "sk-proj-abcdefghijklmnop",
      ],
    });
    const crTlPayload = parseInnerPayload(crTimeline.text);
    assertCheck(
      "arm1_cloudRaw_timeline_omits_withheld_items",
      !crTlPayload.items.some((i) => i.id === "local-anchor" || i.id === "sum-local-only") && crTlPayload.localOnlyWithheld === 2,
      { itemIds: crTlPayload.items.map((i) => i.id), localOnlyWithheld: crTlPayload.localOnlyWithheld },
    );

    const crEvents = await callCheck("arm1_cloudRaw_get_events_masks_contacts_and_withholds_anchor_item", "arm1_initial", "cloudRaw", consumers.cloudRaw.token, "get_events", REQ_GET_EVENTS, {
      expectedStatus: 200,
      requiredTokens: ["owner@north-synth.test", "[masked:email]", "[masked:phone]", BENIGN],
      forbiddenTokens: ["peer@vendor-synth.test", "555-0199", "([masked:phone]", "202.555.0188", "withheld@local-synth.test"],
    });
    const crEvPayload = parseInnerPayload(crEvents.text);
    assertCheck(
      "arm1_cloudRaw_get_events_omits_local_anchor_item",
      !crEvPayload.items.some((i) => i.id === "local-anchor") && crEvPayload.localOnlyWithheld === 1,
      { itemIds: crEvPayload.items.map((i) => i.id), localOnlyWithheld: crEvPayload.localOnlyWithheld },
    );

    // Explicitly record the withheld item ID vs allowed-delta anchorId distinction across search vs timeline/get_events.
    const crSearch = await callCheck("arm1_cloudRaw_search_hides_local_anchor_id_on_delta", "arm1_initial", "cloudRaw", consumers.cloudRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 200,
      forbiddenTokens: ["peer@vendor-synth.test", "withheld@local-synth.test", "local-anchor", "convsecret@local-synth.test"],
    });
    const crSearchPayload = parseInnerPayload(crSearch.text);
    const crSearchDelta = crSearchPayload.items.find((i) => i.id === "allowed-delta");
    assertCheck("arm1_cloudRaw_search_delta_anchor_nil", crSearchDelta && crSearchDelta.anchorId === undefined, { anchorId: crSearchDelta?.anchorId ?? null });

    anchorDistinctionObserved = {
      cloudSearchWithheldItemAbsent: !crSearchPayload.items.some((i) => i.id === "local-anchor"),
      cloudSearchAllowedDeltaAnchorId: crSearchDelta?.anchorId ?? null,
      cloudTimelineWithheldItemAbsent: !crTlPayload.items.some((i) => i.id === "local-anchor"),
      cloudTimelineAllowedDeltaAnchorId: crTlPayload.items.find((i) => i.id === "allowed-delta")?.anchorId ?? null,
      cloudGetEventsWithheldItemAbsent: !crEvPayload.items.some((i) => i.id === "local-anchor"),
      cloudGetEventsAllowedDeltaAnchorId: crEvPayload.items.find((i) => i.id === "allowed-delta")?.anchorId ?? null,
      cloudGetEventsWithheldCount: crEvPayload.localOnlyWithheld,
    };
    assertCheck(
      "arm1_timeline_and_get_events_anchor_distinction_explicit",
      anchorDistinctionObserved.cloudTimelineWithheldItemAbsent === true
        && anchorDistinctionObserved.cloudTimelineAllowedDeltaAnchorId === "local-anchor"
        && anchorDistinctionObserved.cloudGetEventsWithheldItemAbsent === true
        && anchorDistinctionObserved.cloudGetEventsAllowedDeltaAnchorId === "local-anchor",
      anchorDistinctionObserved,
    );

    // Matching local positives across search, timeline, and get_events: see unmasked contacts, withheld summary,
    // local-anchor item, and local-only conversation while masking credentials.
    const lrSearch = await callCheck("arm1_localRaw_search_positive", "arm1_initial", "localRaw", consumers.localRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 200,
      requiredTokens: ["peer@vendor-synth.test", "202.555.0188", "withheld@local-synth.test", "[masked:openai-key]", "local-anchor"],
      forbiddenTokens: ["sk-proj-abcdefghijklmnop"],
    });
    assertCheck("arm1_localRaw_search_sees_local_anchor_item", parseInnerPayload(lrSearch.text).items.some((i) => i.id === "local-anchor"));

    const lrTimeline = await callCheck("arm1_localRaw_timeline_positive", "arm1_initial", "localRaw", consumers.localRaw.token, "timeline", REQ_TIMELINE, {
      expectedStatus: 200,
      requiredTokens: ["local-anchor", "sum-local-only", "withheld@local-synth.test", "peer@vendor-synth.test", "[masked:openai-key]"],
      forbiddenTokens: ["sk-proj-abcdefghijklmnop"],
    });
    const lrTlItems = parseInnerPayload(lrTimeline.text).items;
    assertCheck(
      "arm1_localRaw_timeline_sees_withheld_items",
      lrTlItems.some((i) => i.id === "local-anchor") && lrTlItems.some((i) => i.id === "sum-local-only"),
      { itemIds: lrTlItems.map((i) => i.id) },
    );

    const lrEvents = await callCheck("arm1_localRaw_get_events_positive", "arm1_initial", "localRaw", consumers.localRaw.token, "get_events", REQ_GET_EVENTS, {
      expectedStatus: 200,
      requiredTokens: ["local-anchor", "withheld@local-synth.test", "peer@vendor-synth.test"],
    });
    assertCheck("arm1_localRaw_get_events_count_3", parseInnerPayload(lrEvents.text).items.length === 3);

    // Arm 2: Metadata, cursors, errors, and local-only conversation follow-up reads.
    await callCheck("arm2_cloudSum_error_masks_email", "arm2_metadata_errors", "cloudSum", consumers.cloudSum.token, "timeline_bad_email", {
      jsonrpc: "2.0", id: 20, method: "tools/call",
      params: { name: "timeline", arguments: { start: "errpeer@vendor-synth.test", end: "2026-12-16T11:00:00Z" } },
    }, {
      expectedStatus: 200,
      expectedRpcErrorCode: -32602,
      requiredTokens: ["[masked:email]"],
      forbiddenTokens: ["errpeer@vendor-synth.test"],
    });
    await callCheck("arm2_cloudSum_error_masks_phone", "arm2_metadata_errors", "cloudSum", consumers.cloudSum.token, "timeline_bad_phone", {
      jsonrpc: "2.0", id: 21, method: "tools/call",
      params: { name: "timeline", arguments: { start: "+1 202 555 0143", end: "2026-12-16T11:00:00Z" } },
    }, {
      expectedStatus: 200,
      expectedRpcErrorCode: -32602,
      requiredTokens: ["[masked:phone]"],
      forbiddenTokens: ["202 555 0143"],
    });
    const tlCursorRes = await callCheck("arm2_cloudSum_timeline_cursor_omits_contact_id", "arm2_metadata_errors", "cloudSum", consumers.cloudSum.token, "timeline_cursor", {
      jsonrpc: "2.0", id: 22, method: "tools/call",
      params: { name: "timeline", arguments: { start: "2026-12-16T10:14:55Z", end: "2026-12-16T10:14:59Z", limit: 1 } },
    }, {
      expectedStatus: 200,
      forbiddenTokens: ["peer@vendor-synth.test"],
    });
    assertCheck("arm2_cloudSum_timeline_nextCursor_absent", parseInnerPayload(tlCursorRes.text).nextCursor === undefined);

    const convAllowedRes = await callCheck("arm2_cloudRaw_get_conversation_masks_id_and_omits_cursor", "arm2_metadata_errors", "cloudRaw", consumers.cloudRaw.token, "get_conversation_allowed", REQ_CONV_ALLOWED, {
      expectedStatus: 200,
      requiredTokens: ["owner@north-synth.test", "[masked:email]", "[masked:phone]"],
      forbiddenTokens: ["peer@vendor-synth.test", "202-555-0144"],
    });
    assertCheck("arm2_cloudRaw_conv_nextCursor_absent", parseInnerPayload(convAllowedRes.text).nextCursor === undefined);

    const convLocalCloud = await callCheck("arm2_cloudRaw_get_conversation_withholds_local_only_conv", "arm2_metadata_errors", "cloudRaw", consumers.cloudRaw.token, "get_conversation_local_only", REQ_CONV_LOCAL, {
      expectedStatus: 200,
      forbiddenTokens: ["convsecret@local-synth.test", "202 555 0177", "msg-in-local-conv"],
    });
    const convLocalCloudPayload = parseInnerPayload(convLocalCloud.text);
    assertCheck("arm2_cloudRaw_local_conv_empty_and_counted", convLocalCloudPayload.items.length === 0 && convLocalCloudPayload.localOnlyWithheld === 1, convLocalCloudPayload);

    const convLocalPos = await callCheck("arm2_localRaw_get_conversation_positive", "arm2_metadata_errors", "localRaw", consumers.localRaw.token, "get_conversation_local_only", REQ_CONV_LOCAL, {
      expectedStatus: 200,
      requiredTokens: ["convsecret@local-synth.test", "msg-in-local-conv"],
    });
    assertCheck("arm2_localRaw_local_conv_count_1", parseInnerPayload(convLocalPos.text).items.length === 1);

    // Arm 3: Live config.json changes WITHOUT restarting minni serve!
    runHelper("set-owner-emails", minniDir, "");
    await callCheck("arm3_live_narrow_owner_emails_masks_owner_on_cloudSum_search", "arm3_live_config", "cloudSum", consumers.cloudSum.token, "search", REQ_SEARCH, {
      expectedStatus: 200,
      requiredTokens: ["[masked:email]", "[masked:phone]", BENIGN],
      forbiddenTokens: ["owner@north-synth.test", "peer@vendor-synth.test", "202.555.0188"],
    });
    await callCheck("arm3_live_narrow_owner_emails_masks_owner_on_cloudRaw_timeline", "arm3_live_config", "cloudRaw", consumers.cloudRaw.token, "timeline", REQ_TIMELINE, {
      expectedStatus: 200,
      requiredTokens: ["[masked:email]", "[masked:phone]"],
      forbiddenTokens: ["owner@north-synth.test", "peer@vendor-synth.test"],
    });

    runHelper("set-owner-emails", minniDir, "peer@vendor-synth.test");
    await callCheck("arm3_live_swap_owner_emails_applies_without_restart", "arm3_live_config", "cloudSum", consumers.cloudSum.token, "search", REQ_SEARCH, {
      expectedStatus: 200,
      requiredTokens: ["peer@vendor-synth.test", "[masked:email]", "[masked:phone]"],
      forbiddenTokens: ["owner@north-synth.test", "202.555.0188", "withheld@local-synth.test"],
    });

    // Arm 4: Corrupt config.json fail-closed (403) + rollback restore without restarting minni serve.
    const cfgPath = path.join(minniDir, "config.json");
    const savedConfig = fs.readFileSync(cfgPath);
    fs.writeFileSync(cfgPath, "{broken-json", "utf8");
    await callCheck("arm4_corrupt_config_fails_closed_403_cloud", "arm4_fail_closed_rollback", "cloudSum", consumers.cloudSum.token, "search", REQ_SEARCH, {
      expectedStatus: 403,
      requiredTokens: ["config unavailable"],
      forbiddenTokens: ["owner@north-synth.test", "peer@vendor-synth.test", "cmprobe"],
    });
    await callCheck("arm4_corrupt_config_fails_closed_403_local", "arm4_fail_closed_rollback", "localRaw", consumers.localRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 403,
      requiredTokens: ["config unavailable"],
      forbiddenTokens: ["withheld@local-synth.test", "cmprobe"],
    });

    // Rollback config.json cleanly -> restores owner@north-synth.test masking rules without restart.
    fs.writeFileSync(cfgPath, savedConfig);
    fs.chmodSync(cfgPath, 0o600);
    runHelper("set-owner-emails", minniDir, "owner@north-synth.test");
    await callCheck("arm4_rollback_restores_cloudSum_rules", "arm4_fail_closed_rollback", "cloudSum", consumers.cloudSum.token, "search", REQ_SEARCH, {
      expectedStatus: 200,
      requiredTokens: ["owner@north-synth.test", "[masked:email]", "[masked:phone]", BENIGN],
      forbiddenTokens: ["peer@vendor-synth.test", "202.555.0188", "withheld@local-synth.test"],
    });
  } finally {
    process.removeListener("SIGINT", onSignal);
    process.removeListener("SIGTERM", onSignal);
    await stopMinni(srv);
  }

  // Arm 5: Independent read-only SQLite integrity check.
  const integrity = runHelper("integrity", minniDir);
  assertCheck("arm5_sqlite_integrity_ok", integrity.integrityCheck === "ok" && typeof integrity.sqliteVersion === "string" && integrity.sqliteVersion.length > 0, integrity);

  const failed = checks.filter((c) => !c.ok);
  const report = {
    ok: failed.length === 0,
    passedChecks: checks.length - failed.length,
    totalChecks: checks.length,
    failed,
    reportPath: path.relative(REPO_ROOT, path.join(runDir, "report.json")),
    sqliteVersion: integrity.sqliteVersion,
    integrity,
    anchorDistinctionObserved,
    responseCounts,
  };
  fs.writeFileSync(path.join(runDir, "report.json"), JSON.stringify(report, null, 2));
  console.log(JSON.stringify(report, null, 2));
  if (!report.ok) process.exit(1);
}

if (process.argv[1] && path.resolve(process.argv[1]) === __filename) {
  run().catch((err) => {
    console.error(err);
    process.exit(1);
  });
}
