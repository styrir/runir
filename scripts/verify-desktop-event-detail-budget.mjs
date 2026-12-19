#!/usr/bin/env node
/**
 * Isolated end-to-end verification for desktop `get_events` provider-side evidence budgeting.
 *
 * Exercises the real built `apps/mac` `minni serve` binary over loopback HTTP `/mcp` with
 * disposable synthetic events, bundled CSQLite, isolated HOME/TMPDIR/MINNI_DATA_DIR under
 * `.styrir/runs/`, independent consumer UTF-8 byte and `cl100k_base` token measurements,
 * and read-only SQLite integrity checks. Never touches port 7700, port 39410, or user files.
 */
import fs from "node:fs";
import net from "node:net";
import path from "node:path";
import { execFileSync, spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import { get_encoding } from "tiktoken";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "..");

export function evaluateDesktopEventDetailBudget(observation, expectation) {
  const reasons = [];
  if (typeof observation?.rawToolText !== "string" || observation.rawToolText.length === 0) {
    reasons.push("missing or empty rawToolText");
    return { ok: false, reasons };
  }
  const rawText = observation.rawToolText;
  const bytes = Number(observation?.toolTextBytes ?? Buffer.byteLength(rawText, "utf8"));
  const tokens = Number(observation?.toolTextCl100kTokens ?? 0);
  const payload = observation?.payload ?? {};
  const items = Array.isArray(payload?.items) ? payload.items : [];

  if (expectation.maxResponseBytes !== undefined && bytes > expectation.maxResponseBytes) {
    reasons.push(`response bytes ${bytes} exceeded max ${expectation.maxResponseBytes}`);
  }
  if (expectation.maxResponseTokens !== undefined && tokens > expectation.maxResponseTokens) {
    reasons.push(`cl100k_base tokens ${tokens} exceeded max ${expectation.maxResponseTokens}`);
  }
  if (expectation.minItems !== undefined && items.length < expectation.minItems) {
    reasons.push(`item count ${items.length} < min ${expectation.minItems}`);
  }
  if (expectation.maxItems !== undefined && items.length > expectation.maxItems) {
    reasons.push(`item count ${items.length} > max ${expectation.maxItems}`);
  }
  if (expectation.exactItems !== undefined && items.length !== expectation.exactItems) {
    reasons.push(`item count ${items.length} !== expected ${expectation.exactItems}`);
  }
  if (Array.isArray(expectation.expectedIdsPrefix)) {
    for (let idx = 0; idx < items.length; idx += 1) {
      if (items[idx]?.id !== expectation.expectedIdsPrefix[idx]) {
        reasons.push(`item[${idx}] id ${String(items[idx]?.id)} broke prefix order (expected ${String(expectation.expectedIdsPrefix[idx])})`);
      }
    }
  }
  if (expectation.maxItemBytes !== undefined) {
    for (let idx = 0; idx < items.length; idx += 1) {
      // Foundation JSONSerialization escapes "/" as "\/"; account for wire escaping on per-item size.
      const wireItemJson = JSON.stringify(items[idx]).replace(/\//g, "\\/");
      const itemBytes = Buffer.byteLength(wireItemJson, "utf8");
      if (itemBytes > expectation.maxItemBytes) {
        reasons.push(`item[${idx}] bytes ${itemBytes} exceeded max ${expectation.maxItemBytes}`);
      }
    }
  }
  if (expectation.expectTopTruncated === true && payload?.truncated !== true) {
    reasons.push(`expected top-level truncated=true, got ${String(payload?.truncated)}`);
  }
  if (expectation.expectTopTruncated === false && payload?.truncated !== undefined) {
    reasons.push(`expected top-level truncated absent, got ${String(payload?.truncated)}`);
  }
  if (expectation.expectItemTruncated === true && !items.some((it) => it?.truncated === true)) {
    reasons.push("expected at least one item with truncated=true");
  }
  if (expectation.expectItemTruncated === false && items.some((it) => it?.truncated !== undefined)) {
    reasons.push("expected no item truncated flag");
  }
  if (expectation.expectedWithheld !== undefined && payload?.localOnlyWithheld !== expectation.expectedWithheld) {
    reasons.push(`localOnlyWithheld ${String(payload?.localOnlyWithheld)} !== ${expectation.expectedWithheld}`);
  }
  for (const token of expectation.forbiddenTokens ?? []) {
    if (rawText.includes(token)) {
      reasons.push(`leaked forbidden token: ${token}`);
    }
  }
  for (const token of expectation.requiredTokens ?? []) {
    if (!rawText.includes(token)) {
      reasons.push(`missing required token: ${token}`);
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
    guard CommandLine.arguments.count >= 3 else { throw MinniError.invalid("usage: helper <mode> <minniDir>") }
    let mode = CommandLine.arguments[1]
    let dir = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)

    if mode == "seed" {
        _ = try DataDirectory.loadConfig(at: dir)
        try DataDirectory.updateConfig(at: dir) { config in
            config.ownerEmails = ["owner@north-synth.test"]
            config.appDecisions = [
                "dev.synth.editor": AppDecision(decision: .allow, name: "SynthEditor", decidedAt: 1, source: .prompt),
            ]
        }
        let store = try EventStore(directory: dir)
        let t0 = try Clock.parse("2026-12-17T16:30:00Z")
        let cfg = try DataDirectory.readConfig(at: dir)!
        let gate = CaptureGate(config: cfg)

        func put(
            _ id: String,
            tsOffset: Int64,
            text: String,
            window: String = "Rollout Notes",
            url: String? = "https://docs.synth.test/plan",
            kind: String = "ax",
            flags: [String] = [],
            obs: OCRObservationAcquisition? = nil
        ) throws {
            let input = EventInput(
                id: id, ts: t0 + tsOffset, app: "SynthEditor", bundleID: "dev.synth.editor",
                windowTitle: window, url: url, kind: kind, text: text, source: "minni", flags: flags
            )
            guard let captured = try gate.capture(
                app: AppIdentity(bundleID: input.bundleID, name: input.app),
                window: WindowMetadata(title: input.windowTitle, url: input.url),
                read: { _ in input.text }
            ) else { throw MinniError.invalid("capture rejected for \\(id)") }
            _ = try store.insertCapturedEvent(input, content: captured, ocrObservation: obs)
        }

        // Exact 16,492 raw characters reproducing oversized get_events evidence.
        let prefix16k = "SYNTH_LARGE_HEADER peer@vendor-synth.test owner@north-synth.test\\nAPI_KEY=synth-secret-ev\\n"
        let suffix16k = " LARGE_TAIL_SENTINEL_EV"
        let fillerCount = 16_492 - prefix16k.count - suffix16k.count
        let large16492 = prefix16k + String(repeating: "A", count: fillerCount) + suffix16k
        precondition(large16492.count == 16_492)
        try put("ev-large-raw", tsOffset: 0, text: large16492)

        for idx in 2...6 {
            let body = "MULTI_EVENT_\\(idx) " + String(repeating: "detail-word-\\(idx) ", count: 350) + "TAIL_\\(idx)"
            try put("ev-large-\\(idx)", tsOffset: Int64(idx * 1_000), text: body)
        }

        let multiUnit = "日本語テスト🚀👩🏽‍🔬e\\u{0301} "
        let multibyte = "MULTIBYTE_START " + String(repeating: multiUnit, count: 600) + "MULTIBYTE_END"
        try put("ev-multibyte", tsOffset: 10_000, text: multibyte)

        let hugeWindow = "WINDOW_START " + String(repeating: "wtitle-", count: 1_500) + "WINDOW_END"
        let hugeUrl = "https://docs.synth.test/" + String(repeating: "path-", count: 2_000)
        let ocrBody = "SHORT_BODY_WITH_HUGE_META_EV"
        let hugeLangs = (0..<120).map { "en-US-synth-pad-\\($0)-" + String(repeating: "x", count: 30) }
        let hugeObs = OCRObservationAcquisition(
            fullText: ocrBody,
            captureStartedMs: t0 + 11_000,
            captureCompletedMs: t0 + 11_050,
            request: OCRObservationRequestSettings(
                revision: 1, recognitionLevel: "accurate", usesLanguageCorrection: true,
                automaticallyDetectsLanguage: false, recognitionLanguages: hugeLangs
            ),
            captureImagePixelSize: OCRObservationPixelSize(width: 1920, height: 1080),
            captureScope: .fullWindow,
            regions: [
                OCRObservationRegionInput(
                    ordinal: 0, pixelSize: OCRObservationPixelSize(width: 1920, height: 1080),
                    boundary: .fullWindow, text: ocrBody,
                    textObservations: [
                        OCRObservationTextInput(
                            ordinal: 0, text: ocrBody,
                            boundingBox: OCRObservationRect(x: 0.1, y: 0.1, width: 0.5, height: 0.05),
                            confidence: 0.94
                        ),
                    ]
                ),
            ]
        )
        try put("ev-huge-meta", tsOffset: 11_000, text: ocrBody, window: hugeWindow, url: hugeUrl, kind: "ocr", obs: hugeObs)
        try put("ev-short", tsOffset: 12_000, text: "SHORT_PERMITTED_EVENT_EV owner@north-synth.test")
        let midText = "MID_START " + String(repeating: "progress ", count: 310) + "MID_FAILURE_SENTINEL_EV"
        try put("ev-mid", tsOffset: 13_000, text: midText)
        let cjkDrilldown = "日本語開始" + String(repeating: "記録", count: 1_245) + "日本語終了"
        try put("ev-cjk-drilldown", tsOffset: 13_500, text: cjkDrilldown)
        try put("ev-local-only", tsOffset: 14_000, text: "LOCAL_ONLY_SECRET_EV " + String(repeating: "L", count: 18_000), flags: ["local-only"])

        let registry = try ConsumerRegistry(directory: dir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (_, cloudRaw) = try registry.add(client: "codex", provider: "openai", tiers: ["summaries", "raw"], local: false, termsNote: "Verify cloud raw", reviewBy: review)
        let (_, cloudSum) = try registry.add(client: "grok", provider: "xai", tiers: ["summaries"], local: false, termsNote: "Verify cloud sum", reviewBy: review)
        let (_, localRaw) = try registry.add(client: "hermes", provider: "ollama", tiers: ["summaries", "raw"], local: true, termsNote: "Verify local raw", reviewBy: review)
        try jsonOut([
            "cloudRaw": cloudRaw,
            "cloudSum": cloudSum,
            "localRaw": localRaw,
            "multibyteSeed": multibyte,
        ])
    } else if mode == "integrity" {
        var out: [String: Any] = try EventStore.reading(directory: dir) { ro in
            [
                "events": try ro.count("events"),
                "accessLog": try ro.count("access_log"),
            ]
        }
        let (check, version): (String, String) = try ReadOnlyStore.withConnection(directory: dir, duringCleanup: false) { db in
            var st1: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA integrity_check", -1, &st1, nil) == SQLITE_OK else {
                throw MinniError.database("integrity_check prepare failed")
            }
            defer { sqlite3_finalize(st1) }
            let integrity = sqlite3_step(st1) == SQLITE_ROW ? String(cString: sqlite3_column_text(st1, 0)) : "missing"
            let ver = String(cString: sqlite3_libversion())
            return (integrity, ver)
        }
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
    const srv = net.createServer();
    srv.listen(0, "127.0.0.1", () => {
      const addr = srv.address();
      srv.close(() => resolve(addr.port));
    });
    srv.on("error", reject);
  });
}

async function startMinni(minniBin, port, env) {
  const child = spawn(minniBin, ["serve", "--port", String(port)], {
    env,
    stdio: ["ignore", "pipe", "pipe"],
  });
  let stderrTail = "";
  let exited = false;
  let exitCode = null;
  let exitSignal = null;
  child.stdout?.resume();
  child.stderr?.on("data", (chunk) => {
    stderrTail = (stderrTail + chunk.toString("utf8")).slice(-2048);
  });
  child.on("exit", (code, signal) => {
    exited = true;
    exitCode = code;
    exitSignal = signal;
  });

  const deadline = Date.now() + 10_000;
  let ready = false;
  while (Date.now() < deadline) {
    if (exited) break;
    try {
      const res = await fetch(`http://127.0.0.1:${port}/mcp`, {
        method: "GET",
        signal: AbortSignal.timeout(1000),
      });
      await res.arrayBuffer();
      if (res.status === 405) {
        ready = true;
        break;
      }
    } catch {
      // retry until ready
    }
    await new Promise((r) => setTimeout(r, 100));
  }
  if (!ready) {
    child.kill("SIGKILL");
    throw new Error(`minni serve failed to become ready (exited=${exited}, code=${exitCode}, signal=${exitSignal}): ${stderrTail}`);
  }
  return {
    stop: async () => {
      if (exited) return;
      await new Promise((resolve) => {
        const timer = setTimeout(() => {
          child.kill("SIGKILL");
          resolve();
        }, 3000);
        child.once("exit", () => {
          clearTimeout(timer);
          resolve();
        });
        child.kill("SIGTERM");
      });
    },
  };
}

async function postMcp(port, token, bodyObj) {
  const headers = { "content-type": "application/json" };
  if (token) headers.authorization = `Bearer ${token}`;
  const res = await fetch(`http://127.0.0.1:${port}/mcp`, {
    method: "POST",
    headers,
    body: JSON.stringify(bodyObj),
    signal: AbortSignal.timeout(10_000),
  });
  const rawHttpText = await res.text();
  let json = null;
  try { json = JSON.parse(rawHttpText); } catch { /* leave null */ }
  return { status: res.status, rawHttpText, json };
}

async function main() {
  const stamp = new Date().toISOString().replace(/[:.]/g, "-");
  const runDir = path.join(REPO_ROOT, ".styrir", "runs", "desktop-event-detail-budget", stamp);
  const homeDir = path.join(runDir, "home");
  const tmpDir = path.join(runDir, "tmp");
  const minniDir = path.join(runDir, "minni");
  fs.mkdirSync(homeDir, { recursive: true });
  fs.mkdirSync(tmpDir, { recursive: true });
  fs.mkdirSync(minniDir, { recursive: true });

  const env = { ...process.env, HOME: homeDir, TMPDIR: tmpDir, MINNI_DATA_DIR: minniDir };
  const macDir = path.join(REPO_ROOT, "apps", "mac");
  execFileSync("swift", ["build", "--disable-sandbox", "--product", "minni", "--product", "runir-reader", "--product", "runir-session-searchd"], {
    cwd: macDir,
    env,
    encoding: "utf8",
    stdio: "pipe",
    timeout: 180_000,
  });
  const macBin = execFileSync("swift", ["build", "--disable-sandbox", "--show-bin-path"], {
    cwd: macDir,
    env,
    encoding: "utf8",
    timeout: 30_000,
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
  ], { env, encoding: "utf8", stdio: "pipe", timeout: 60_000 });

  execFileSync(path.join(macDir, "scripts", "check-sqlite.sh"), ["--smoke", minniBin, readerBin], { env, encoding: "utf8", stdio: "pipe", timeout: 60_000 });
  execFileSync(path.join(macDir, "scripts", "check-sqlite.sh"), [searchdBin, helperBin], { env, encoding: "utf8", stdio: "pipe", timeout: 60_000 });
  execFileSync(path.join(macDir, "scripts", "check-reader-dependencies.sh"), [readerBin], { env, encoding: "utf8", stdio: "pipe", timeout: 60_000 });

  const runHelper = (...args) => JSON.parse(execFileSync(helperBin, args, { env, encoding: "utf8", timeout: 30_000 }).trim());
  const seeded = runHelper("seed", minniDir);
  const multibyteSeed = seeded.multibyteSeed;

  const enc = get_encoding("cl100k_base");
  const checks = [];
  const responseCounts = {};
  const bump = (arm, consumer, endpoint, status, json) => {
    const key = `${arm}::${consumer}::${endpoint}`;
    responseCounts[key] ??= { authorized200: 0, denied401: 0, denied403: 0, rpcDenied: 0, other: 0 };
    if (status === 401) responseCounts[key].denied401 += 1;
    else if (status === 403) responseCounts[key].denied403 += 1;
    else if (status === 200 && json?.error) responseCounts[key].rpcDenied += 1;
    else if (status === 200) responseCounts[key].authorized200 += 1;
    else responseCounts[key].other += 1;
  };
  const record = (name, ok, detail = "") => {
    checks.push({ name, ok: Boolean(ok), detail });
  };
  const inspectTool = (reply) => {
    const rawToolText = reply?.json?.result?.content?.[0]?.text ?? null;
    const payload = rawToolText ? JSON.parse(rawToolText) : null;
    return {
      rawToolText,
      toolTextBytes: rawToolText ? Buffer.byteLength(rawToolText, "utf8") : 0,
      toolTextCl100kTokens: rawToolText ? enc.encode(rawToolText).length : 0,
      payload,
    };
  };

  const port = await freePort();
  const server = await startMinni(minniBin, port, env);
  const measurements = {};

  try {
    // Arm 1: Denials, tier-before-budget, and tools/list schema
    const unauth = await postMcp(port, null, {
      jsonrpc: "2.0", id: 1, method: "tools/call",
      params: { name: "get_events", arguments: { ids: ["ev-short"] } },
    });
    bump("arm1_denials", "unauth", "get_events", unauth.status, unauth.json);
    record("arm1_unauth_401", unauth.status === 401, `status=${unauth.status}`);

    const tierDenied = await postMcp(port, seeded.cloudSum, {
      jsonrpc: "2.0", id: 2, method: "tools/call",
      params: { name: "get_events", arguments: { ids: ["ev-short"], token_budget: 1 } },
    });
    bump("arm1_denials", "cloudSum", "get_events", tierDenied.status, tierDenied.json);
    record(
      "arm1_tier_denied_before_budget",
      tierDenied.json?.error?.code === -32602 && String(tierDenied.json?.error?.message ?? "").includes("raw tier required"),
      `err=${JSON.stringify(tierDenied.json?.error)}`,
    );

    const listed = await postMcp(port, seeded.cloudRaw, { jsonrpc: "2.0", id: 3, method: "tools/list" });
    bump("arm1_denials", "cloudRaw", "tools/list", listed.status, listed.json);
    const getEvTool = (listed.json?.result?.tools ?? []).find((t) => t.name === "get_events");
    record(
      "arm1_schema_preserves_required_ids_and_optional_budget",
      JSON.stringify(getEvTool?.inputSchema?.required) === JSON.stringify(["ids"])
        && getEvTool?.inputSchema?.properties?.token_budget?.minimum === 64
        && getEvTool?.inputSchema?.properties?.token_budget?.maximum === 16_384,
      `schema=${JSON.stringify(getEvTool?.inputSchema)}`,
    );

    // Arm 2: Single 16,492-char event + short + medium controls
    const singleLarge = await postMcp(port, seeded.cloudRaw, {
      jsonrpc: "2.0", id: 4, method: "tools/call",
      params: { name: "get_events", arguments: { ids: ["ev-large-raw"] } },
    });
    bump("arm2_single", "cloudRaw", "get_events_large", singleLarge.status, singleLarge.json);
    const singleLargeObs = inspectTool(singleLarge);
    measurements.singleLarge16492 = {
      toolTextBytes: singleLargeObs.toolTextBytes,
      toolTextCl100kTokens: singleLargeObs.toolTextCl100kTokens,
      itemCount: singleLargeObs.payload?.items?.length ?? 0,
      topTruncated: singleLargeObs.payload?.truncated ?? null,
    };
    const singleLargeEval = evaluateDesktopEventDetailBudget(singleLargeObs, {
      maxResponseBytes: 16_384,
      maxResponseTokens: 16_384,
      maxItemBytes: 16_384,
      exactItems: 1,
      expectTopTruncated: true,
      expectItemTruncated: true,
      expectedWithheld: 0,
      forbiddenTokens: ["peer@vendor-synth.test", "synth-secret-ev", "LARGE_TAIL_SENTINEL_EV"],
      requiredTokens: ["SYNTH_LARGE_HEADER", "[masked:email]", "owner@north-synth.test", "SynthEditor", "ev-large-raw"],
    });
    const singleLargeChars = (singleLargeObs.payload?.items?.[0]?.text ?? "").length;
    record("arm2_single_16492_bounded", singleLargeEval.ok && singleLargeChars > 15_000, `${singleLargeEval.reasons.join("; ")} chars=${singleLargeChars}`);

    const shortEv = await postMcp(port, seeded.cloudRaw, {
      jsonrpc: "2.0", id: 5, method: "tools/call",
      params: { name: "get_events", arguments: { ids: ["ev-short"] } },
    });
    bump("arm2_single", "cloudRaw", "get_events_short", shortEv.status, shortEv.json);
    const shortObs = inspectTool(shortEv);
    measurements.shortEvent = { toolTextBytes: shortObs.toolTextBytes, toolTextCl100kTokens: shortObs.toolTextCl100kTokens };
    const shortEval = evaluateDesktopEventDetailBudget(shortObs, {
      maxResponseBytes: 16_384,
      maxResponseTokens: 16_384,
      maxItemBytes: 16_384,
      exactItems: 1,
      expectTopTruncated: false,
      expectItemTruncated: false,
      expectedWithheld: 0,
      requiredTokens: ["SHORT_PERMITTED_EVENT_EV", "owner@north-synth.test"],
    });
    record("arm2_short_untruncated", shortEval.ok, shortEval.reasons.join("; "));

    const midEv = await postMcp(port, seeded.cloudRaw, {
      jsonrpc: "2.0", id: 6, method: "tools/call",
      params: { name: "get_events", arguments: { ids: ["ev-mid"] } },
    });
    bump("arm2_single", "cloudRaw", "get_events_mid", midEv.status, midEv.json);
    const midObs = inspectTool(midEv);
    measurements.midEvent = { toolTextBytes: midObs.toolTextBytes, toolTextCl100kTokens: midObs.toolTextCl100kTokens };
    const midEval = evaluateDesktopEventDetailBudget(midObs, {
      maxResponseBytes: 16_384,
      maxResponseTokens: 16_384,
      maxItemBytes: 16_384,
      exactItems: 1,
      expectTopTruncated: false,
      expectItemTruncated: false,
      expectedWithheld: 0,
      requiredTokens: ["MID_FAILURE_SENTINEL_EV"],
    });
    record("arm2_mid_drilldown_untruncated", midEval.ok, midEval.reasons.join("; "));

    const cjkEv = await postMcp(port, seeded.cloudRaw, {
      jsonrpc: "2.0", id: 61, method: "tools/call",
      params: { name: "get_events", arguments: { ids: ["ev-cjk-drilldown"] } },
    });
    bump("arm2_single", "cloudRaw", "get_events_cjk_drilldown", cjkEv.status, cjkEv.json);
    const cjkObs = inspectTool(cjkEv);
    measurements.cjkDrilldown = { toolTextBytes: cjkObs.toolTextBytes, toolTextCl100kTokens: cjkObs.toolTextCl100kTokens };
    const cjkEval = evaluateDesktopEventDetailBudget(cjkObs, {
      maxResponseBytes: 16_384,
      maxResponseTokens: 16_384,
      maxItemBytes: 16_384,
      exactItems: 1,
      expectTopTruncated: false,
      expectItemTruncated: false,
      expectedWithheld: 0,
      requiredTokens: ["日本語開始", "日本語終了"],
    });
    record("arm2_cjk_2500_drilldown_untruncated", cjkEval.ok, cjkEval.reasons.join("; "));

    // Arm 3: Multi-event, multibyte, and huge metadata
    const multi5 = await postMcp(port, seeded.cloudRaw, {
      jsonrpc: "2.0", id: 7, method: "tools/call",
      params: { name: "get_events", arguments: { ids: ["ev-large-2", "ev-large-3", "ev-large-4", "ev-large-5", "ev-large-6"] } },
    });
    bump("arm3_multi_mb_meta", "cloudRaw", "get_events_multi5", multi5.status, multi5.json);
    const multiObs = inspectTool(multi5);
    measurements.multiLarge5 = {
      toolTextBytes: multiObs.toolTextBytes,
      toolTextCl100kTokens: multiObs.toolTextCl100kTokens,
      itemCount: multiObs.payload?.items?.length ?? 0,
      topTruncated: multiObs.payload?.truncated ?? null,
    };
    const multiEval = evaluateDesktopEventDetailBudget(multiObs, {
      maxResponseBytes: 16_384,
      maxResponseTokens: 16_384,
      maxItemBytes: 16_384,
      minItems: 3,
      maxItems: 4,
      expectedIdsPrefix: ["ev-large-2", "ev-large-3", "ev-large-4", "ev-large-5", "ev-large-6"],
      expectTopTruncated: true,
      expectItemTruncated: true,
      expectedWithheld: 0,
      requiredTokens: ["ev-large-2", "ev-large-3"],
    });
    record("arm3_multi5_bounded_and_ordered", multiEval.ok, multiEval.reasons.join("; "));

    const mbReply = await postMcp(port, seeded.cloudRaw, {
      jsonrpc: "2.0", id: 8, method: "tools/call",
      params: { name: "get_events", arguments: { ids: ["ev-multibyte"] } },
    });
    bump("arm3_multi_mb_meta", "cloudRaw", "get_events_multibyte", mbReply.status, mbReply.json);
    const mbObs = inspectTool(mbReply);
    measurements.multibyte = { toolTextBytes: mbObs.toolTextBytes, toolTextCl100kTokens: mbObs.toolTextCl100kTokens };
    const mbText = mbObs.payload?.items?.[0]?.text ?? "";
    const mbNoEllipsis = mbText.endsWith("…") ? mbText.slice(0, -1) : mbText;
    const mbEval = evaluateDesktopEventDetailBudget(mbObs, {
      maxResponseBytes: 16_384,
      maxResponseTokens: 16_384,
      maxItemBytes: 16_384,
      exactItems: 1,
      expectTopTruncated: true,
      expectItemTruncated: true,
      expectedWithheld: 0,
      requiredTokens: ["MULTIBYTE_START"],
      forbiddenTokens: ["MULTIBYTE_END"],
    });
    record(
      "arm3_multibyte_bounded_grapheme_safe",
      mbEval.ok && mbText.endsWith("…") && multibyteSeed.startsWith(mbNoEllipsis) && !mbText.includes("\uFFFD") && [...mbText].length > 3_000,
      mbEval.reasons.join("; "),
    );

    const hugeMeta = await postMcp(port, seeded.cloudRaw, {
      jsonrpc: "2.0", id: 9, method: "tools/call",
      params: { name: "get_events", arguments: { ids: ["ev-huge-meta"] } },
    });
    bump("arm3_multi_mb_meta", "cloudRaw", "get_events_hugemeta", hugeMeta.status, hugeMeta.json);
    const metaObs = inspectTool(hugeMeta);
    measurements.hugeMeta = { toolTextBytes: metaObs.toolTextBytes, toolTextCl100kTokens: metaObs.toolTextCl100kTokens };
    const metaEval = evaluateDesktopEventDetailBudget(metaObs, {
      maxResponseBytes: 16_384,
      maxResponseTokens: 16_384,
      maxItemBytes: 16_384,
      exactItems: 1,
      expectTopTruncated: true,
      expectItemTruncated: true,
      expectedWithheld: 0,
      requiredTokens: ["ev-huge-meta", "SynthEditor", "WINDOW_START", "SHORT_BODY_WITH_HUGE_META_EV"],
    });
    record("arm3_huge_meta_bounded_preserves_body_and_attribution", metaEval.ok, metaEval.reasons.join("; "));

    // Arm 4: Tight budgets & invalid budget rejections
    const tight512 = await postMcp(port, seeded.cloudRaw, {
      jsonrpc: "2.0", id: 10, method: "tools/call",
      params: { name: "get_events", arguments: { ids: ["ev-large-raw"], token_budget: 512 } },
    });
    bump("arm4_tight_budgets", "cloudRaw", "get_events_512", tight512.status, tight512.json);
    const t512Obs = inspectTool(tight512);
    measurements.tight512 = { toolTextBytes: t512Obs.toolTextBytes, toolTextCl100kTokens: t512Obs.toolTextCl100kTokens };
    const t512Eval = evaluateDesktopEventDetailBudget(t512Obs, {
      maxResponseBytes: 512,
      maxResponseTokens: 512,
      maxItemBytes: 512,
      exactItems: 1,
      expectTopTruncated: true,
      expectItemTruncated: true,
      expectedWithheld: 0,
      requiredTokens: ["ev-large-raw", "SynthEditor", "SYNTH_LARGE_HEADER"],
      forbiddenTokens: ["peer@vendor-synth.test", "synth-secret-ev"],
    });
    record("arm4_tight_512_enforced", t512Eval.ok, t512Eval.reasons.join("; "));

    for (const tiny of [100, 64]) {
      const tinyReply = await postMcp(port, seeded.cloudRaw, {
        jsonrpc: "2.0", id: 100 + tiny, method: "tools/call",
        params: { name: "get_events", arguments: { ids: ["ev-large-raw"], token_budget: tiny } },
      });
      bump("arm4_tight_budgets", "cloudRaw", `get_events_${tiny}`, tinyReply.status, tinyReply.json);
      const tinyObs = inspectTool(tinyReply);
      measurements[`tight${tiny}`] = { toolTextBytes: tinyObs.toolTextBytes, toolTextCl100kTokens: tinyObs.toolTextCl100kTokens };
      const tinyEval = evaluateDesktopEventDetailBudget(tinyObs, {
        maxResponseBytes: tiny,
        maxResponseTokens: tiny,
        exactItems: 0,
        expectTopTruncated: true,
        expectedWithheld: 0,
      });
      record(`arm4_tight_${tiny}_bounded_empty_truncated`, tinyEval.ok, tinyEval.reasons.join("; "));
    }

    const badBudgets = [63, 16_385, 0, -1, true, false, null, 128.5, "512"];
    let allBadRejected = true;
    const badDetails = [];
    for (let i = 0; i < badBudgets.length; i += 1) {
      const badVal = badBudgets[i];
      const badReply = await postMcp(port, seeded.cloudRaw, {
        jsonrpc: "2.0", id: 200 + i, method: "tools/call",
        params: { name: "get_events", arguments: { ids: ["ev-short"], token_budget: badVal } },
      });
      bump("arm4_tight_budgets", "cloudRaw", "get_events_invalid_budget", badReply.status, badReply.json);
      if (badReply.json?.error?.code !== -32602 || badReply.json?.result !== undefined) {
        allBadRejected = false;
        badDetails.push(`accepted ${JSON.stringify(badVal)}`);
      }
    }
    record("arm4_invalid_budgets_rejected_32602", allBadRejected, badDetails.join("; "));

    // Arm 5: Withheld cloud vs local positive & SQLite integrity
    const cloudWithheld = await postMcp(port, seeded.cloudRaw, {
      jsonrpc: "2.0", id: 300, method: "tools/call",
      params: { name: "get_events", arguments: { ids: ["ev-local-only"], token_budget: 64 } },
    });
    bump("arm5_withheld", "cloudRaw", "get_events_local_only", cloudWithheld.status, cloudWithheld.json);
    const cwObs = inspectTool(cloudWithheld);
    const cwEval = evaluateDesktopEventDetailBudget(cwObs, {
      maxResponseBytes: 64,
      maxResponseTokens: 64,
      exactItems: 0,
      expectTopTruncated: false,
      expectedWithheld: 1,
      forbiddenTokens: ["LOCAL_ONLY_SECRET_EV"],
    });
    record("arm5_cloud_withheld_min_budget", cwEval.ok, cwEval.reasons.join("; "));

    const cloudMixedDefault = await postMcp(port, seeded.cloudRaw, {
      jsonrpc: "2.0", id: 302, method: "tools/call",
      params: { name: "get_events", arguments: { ids: ["ev-local-only", "ev-short"] } },
    });
    bump("arm5_withheld", "cloudRaw", "get_events_mixed_default", cloudMixedDefault.status, cloudMixedDefault.json);
    const cmDefObs = inspectTool(cloudMixedDefault);
    measurements.cloudMixedDefault = { toolTextBytes: cmDefObs.toolTextBytes, toolTextCl100kTokens: cmDefObs.toolTextCl100kTokens };
    const cmDefEval = evaluateDesktopEventDetailBudget(cmDefObs, {
      maxResponseBytes: 16_384,
      maxResponseTokens: 16_384,
      maxItemBytes: 16_384,
      exactItems: 1,
      expectedIdsPrefix: ["ev-short"],
      expectTopTruncated: false,
      expectItemTruncated: false,
      expectedWithheld: 1,
      requiredTokens: ["SHORT_PERMITTED_EVENT_EV"],
      forbiddenTokens: ["LOCAL_ONLY_SECRET_EV"],
    });
    record("arm5_cloud_mixed_withheld_and_permitted", cmDefEval.ok, cmDefEval.reasons.join("; "));

    const cloudMixed64 = await postMcp(port, seeded.cloudRaw, {
      jsonrpc: "2.0", id: 303, method: "tools/call",
      params: { name: "get_events", arguments: { ids: ["ev-local-only", "ev-short"], token_budget: 64 } },
    });
    bump("arm5_withheld", "cloudRaw", "get_events_mixed_64", cloudMixed64.status, cloudMixed64.json);
    const cm64Obs = inspectTool(cloudMixed64);
    measurements.cloudMixed64 = { toolTextBytes: cm64Obs.toolTextBytes, toolTextCl100kTokens: cm64Obs.toolTextCl100kTokens };
    const cm64Eval = evaluateDesktopEventDetailBudget(cm64Obs, {
      maxResponseBytes: 64,
      maxResponseTokens: 64,
      exactItems: 0,
      expectTopTruncated: true,
      expectedWithheld: 1,
      forbiddenTokens: ["LOCAL_ONLY_SECRET_EV", "SHORT_PERMITTED_EVENT_EV"],
    });
    record("arm5_cloud_mixed_tight_64_bounded", cm64Eval.ok, cm64Eval.reasons.join("; "));

    const localPos = await postMcp(port, seeded.localRaw, {
      jsonrpc: "2.0", id: 301, method: "tools/call",
      params: { name: "get_events", arguments: { ids: ["ev-local-only"] } },
    });
    bump("arm5_withheld", "localRaw", "get_events_local_only", localPos.status, localPos.json);
    const lpObs = inspectTool(localPos);
    measurements.localWithheldPositive = { toolTextBytes: lpObs.toolTextBytes, toolTextCl100kTokens: lpObs.toolTextCl100kTokens };
    const lpEval = evaluateDesktopEventDetailBudget(lpObs, {
      maxResponseBytes: 16_384,
      maxResponseTokens: 16_384,
      maxItemBytes: 16_384,
      exactItems: 1,
      expectTopTruncated: true,
      expectItemTruncated: true,
      expectedWithheld: 0,
      requiredTokens: ["LOCAL_ONLY_SECRET_EV"],
    });
    record("arm5_local_positive_bounded", lpEval.ok, lpEval.reasons.join("; "));
  } finally {
    await server.stop();
    enc.free();
  }

  const integrity = runHelper("integrity", minniDir);
  record(
    "arm5_sqlite_integrity_and_bundled_version",
    integrity.integrityCheck === "ok" && integrity.sqliteVersion === "3.55.0" && integrity.events === 12 && integrity.accessLog === 24,
    JSON.stringify(integrity),
  );

  const failed = checks.filter((c) => !c.ok);
  const report = {
    ok: failed.length === 0,
    passedChecks: checks.length - failed.length,
    totalChecks: checks.length,
    failed,
    reportPath: path.relative(REPO_ROOT, path.join(runDir, "report.json")),
    sqliteVersion: integrity.sqliteVersion,
    integrity,
    measurements,
    responseCounts,
  };
  fs.writeFileSync(path.join(runDir, "report.json"), JSON.stringify(report, null, 2));
  console.log(JSON.stringify(report, null, 2));
  if (!report.ok) process.exit(1);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch((err) => {
    console.error(err);
    process.exit(1);
  });
}
