import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";

function getLocalParts(epochMs, tz) {
  const fmt = new Intl.DateTimeFormat("en-CA", {
    timeZone: tz,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    hourCycle: "h23",
  });
  const map = Object.fromEntries(fmt.formatToParts(new Date(epochMs)).map((p) => [p.type, p.value]));
  return {
    year: Number(map.year),
    month: Number(map.month),
    day: Number(map.day),
    hour: Number(map.hour),
    minute: Number(map.minute),
    second: Number(map.second),
  };
}

function localMidnightEpochMs(year, month, day, tz) {
  // Start with UTC midnight of the target calendar date, then converge using the local-vs-UTC delta (handles DST transitions).
  let guess = Date.UTC(year, month - 1, day, 0, 0, 0, 0);
  for (let i = 0; i < 4; i++) {
    const p = getLocalParts(guess, tz);
    const localAsUtc = Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute, p.second, 0);
    const targetAsUtc = Date.UTC(year, month - 1, day, 0, 0, 0, 0);
    const delta = targetAsUtc - localAsUtc;
    if (delta === 0) break;
    guess += delta;
  }
  return guess;
}

function formatYmd(year, month, day) {
  return `${String(year).padStart(4, "0")}-${String(month).padStart(2, "0")}-${String(day).padStart(2, "0")}`;
}

export function computeLocalYesterdayBounds(nowMs, tz) {
  const today = getLocalParts(nowMs, tz);
  const todayMidnightMs = localMidnightEpochMs(today.year, today.month, today.day, tz);
  const prevDateUtc = new Date(Date.UTC(today.year, today.month - 1, today.day - 1));
  const yYear = prevDateUtc.getUTCFullYear();
  const yMonth = prevDateUtc.getUTCMonth() + 1;
  const yDay = prevDateUtc.getUTCDate();
  const startMs = localMidnightEpochMs(yYear, yMonth, yDay, tz);
  const endMs = todayMidnightMs - 1;
  return {
    tz,
    todayLocalDate: formatYmd(today.year, today.month, today.day),
    yesterdayLocalDate: formatYmd(yYear, yMonth, yDay),
    startMs,
    endMs,
    startUtcIso: new Date(startMs).toISOString(),
    endUtcIso: new Date(endMs).toISOString(),
    durationMs: endMs - startMs,
  };
}


export function readMinniAccessLog(minniDir) {
  const dbFile = "minni.sqlite";
  const srcDb = path.join(minniDir, dbFile);
  if (!fs.existsSync(srcDb)) {
    return { dbFile, exists: false, rows: null };
  }
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "minni-access-read-"));
  try {
    for (const suffix of ["", "-wal", "-shm"]) {
      const src = srcDb + suffix;
      if (fs.existsSync(src)) {
        fs.copyFileSync(src, path.join(tmpDir, dbFile + suffix));
      }
    }
    const raw = execFileSync("/usr/bin/sqlite3", [
      "-json",
      path.join(tmpDir, dbFile),
      "SELECT id, ts_ms, consumer_id, tool, start_ms, end_ms, result_count, withheld_count FROM access_log ORDER BY id;",
    ], { encoding: "utf8" }).trim();
    return { dbFile, exists: true, rows: raw ? JSON.parse(raw) : [] };
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

// Minni's access log records the bounds it actually used, including bounds it resolved
// itself for a named day. Every ranged call must equal the expected local day exactly.
export function checkDesktopAccessBounds(rows, expected, afterId=0) {
  const ranged = (rows ?? []).filter((r) => r.id>afterId && (r.tool === "timeline" || r.tool === "search") && r.start_ms != null && r.end_ms != null);
  const mismatches = ranged
    .filter((r) => r.start_ms !== expected.startMs || r.end_ms !== expected.endMs)
    .map((r) => ({ tool: r.tool, startDeltaMs: r.start_ms - expected.startMs, endDeltaMs: r.end_ms - expected.endMs }));
  return { rangedCalls: ranged.length, allExact: ranged.length > 0 && mismatches.length === 0, mismatches };
}
