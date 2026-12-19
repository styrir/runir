#!/usr/bin/env node
/**
 * Isolated end-to-end verification driver for desktop range Forget over captured and imported records.
 * Exercises the real built `apps/mac` `minni` binary (`minni import`, `minni forget range`,
 * `minni snapshot now`, `minni serve --port <ephemeral>`) and `store-helper` crash interruption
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
 * Pure evaluator seam asserting HTTP status, RPC error code, required outside-range tokens,
 * forbidden forgotten/withheld tokens, and raw on-disk byte counts for a range Forget check.
 */
export function evaluateDesktopRangeForget(spec, observation) {
  const failures = [];
  const text = typeof observation.text === "string" ? observation.text : "";

  if (spec.expectedStatus !== undefined && observation.status !== spec.expectedStatus) {
    failures.push(`status:${observation.status}!=${spec.expectedStatus}`);
  }
  if (spec.expectedRpcErrorCode !== undefined && observation.rpcErrorCode !== spec.expectedRpcErrorCode) {
    failures.push(`rpcErrorCode:${observation.rpcErrorCode}!=${spec.expectedRpcErrorCode}`);
  }
  if (spec.expectedDiskBytes !== undefined && observation.diskBytes !== spec.expectedDiskBytes) {
    failures.push(`diskBytes:${observation.diskBytes}!=${spec.expectedDiskBytes}`);
  }
  for (const token of spec.requiredTokens ?? []) {
    if (token && !text.includes(token)) {
      failures.push(`missing:${token}`);
    }
  }
  for (const token of spec.forbiddenTokens ?? []) {
    if (token && text.includes(token)) {
      failures.push(`leaked:${token}`);
    }
  }

  return { ok: failures.length === 0, failures };
}

const HELPER_SWIFT = `import Darwin
import Foundation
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
    if mode != "integrity" && mode != "check-finishing" && mode != "restore" && mode != "hold-snapshot-lock" {
        try DataDirectory.prepare(minniDir)
    }

    if mode == "seed-captured" {
        _ = try DataDirectory.loadConfig(at: minniDir)
        var config = MinniConfig()
        config.ownerEmails = ["owner@example.test"]
        config.appDecisions = [
            "dev.synth.browser": AppDecision(decision: .allow, name: "SynthBrowser", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: minniDir) { $0 = config }

        let store = try EventStore(directory: minniDir)
        let rangeStart: Int64 = 1_797_415_800_000 // 2026-12-16T10:10:00Z
        let rangeEnd: Int64 = 1_797_416_400_000   // 2026-12-16T10:20:00Z
        let needle = "zqxrangeforget"

        func cap(_ id: String, ts: Int64, text: String, title: String, flags: [String] = []) throws {
            let input = EventInput(
                id: id, ts: ts, app: "SynthBrowser", bundleID: "dev.synth.browser",
                windowTitle: title, kind: "ax", text: text, source: "minni", flags: flags
            )
            _ = try store.insertCapturedEvent(input, content: try makeCaptured(input, config: config))
        }

        // Captured events inside and outside range.
        try cap("ev-cap-before", ts: rangeStart - 1, text: "rfprobe keep_cap_before", title: "Cap Before")
        try cap("ev-cap-in", ts: rangeStart + 10_000, text: "rfprobe \\(needle) cap_in", title: "Cap In")
        try cap("ev-cap-after", ts: rangeEnd + 1, text: "rfprobe keep_cap_after", title: "Cap After")

        // Distinct local-only anchor control INSIDE range + delta 10s later OUTSIDE range.
        let inAnchorBase = "InRange anchor base \\(needle)\\n" + String(repeating: "inanchorline ", count: 30)
        try cap("local-anchor-in", ts: rangeEnd - 5_000, text: inAnchorBase, title: "InRange Delta Window", flags: ["local-only"])
        try cap("ev-delta-after", ts: rangeEnd + 5_000, text: inAnchorBase + "\\nrfprobe keep_delta_after", title: "InRange Delta Window")

        // Distinct local-only anchor control OUTSIDE range + delta 1s later OUTSIDE range.
        let outAnchorBase = "OutRange anchor base\\n" + String(repeating: "outanchorline ", count: 30)
        try cap("local-anchor-outside", ts: rangeStart - 90_000, text: outAnchorBase, title: "OutRange Delta Window", flags: ["local-only"])
        try cap("ev-delta-outside", ts: rangeStart - 89_000, text: outAnchorBase + "\\nrfprobe keep_delta_outside", title: "OutRange Delta Window")

        // Register permitted consumers (local raw, cloud raw, cloud summaries-only).
        let reg = try ConsumerRegistry(directory: minniDir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (localRaw, localTok) = try reg.add(client: "hermes", provider: "ollama", tiers: ["summaries", "raw"], local: true, termsNote: "Synthetic local raw", reviewBy: review)
        let (cloudRaw, cloudTok) = try reg.add(client: "codex", provider: "openai", tiers: ["summaries", "raw"], local: false, termsNote: "Synthetic cloud raw", reviewBy: review)
        let (cloudSum, sumTok) = try reg.add(client: "grok", provider: "xai", tiers: ["summaries"], local: false, termsNote: "Synthetic cloud summaries", reviewBy: review)

        try jsonOut([
            "localRaw": ["id": localRaw.id, "token": localTok],
            "cloudRaw": ["id": cloudRaw.id, "token": cloudTok],
            "cloudSum": ["id": cloudSum.id, "token": sumTok],
        ])
    } else if mode == "seed-config" {
        _ = try DataDirectory.loadConfig(at: minniDir)
        try DataDirectory.updateConfig(at: minniDir) { cfg in
            var decisions = cfg.appDecisions ?? [:]
            decisions["dev.synth.browser"] = AppDecision(decision: .allow, name: "SynthBrowser", decidedAt: 1, source: .prompt)
            cfg.appDecisions = decisions
        }
        let reg = try ConsumerRegistry(directory: minniDir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (localRaw, localTok) = try reg.add(client: "hermes", provider: "ollama", tiers: ["summaries", "raw"], local: true, termsNote: "Synthetic crash local", reviewBy: review)
        try jsonOut(["localRaw": ["id": localRaw.id, "token": localTok]])
    } else if mode == "hold-snapshot-lock" {
        let lockPath = minniDir.appendingPathComponent("snapshot.lock").path
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw MinniError.database("Cannot open snapshot.lock") }
        guard flock(fd, LOCK_EX) == 0 else {
            Darwin.close(fd)
            throw MinniError.database("Cannot lock snapshot.lock")
        }
        print("locked")
        fflush(stdout)
        while getchar() != EOF {}
        _ = flock(fd, LOCK_UN)
        Darwin.close(fd)
    } else if mode == "fts-rebuild" {
        var db: OpaquePointer?
        let dbPath = minniDir.appendingPathComponent("minni.sqlite").path
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw MinniError.database("Cannot open sqlite for FTS rebuild")
        }
        defer { sqlite3_close(db) }
        bundled_sqlite_keep_log(db)
        for sql in [
            "INSERT INTO events_fts(events_fts) VALUES('rebuild');",
            "INSERT INTO summaries_fts(summaries_fts) VALUES('rebuild');",
            "INSERT INTO messages_fts(messages_fts) VALUES('rebuild');",
            "PRAGMA wal_checkpoint(TRUNCATE);",
        ] {
            var err: UnsafeMutablePointer<CChar>?
            guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
                let detail = err.map { String(cString: $0) } ?? "exec failed"
                sqlite3_free(err)
                throw MinniError.database(detail)
            }
        }
        try jsonOut(["rebuilt": true])
    } else if mode == "restore" {
        guard args.count >= 3 else { throw MinniError.invalid("missing snapshot name") }
        try SnapshotRestore.restore(args[2], directory: minniDir)
        try jsonOut(["restored": args[2]])
    } else if mode == "revoke" {
        guard args.count >= 3 else { throw MinniError.invalid("missing consumer id") }
        let reg = try ConsumerRegistry(directory: minniDir)
        try reg.revoke(args[2])
        try jsonOut(["revoked": args[2]])
    } else if mode == "check-finishing" {
        let noticeSize = EventStore.finishingForget(in: minniDir)
        var readRefused = false
        do {
            try ReadOnlyStore.withConnection(directory: minniDir) { _ in }
        } catch let err as CaptureReadError where err == .finishingForget {
            readRefused = true
        }
        try jsonOut(["finishingForget": noticeSize, "readRefused": readRefused])
    } else if mode == "integrity" {
        let counts = try EventStore.reading(directory: minniDir) { ro -> [String: Any] in
            [
                "events": try ro.count("events"),
                "summaries": try ro.count("summaries"),
                "conversations": try ro.count("conversations"),
                "messages": try ro.count("messages"),
            ]
        }
        let (check, version, forgottenRanges, forgottenEventHashes) = try ReadOnlyStore.withConnection(directory: minniDir, duringCleanup: false) { db -> (String, String, Int, Int) in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA integrity_check;", -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw MinniError.database("prepare integrity_check failed")
            }
            defer { sqlite3_finalize(stmt) }
            var result = ""
            if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) {
                result = String(cString: ptr)
            }
            func tableCount(_ sql: String) -> Int {
                var s: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { return 0 }
                defer { sqlite3_finalize(s) }
                return sqlite3_step(s) == SQLITE_ROW ? Int(sqlite3_column_int64(s, 0)) : 0
            }
            return (
                result,
                String(cString: sqlite3_libversion()),
                tableCount("SELECT count(*) FROM forgotten_ranges;"),
                tableCount("SELECT count(*) FROM forgotten_event_hashes;")
            )
        }
        var out = counts
        out["integrityCheck"] = check
        out["sqliteVersion"] = version
        out["forgottenRanges"] = forgottenRanges
        out["forgottenEventHashes"] = forgottenEventHashes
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

function countNeedleInDir(dir, needle) {
  const needleBuf = Buffer.from(needle, "utf8");
  let totalMatches = 0;
  const byFile = {};
  function walk(cur) {
    for (const entry of fs.readdirSync(cur, { withFileTypes: true })) {
      const full = path.join(cur, entry.name);
      if (entry.isDirectory()) {
        walk(full);
      } else if (entry.isFile()) {
        const buf = fs.readFileSync(full);
        let idx = 0;
        let hits = 0;
        while ((idx = buf.indexOf(needleBuf, idx)) !== -1) {
          hits += 1;
          idx += needleBuf.length;
        }
        if (hits > 0) {
          totalMatches += hits;
          byFile[path.relative(dir, full)] = hits;
        }
      }
    }
  }
  walk(dir);
  return { totalMatches, byFile };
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
  await stopMinni({ child, port, getOut: () => out });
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
        const contentText = json?.result?.content?.[0]?.text ?? null;
        let payload = null;
        if (typeof contentText === "string") {
          try { payload = JSON.parse(contentText); } catch { /* ignore */ }
        }
        resolve({ status: res.statusCode ?? 0, json, rpcErrorCode, payload, text });
      });
    });
    req.on("timeout", () => {
      req.destroy(new Error("MCP HTTP request timed out after 10000ms"));
    });
    req.on("error", reject);
    req.end(raw);
  });
}

function writeSyntheticExport(exportDir, needle, includeExtraOutside = false) {
  const events = [
    { id: "ev-imp-before", created: "2026-12-16T10:09:59.000Z", kind: "native_ocr", app: "SynthBrowser", bundle_id: "dev.synth.browser", window_title: "Imp Before", text: "rfprobe keep_imp_before" },
    { id: "ev-imp-in", created: "2026-12-16T10:12:00.000Z", kind: "native_ocr", app: "SynthBrowser", bundle_id: "dev.synth.browser", window_title: "Imp In", text: `rfprobe ${needle} imp_in` },
    { id: "ev-audio-in", created: "2026-12-16T10:14:00.000Z", kind: "native_audio", audio: `rfprobe ${needle} audio_in` },
    { id: "ev-imp-after", created: "2026-12-16T10:20:01.000Z", kind: "native_ocr", app: "SynthBrowser", bundle_id: "dev.synth.browser", window_title: "Imp After", text: "rfprobe keep_imp_after" },
    { id: "ev-audio-outside", created: "2026-12-16T10:25:00.000Z", kind: "native_audio", audio: "rfprobe keep_audio_outside" },
  ];
  if (includeExtraOutside) {
    events.push({
      id: "ev-imp-new-outside", created: "2026-12-16T10:30:00.000Z", kind: "native_ocr",
      app: "SynthBrowser", bundle_id: "dev.synth.browser", window_title: "Imp New Outside",
      text: "rfprobe keep_imp_new_outside",
    });
  }
  const summaries = [
    { id: "sum-before", name: "Sum Before", created: "2026-12-16T10:01:00.000Z", updated: "2026-12-16T10:09:59.000Z", event_ids: ["ev-imp-before"], summary_text: "rfprobe keep_sum_before" },
    { id: "sum-overlap-start", name: "Sum Overlap Start", created: "2026-12-16T10:08:00.000Z", updated: "2026-12-16T10:10:00.000Z", event_ids: [], summary_text: `rfprobe ${needle} sum_overlap_start` },
    { id: "sum-overlap-end", name: "Sum Overlap End", created: "2026-12-16T10:20:00.000Z", updated: "2026-12-16T10:22:00.000Z", event_ids: [], summary_text: `rfprobe ${needle} sum_overlap_end` },
    { id: "sum-in", name: `Sum In ${needle}`, created: "2026-12-16T10:11:00.000Z", updated: "2026-12-16T10:15:00.000Z", event_ids: ["ev-imp-in"], summary_text: `rfprobe ${needle} sum_in` },
    { id: "sum-withheld-in", name: "Sum Withheld In", created: "2026-12-16T10:13:00.000Z", updated: "2026-12-16T10:16:00.000Z", event_ids: ["ev-audio-in"], summary_text: `rfprobe ${needle} sum_withheld_in` },
    { id: "sum-derived-outside", name: "Sum Derived Outside", created: "2026-12-16T10:24:00.000Z", updated: "2026-12-16T10:26:00.000Z", event_ids: ["ev-imp-in"], summary_text: `rfprobe ${needle} sum_derived_outside` },
    { id: "sum-after", name: "Sum After", created: "2026-12-16T10:20:01.000Z", updated: "2026-12-16T10:28:00.000Z", event_ids: ["ev-imp-after"], summary_text: "rfprobe keep_sum_after" },
    { id: "sum-withheld-outside", name: "Sum Withheld Outside", created: "2026-12-16T10:25:00.000Z", updated: "2026-12-16T10:27:00.000Z", event_ids: ["ev-audio-outside"], summary_text: "rfprobe keep_withheld_outside" },
  ];
  const conversations = [
    {
      id: "conv-in", name: `InRange Chat ${needle}`, type: "chat",
      created: "2026-12-16T10:11:00.000Z", updated: "2026-12-16T10:18:00.000Z",
      annotation_texts: [`ann ${needle} conv_in`],
      messages: [
        { id: "msg-in-1", role: "user", created: "2026-12-16T10:12:00.000Z", text: `rfprobe ${needle} msg_in_1` },
        { id: "msg-in-2", role: "assistant", created: "2026-12-16T10:18:00.000Z", text: `rfprobe ${needle} msg_in_2` },
      ],
    },
    {
      id: "conv-cross", name: "Cross Range Chat", type: "chat",
      created: "2026-12-16T10:05:00.000Z", updated: "2026-12-16T10:25:00.000Z",
      annotation_texts: [`cross_ann ${needle}`],
      messages: [
        { id: "msg-cross-before", role: "user", created: "2026-12-16T10:09:59.000Z", text: "rfprobe keep_cross_before" },
        { id: "msg-cross-at-start", role: "user", created: "2026-12-16T10:10:00.000Z", text: `rfprobe ${needle} cross_at_start` },
        { id: "msg-cross-mid", role: "assistant", created: "2026-12-16T10:15:00.000Z", text: `rfprobe ${needle} cross_mid` },
        { id: "msg-cross-at-end", role: "user", created: "2026-12-16T10:20:00.000Z", text: `rfprobe ${needle} cross_at_end` },
        { id: "msg-cross-after", role: "assistant", created: "2026-12-16T10:20:01.000Z", text: "rfprobe keep_cross_after" },
      ],
    },
    {
      id: "conv-outside", name: "Outside Chat", type: "chat",
      created: "2026-12-16T10:25:00.000Z", updated: "2026-12-16T10:26:00.000Z",
      annotation_texts: [],
      messages: [
        { id: "msg-outside-1", role: "user", created: "2026-12-16T10:25:30.000Z", text: "rfprobe keep_msg_outside" },
      ],
    },
  ];
  fs.writeFileSync(path.join(exportDir, "workstream_events.jsonl"), `${events.map((o) => JSON.stringify(o)).join("\n")}\n`, "utf8");
  fs.writeFileSync(path.join(exportDir, "workstream_summaries.jsonl"), `${summaries.map((o) => JSON.stringify(o)).join("\n")}\n`, "utf8");
  fs.writeFileSync(path.join(exportDir, "conversations.json"), JSON.stringify(conversations), "utf8");
}

async function main() {
  const stamp = new Date().toISOString().replace(/[:.]/g, "-");
  const runDir = path.join(repoRoot, ".styrir", "runs", "desktop-range-forget", stamp);
  const minniDir = path.join(runDir, "minni-data");
  const minniDirCrash = path.join(runDir, "minni-crash-data");
  const exportDir = path.join(runDir, "export");
  const isoHome = path.join(runDir, "home");
  const isoTmp = path.join(runDir, "tmp");
  for (const d of [minniDir, minniDirCrash, exportDir, isoHome, isoTmp]) {
    fs.mkdirSync(d, { recursive: true });
  }

  const env = { ...process.env, HOME: isoHome, TMPDIR: isoTmp, MINNI_DATA_DIR: minniDir };
  const envCrash = { ...process.env, HOME: isoHome, TMPDIR: isoTmp, MINNI_DATA_DIR: minniDirCrash };
  const macDir = path.join(repoRoot, "apps", "mac");

  execFileSync("swift", ["build", "--disable-sandbox"], { cwd: macDir, env, stdio: "pipe", timeout: 180_000 });
  const macBin = execFileSync("swift", ["build", "--disable-sandbox", "--show-bin-path"], {
    cwd: macDir,
    env,
    encoding: "utf8",
    timeout: 30_000,
  }).trim();
  const minniBin = path.join(macBin, "minni");
  const readerBin = path.join(macBin, "runir-reader");
  const searchdBin = path.join(macBin, "runir-session-searchd");
  const storeHelperBin = path.join(macBin, "store-helper");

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
  execFileSync("swiftc", swiftcArgs, { env, stdio: "pipe", timeout: 60_000 });

  const runHelper = (mode, targetDir, extra) => {
    const args = extra ? [mode, targetDir, extra] : [mode, targetDir];
    return JSON.parse(execFileSync(helperBin, args, {
      env: { ...env, MINNI_DATA_DIR: targetDir },
      encoding: "utf8",
      timeout: 30_000,
    }));
  };

  const checks = [];
  const assertCheck = (name, ok, detail = {}) => {
    checks.push({ name, ok: Boolean(ok), detail });
  };

  // Binary, bundled SQLite, and reader dependency fences.
  execFileSync("zsh", [path.join(macDir, "scripts", "check-sqlite.sh"), "--smoke", minniBin, readerBin], { env, stdio: "pipe", timeout: 30_000 });
  const buildSmoke = execFileSync(minniBin, ["--build-smoke"], { env, encoding: "utf8", timeout: 30_000 }).trim();
  assertCheck(
    "bundled_sqlite_smoke_minni_and_reader",
    buildSmoke.includes("ENABLE_FTS5") && buildSmoke.includes("SECURE_DELETE"),
    { sqliteBuildSmoke: buildSmoke.split("\n").slice(0, 4) },
  );
  execFileSync("zsh", [path.join(macDir, "scripts", "check-sqlite.sh"), searchdBin, storeHelperBin, helperBin], { env, stdio: "pipe", timeout: 30_000 });
  assertCheck("bundled_sqlite_searchd_store_helper_and_helper", true, { binaries: ["runir-session-searchd", "store-helper", "helper"] });
  execFileSync("zsh", [path.join(macDir, "scripts", "check-reader-dependencies.sh"), readerBin], { env, stdio: "pipe", timeout: 30_000 });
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

  const T_START = "2026-12-16T10:10:00.000Z";
  const T_END = "2026-12-16T10:20:00.000Z";
  const RANGE_START_MS = 1_797_415_800_000;
  const RANGE_END_MS = 1_797_416_400_000;
  const NEEDLE = "zqxrangeforget";

  const FORGOTTEN_TOKENS = [
    NEEDLE,
    "ev-cap-in",
    "local-anchor-in",
    "ev-imp-in",
    "ev-audio-in",
    "sum-in",
    "sum-overlap-start",
    "sum-overlap-end",
    "sum-withheld-in",
    "sum-derived-outside",
    "conv-in",
    "msg-in-1",
    "msg-in-2",
    "msg-cross-at-start",
    "msg-cross-mid",
    "msg-cross-at-end",
  ];
  const KEEP_COMMON = [
    "keep_cap_before",
    "keep_cap_after",
    "keep_imp_before",
    "keep_imp_after",
    "keep_sum_before",
    "keep_sum_after",
    "keep_cross_before",
    "keep_cross_after",
    "keep_msg_outside",
    "keep_delta_after",
    "keep_delta_outside",
  ];

  // Arm 1: Seed captured + imported corpus, snapshot + restore copy, and verify pre-Forget controls on live minni serve.
  const consumers = runHelper("seed-captured", minniDir);
  writeSyntheticExport(exportDir, NEEDLE, false);
  const firstImportOut = execFileSync(minniBin, ["import", exportDir], { env, encoding: "utf8", timeout: 30_000 }).trim();
  assertCheck(
    "arm1_initial_import_counts",
    firstImportOut.includes("imported events=5 summaries=8 conversations=3 messages=8"),
    { firstImportOut },
  );
  const snapOut = execFileSync(minniBin, ["snapshot", "now"], { env, encoding: "utf8", timeout: 30_000 }).trim();
  const snapName = snapOut.split(/\s+/)[0];
  const restoreCopyDir = path.join(minniDir, "pre-restore-seed");
  fs.mkdirSync(restoreCopyDir, { recursive: true });
  fs.copyFileSync(path.join(minniDir, "snapshots", snapName), path.join(restoreCopyDir, "minni.sqlite"));

  const preDisk = countNeedleInDir(minniDir, NEEDLE);
  assertCheck("arm1_pre_forget_needle_present_on_disk", preDisk.totalMatches > 0 && Object.keys(preDisk.byFile).length >= 3, preDisk);

  const port1 = await freePort();
  let srv1 = null;
  const REQ_SEARCH = { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "search", arguments: { query: "rfprobe", limit: 50 } } };
  const REQ_SEARCH_PAGE1 = { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "search", arguments: { query: "rfprobe", limit: 2 } } };
  const REQ_TIMELINE = { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "timeline", arguments: { start: "2026-12-16T10:00:00.000Z", end: "2026-12-16T10:35:00.000Z", limit: 50 } } };
  const REQ_TIMELINE_FORGOTTEN = { jsonrpc: "2.0", id: 13, method: "tools/call", params: { name: "timeline", arguments: { start: T_START, end: T_END, limit: 50 } } };
  const REQ_GET_FORGOTTEN = { jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "get_events", arguments: { ids: ["ev-cap-in", "local-anchor-in", "ev-imp-in", "ev-audio-in", "ev-delta-after"] } } };
  const REQ_CONV_IN = { jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "get_conversation", arguments: { id: "conv-in" } } };
  const REQ_CONV_CROSS = { jsonrpc: "2.0", id: 6, method: "tools/call", params: { name: "get_conversation", arguments: { id: "conv-cross" } } };
  const REQ_CONV_CROSS_P1 = { jsonrpc: "2.0", id: 7, method: "tools/call", params: { name: "get_conversation", arguments: { id: "conv-cross", limit: 1 } } };
  const REQ_TOOLS = { jsonrpc: "2.0", id: 8, method: "tools/list", params: {} };

  const callCheck = async (name, arm, consumerName, token, endpoint, body, spec, currentPort) => {
    const resp = await mcpRpc(currentPort, token, body);
    recordResp(arm, consumerName, endpoint, resp.status, resp.rpcErrorCode);
    const evalRes = evaluateDesktopRangeForget(spec, {
      status: resp.status,
      rpcErrorCode: resp.rpcErrorCode,
      text: resp.text,
      diskBytes: spec.expectedDiskBytes !== undefined ? countNeedleInDir(minniDir, NEEDLE).totalMatches : undefined,
    });
    assertCheck(name, evalRes.ok, {
      arm, consumer: consumerName, endpoint, status: resp.status, rpcErrorCode: resp.rpcErrorCode, failures: evalRes.failures,
    });
    return resp;
  };

  try {
    srv1 = await startMinni(minniBin, port1, env);
    // Authorization & deliberate denial controls.
    await callCheck("arm1_unauth_denied_401", "arm1_pre_forget", "unauth", null, "search", REQ_SEARCH, {
      expectedStatus: 401, expectedRpcErrorCode: null, forbiddenTokens: [NEEDLE, "keep_sum_before"],
    }, port1);
    await callCheck("arm1_tools_list_no_forget_tool", "arm1_pre_forget", "localRaw", consumers.localRaw.token, "tools/list", REQ_TOOLS, {
      expectedStatus: 200, expectedRpcErrorCode: null, requiredTokens: ["search", "timeline", "get_events", "get_conversation"], forbiddenTokens: ["forget"],
    }, port1);
    await callCheck("arm1_mcp_forget_tool_rejected", "arm1_pre_forget", "localRaw", consumers.localRaw.token, "forget", {
      jsonrpc: "2.0", id: 9, method: "tools/call", params: { name: "forget", arguments: {} },
    }, {
      expectedStatus: 200, expectedRpcErrorCode: -32602, requiredTokens: ["Unknown tool"],
    }, port1);
    await callCheck("arm1_cloud_sum_raw_denied", "arm1_pre_forget", "cloudSum", consumers.cloudSum.token, "get_events", REQ_GET_FORGOTTEN, {
      expectedStatus: 200, expectedRpcErrorCode: -32602, requiredTokens: ["raw tier required"], forbiddenTokens: [NEEDLE],
    }, port1);

    // Pre-Forget positive controls (localRaw sees everything including needle; cloudRaw sees visible needle & hides local-only anchors/audio/withheld).
    await callCheck("arm1_pre_local_search_sees_seeded", "arm1_pre_forget", "localRaw", consumers.localRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 200, expectedRpcErrorCode: null, requiredTokens: [NEEDLE, "sum-in", "sum-derived-outside", "msg-cross-mid", "local-anchor-in", "local-anchor-outside", "keep_audio_outside", "keep_withheld_outside"],
    }, port1);
    await callCheck("arm1_pre_cloud_search_hides_local_anchors_and_withheld", "arm1_pre_forget", "cloudRaw", consumers.cloudRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 200, expectedRpcErrorCode: null,
      requiredTokens: [NEEDLE, "sum-in", "sum-derived-outside", "keep_delta_outside"],
      forbiddenTokens: ["local-anchor-in", "local-anchor-outside", "ev-audio-in", "sum-withheld-in", "keep_audio_outside", "keep_withheld_outside"],
    }, port1);
    const p1Search = await mcpRpc(port1, consumers.localRaw.token, REQ_SEARCH_PAGE1);
    recordResp("arm1_pre_forget", "localRaw", "search_cursor", p1Search.status, p1Search.rpcErrorCode);
    const preSearchCursor = p1Search.payload?.nextCursor ?? null;
    const p1Conv = await mcpRpc(port1, consumers.localRaw.token, REQ_CONV_CROSS_P1);
    recordResp("arm1_pre_forget", "localRaw", "conv_cursor", p1Conv.status, p1Conv.rpcErrorCode);
    const preConvCursor = p1Conv.payload?.nextCursor ?? null;
    assertCheck("arm1_captured_pre_forget_cursors", Boolean(preSearchCursor && preConvCursor), {
      hasSearchCursor: Boolean(preSearchCursor), hasConvCursor: Boolean(preConvCursor),
    });

    // Arm 2: Run REAL existing owner CLI `minni forget range <T_START> <T_END>` while minni serve is live!
    const forgetOut = execFileSync(minniBin, ["forget", "range", T_START, T_END], { env, encoding: "utf8", timeout: 30_000 }).trim();
    assertCheck("arm2_cli_forget_range_succeeded", forgetOut === "forgot", { forgetOut });

    // Live post-Forget API readbacks (NO restart yet): localRaw, cloudRaw, cloudSum + cloud withheld counts + pre-Forget cursors.
    await callCheck("arm2_post_local_search_clean", "arm2_post_forget_live", "localRaw", consumers.localRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 200, expectedRpcErrorCode: null, requiredTokens: [...KEEP_COMMON, "local-anchor-outside", "keep_audio_outside", "keep_withheld_outside"], forbiddenTokens: FORGOTTEN_TOKENS,
    }, port1);
    await callCheck("arm2_post_cloud_search_clean_and_anchor_hidden", "arm2_post_forget_live", "cloudRaw", consumers.cloudRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 200, expectedRpcErrorCode: null,
      requiredTokens: KEEP_COMMON,
      forbiddenTokens: [...FORGOTTEN_TOKENS, "local-anchor-outside", "keep_audio_outside", "keep_withheld_outside"],
    }, port1);
    await callCheck("arm2_post_cloud_sum_search_clean", "arm2_post_forget_live", "cloudSum", consumers.cloudSum.token, "search", REQ_SEARCH, {
      expectedStatus: 200, expectedRpcErrorCode: null,
      requiredTokens: ["keep_sum_before", "keep_sum_after"],
      forbiddenTokens: [...FORGOTTEN_TOKENS, "keep_cap_before", "keep_withheld_outside"],
    }, port1);
    await callCheck("arm2_post_local_timeline_clean", "arm2_post_forget_live", "localRaw", consumers.localRaw.token, "timeline", REQ_TIMELINE, {
      expectedStatus: 200, expectedRpcErrorCode: null, requiredTokens: ["keep_sum_before", "keep_sum_after", "keep_cap_before", "keep_cap_after"], forbiddenTokens: FORGOTTEN_TOKENS,
    }, port1);
    const cloudForgottenTimeline = await callCheck("arm2_post_cloud_timeline_forgotten_range_zero_withheld", "arm2_post_forget_live", "cloudRaw", consumers.cloudRaw.token, "timeline", REQ_TIMELINE_FORGOTTEN, {
      expectedStatus: 200, expectedRpcErrorCode: null, forbiddenTokens: FORGOTTEN_TOKENS,
    }, port1);
    assertCheck(
      "arm2_post_cloud_timeline_forgotten_range_empty_and_zero_withheld",
      Array.isArray(cloudForgottenTimeline.payload?.items) && cloudForgottenTimeline.payload.items.length === 0 && cloudForgottenTimeline.payload?.localOnlyWithheld === 0,
      { payload: cloudForgottenTimeline.payload },
    );
    await callCheck("arm2_post_local_get_events_clean_no_forgotten_anchor", "arm2_post_forget_live", "localRaw", consumers.localRaw.token, "get_events", REQ_GET_FORGOTTEN, {
      expectedStatus: 200, expectedRpcErrorCode: null, requiredTokens: ["ev-delta-after"], forbiddenTokens: FORGOTTEN_TOKENS,
    }, port1);
    const cloudForgottenEvents = await callCheck("arm2_post_cloud_get_events_forgotten_zero_withheld", "arm2_post_forget_live", "cloudRaw", consumers.cloudRaw.token, "get_events", REQ_GET_FORGOTTEN, {
      expectedStatus: 200, expectedRpcErrorCode: null, requiredTokens: ["ev-delta-after"], forbiddenTokens: FORGOTTEN_TOKENS,
    }, port1);
    assertCheck(
      "arm2_post_cloud_get_events_localOnlyWithheld_zero",
      cloudForgottenEvents.payload?.localOnlyWithheld === 0,
      { localOnlyWithheld: cloudForgottenEvents.payload?.localOnlyWithheld },
    );
    const convInResp = await callCheck("arm2_post_cloud_conv_in_empty", "arm2_post_forget_live", "cloudRaw", consumers.cloudRaw.token, "get_conversation", REQ_CONV_IN, {
      expectedStatus: 200, expectedRpcErrorCode: null, forbiddenTokens: FORGOTTEN_TOKENS,
    }, port1);
    assertCheck(
      "arm2_post_cloud_conv_in_empty_payload",
      Array.isArray(convInResp.payload?.items) && convInResp.payload.items.length === 0 && convInResp.payload?.localOnlyWithheld === 0,
      { payload: convInResp.payload },
    );
    await callCheck("arm2_post_local_conv_cross_boundaries", "arm2_post_forget_live", "localRaw", consumers.localRaw.token, "get_conversation", REQ_CONV_CROSS, {
      expectedStatus: 200, expectedRpcErrorCode: null, requiredTokens: ["msg-cross-before", "msg-cross-after"], forbiddenTokens: FORGOTTEN_TOKENS,
    }, port1);
    await callCheck("arm2_pre_forget_search_cursor_invalidated", "arm2_post_forget_live", "localRaw", consumers.localRaw.token, "search_cursor", {
      jsonrpc: "2.0", id: 10, method: "tools/call", params: { name: "search", arguments: { query: "rfprobe", cursor: preSearchCursor } },
    }, {
      expectedStatus: 200, expectedRpcErrorCode: null, forbiddenTokens: FORGOTTEN_TOKENS,
    }, port1);
    await callCheck("arm2_pre_forget_conv_cursor_invalidated", "arm2_post_forget_live", "cloudRaw", consumers.cloudRaw.token, "conv_cursor", {
      jsonrpc: "2.0", id: 11, method: "tools/call", params: { name: "get_conversation", arguments: { id: "conv-cross", cursor: preConvCursor } },
    }, {
      expectedStatus: 200, expectedRpcErrorCode: null, requiredTokens: ["msg-cross-after"], forbiddenTokens: FORGOTTEN_TOKENS,
    }, port1);
  } finally {
    await stopMinni(srv1);
  }

  // Arm 3: On-disk raw byte scan + FTS5 rebuild + re-import + restart minni serve!
  const postForgetDisk = countNeedleInDir(minniDir, NEEDLE);
  assertCheck("arm3_zero_raw_disk_bytes_after_forget", postForgetDisk.totalMatches === 0, postForgetDisk);

  runHelper("fts-rebuild", minniDir);
  writeSyntheticExport(exportDir, NEEDLE, true);
  const reimportOut = execFileSync(minniBin, ["import", exportDir], { env, encoding: "utf8", timeout: 30_000 }).trim();
  assertCheck(
    "arm3_reimport_blocks_forgotten_and_imports_only_new_outside",
    reimportOut.includes("imported events=1 summaries=0 conversations=0 messages=0") && reimportOut.includes('"forgotten"'),
    { reimportOut },
  );
  const postReimportDisk = countNeedleInDir(minniDir, NEEDLE);
  assertCheck("arm3_zero_raw_disk_bytes_after_fts_rebuild_and_reimport", postReimportDisk.totalMatches === 0, postReimportDisk);

  const port2 = await freePort();
  let srv2 = null;
  try {
    srv2 = await startMinni(minniBin, port2, env);
    await callCheck("arm3_restarted_local_search_no_resurrection_new_outside_present", "arm3_restart_rebuild_reimport", "localRaw", consumers.localRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 200, expectedRpcErrorCode: null,
      requiredTokens: [...KEEP_COMMON, "keep_imp_new_outside", "local-anchor-outside", "keep_audio_outside", "keep_withheld_outside"],
      forbiddenTokens: FORGOTTEN_TOKENS,
      expectedDiskBytes: 0,
    }, port2);
    await callCheck("arm3_restarted_cloud_search_no_resurrection", "arm3_restart_rebuild_reimport", "cloudRaw", consumers.cloudRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 200, expectedRpcErrorCode: null,
      requiredTokens: [...KEEP_COMMON, "keep_imp_new_outside"],
      forbiddenTokens: [...FORGOTTEN_TOKENS, "local-anchor-outside", "keep_audio_outside", "keep_withheld_outside"],
      expectedDiskBytes: 0,
    }, port2);

    // Arm 6a (Rollback / consumer revocation control while server is up).
    runHelper("revoke", minniDir, consumers.cloudRaw.id);
    await callCheck("arm6_revoked_cloud_raw_denied_401", "arm6_rollback_revoke", "cloudRaw", consumers.cloudRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 401, expectedRpcErrorCode: null, forbiddenTokens: [...FORGOTTEN_TOKENS, "keep_sum_before"],
    }, port2);
    await callCheck("arm6_unaffected_local_raw_stays_200", "arm6_rollback_revoke", "localRaw", consumers.localRaw.token, "search", REQ_SEARCH, {
      expectedStatus: 200, expectedRpcErrorCode: null, requiredTokens: ["keep_sum_before", "keep_imp_new_outside"], forbiddenTokens: FORGOTTEN_TOKENS,
    }, port2);
  } finally {
    await stopMinni(srv2);
  }

  // Arm 4: Restore post-Forget replacement snapshot + re-import -> STILL zero resurrection!
  const snapList = fs.readdirSync(path.join(minniDir, "snapshots")).filter((f) => f.endsWith(".sqlite")).sort();
  assertCheck("arm4_replacement_snapshot_exists_and_replaces_old", snapList.length === 1 && snapList[0] !== snapName, { snapBefore: snapName, snapAfter: snapList });
  if (snapList.length > 0) {
    runHelper("restore", minniDir, snapList[0]);
    const reimportAfterRestore = execFileSync(minniBin, ["import", exportDir], { env, encoding: "utf8", timeout: 30_000 }).trim();
    assertCheck(
      "arm4_reimport_after_snapshot_restore_blocks_resurrection",
      reimportAfterRestore.includes("summaries=0 conversations=0 messages=0") && reimportAfterRestore.includes('"forgotten"'),
      { reimportAfterRestore },
    );
    const postRestoreDisk = countNeedleInDir(minniDir, NEEDLE);
    assertCheck("arm4_zero_raw_disk_bytes_after_snapshot_restore", postRestoreDisk.totalMatches === 0, postRestoreDisk);
  }

  // Arm 5: Real fresh-process SIGKILL interruption at "record" step + LIVE minni serve in-flight refusal + fresh-process `minni forget range` retry!
  const crashConsumers = runHelper("seed-config", minniDirCrash);
  writeSyntheticExport(exportDir, NEEDLE, false);
  execFileSync(minniBin, ["import", exportDir], { env: envCrash, stdio: "pipe", timeout: 30_000 });
  execFileSync(minniBin, ["snapshot", "now"], { env: envCrash, stdio: "pipe", timeout: 30_000 });
  const preCrashDisk = countNeedleInDir(minniDirCrash, NEEDLE);
  assertCheck("arm5_crash_store_seeded_with_needle", preCrashDisk.totalMatches > 0, preCrashDisk);

  const killed = await new Promise((resolve, reject) => {
    const proc = spawn(storeHelperBin, ["forget-range", minniDirCrash, String(RANGE_START_MS), String(RANGE_END_MS), "step", "record", "1"], {
      env: envCrash,
      stdio: ["ignore", "ignore", "ignore"],
    });
    const timer = setTimeout(() => {
      try { proc.kill("SIGKILL"); } catch { /* ignore */ }
      reject(new Error("store-helper forget-range timed out after 30000ms"));
    }, 30_000);
    proc.on("error", (err) => {
      clearTimeout(timer);
      reject(err);
    });
    proc.on("exit", (code, signal) => {
      clearTimeout(timer);
      resolve({ code, signal });
    });
  });
  assertCheck("arm5_fresh_process_killed_at_record_step", killed.signal === "SIGKILL", killed);

  const inFlight = runHelper("check-finishing", minniDirCrash);
  assertCheck("arm5_inflight_readonly_refused_while_forget_unfinished", inFlight.finishingForget === true && inFlight.readRefused === true, inFlight);

  // Hold snapshot.lock exclusively so background upkeep cannot finish, start REAL minni serve, and verify live HTTP /mcp fails closed!
  const lockHolder = spawn(helperBin, ["hold-snapshot-lock", minniDirCrash], {
    env: envCrash,
    stdio: ["pipe", "pipe", "pipe"],
  });
  let srvCrash = null;
  try {
    await new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("hold-snapshot-lock timed out")), 10_000);
      let out = "";
      lockHolder.stdout.on("data", (d) => {
        out += d.toString("utf8");
        if (out.includes("locked")) { clearTimeout(timer); resolve(); }
      });
      lockHolder.on("error", (e) => { clearTimeout(timer); reject(e); });
      lockHolder.on("exit", (code) => { clearTimeout(timer); reject(new Error(`lockHolder exited early: ${code}`)); });
    });
    const portCrash = await freePort();
    srvCrash = await startMinni(minniBin, portCrash, envCrash);
    for (const [ep, body] of [
      ["search", REQ_SEARCH],
      ["timeline", REQ_TIMELINE],
      ["get_events", REQ_GET_FORGOTTEN],
      ["get_conversation", REQ_CONV_CROSS],
    ]) {
      await callCheck(`arm5_live_minni_serve_inflight_refused_${ep}`, "arm5_inflight_http", "localRaw", crashConsumers.localRaw.token, ep, body, {
        expectedStatus: 200,
        expectedRpcErrorCode: -32602,
        requiredTokens: ["finishing a Forget"],
        forbiddenTokens: [NEEDLE, "keep_sum_before", "keep_cross_before"],
      }, portCrash);
    }
  } finally {
    await stopMinni(srvCrash);
    try { lockHolder.stdin.end(); } catch { /* ignore */ }
    if (lockHolder.exitCode === null && lockHolder.signalCode === null) {
      await new Promise((resolve) => {
        const timer = setTimeout(() => { try { lockHolder.kill("SIGKILL"); } catch { /* ignore */ } resolve(); }, 3000);
        lockHolder.once("exit", () => { clearTimeout(timer); resolve(); });
      });
    }
  }

  // Fresh-process retry via real owner CLI `minni forget range`!
  const retryOut = execFileSync(minniBin, ["forget", "range", T_START, T_END], { env: envCrash, encoding: "utf8", timeout: 30_000 }).trim();
  assertCheck("arm5_fresh_process_cli_retry_completed", retryOut === "forgot", { retryOut });
  const postRetryDisk = countNeedleInDir(minniDirCrash, NEEDLE);
  assertCheck("arm5_zero_raw_disk_bytes_after_crash_retry", postRetryDisk.totalMatches === 0, postRetryDisk);

  const reimportAfterCrashRetry = execFileSync(minniBin, ["import", exportDir], { env: envCrash, encoding: "utf8", timeout: 30_000 }).trim();
  assertCheck(
    "arm5_reimport_after_crash_retry_blocked",
    reimportAfterCrashRetry.includes("imported events=0 summaries=0 conversations=0 messages=0"),
    { reimportAfterCrashRetry },
  );

  // Arm 6b: Independent read-only SQLite integrity checks on both stores.
  const integrityMain = runHelper("integrity", minniDir);
  const integrityCrash = runHelper("integrity", minniDirCrash);
  assertCheck(
    "arm6_readonly_sqlite_integrity_main_ok",
    integrityMain.integrityCheck === "ok" && integrityMain.conversations === 2 && integrityMain.summaries === 3 && integrityMain.messages === 3 && integrityMain.forgottenRanges >= 1 && integrityMain.forgottenEventHashes >= 4,
    integrityMain,
  );
  assertCheck(
    "arm6_readonly_sqlite_integrity_crash_ok",
    integrityCrash.integrityCheck === "ok" && integrityCrash.conversations === 2 && integrityCrash.summaries === 3 && integrityCrash.messages === 3 && integrityCrash.forgottenRanges >= 1 && integrityCrash.forgottenEventHashes >= 2,
    integrityCrash,
  );

  const failed = checks.filter((c) => !c.ok);
  const report = {
    ok: failed.length === 0,
    totalChecks: checks.length,
    passedChecks: checks.length - failed.length,
    failedChecks: failed.length,
    responseCounts,
    integrityMain,
    integrityCrash,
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
    sqliteVersion: integrityMain.sqliteVersion,
    integrityMain,
    integrityCrash,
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
