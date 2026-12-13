import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { ACTIVE_MEMORY_FILTER } from "../storage/surreal/surreal-store.js";
import { PRIMARY_MEMORY_TABLE } from "../domain/memory/types.js";

describe("supersede crowding — active fact survives 8 inactive versions", () => {
  it("topK=5: exactly 1 result (only the active fact)", () => {
    // Use the pinned CLI's memory backend. Keep its history out of the checkout.
    const cwd = mkdtempSync(join(tmpdir(), "crowding-"));
    const table = PRIMARY_MEMORY_TABLE;
    const select = `SELECT VALUE score FROM ${table} WHERE true ${ACTIVE_MEMORY_FILTER} ORDER BY score DESC`;
    const sql = [
      `FOR $n IN 1..=8 { CREATE ${table} SET active = false, score = $n; };`,
      `SELECT count() AS total FROM ${table} GROUP ALL;`,
      `${select} LIMIT 5;`,
      `CREATE ${table} SET active = true, score = 0.9;`,
      `${select} LIMIT 1;`,
      `${select} LIMIT 5;`,
      // Missing (NONE) is a legacy fact. Explicit NULL is distinct in SurrealDB.
      `INSERT INTO ${table} [{ score: 0.8 }, { active: NULL, score: 10 }];`,
      `${select} LIMIT 5;`,
    ];
    try {
      const output = execFileSync("/usr/local/bin/surreal", [
        "sql", "--endpoint", "memory", "--namespace", "test", "--database", "crowding",
        "--hide-welcome", "--json", "--log", "none",
      ], { cwd, env: { HOME: cwd }, input: sql.join(" "), encoding: "utf8", timeout: 5000 });
      const [, seeded, inactiveOnly, , topOne, topFive, , legacy] = JSON.parse(output);
      expect(seeded).toEqual([{ total: 8 }]);
      expect(inactiveOnly).toEqual([]);
      expect(topOne).toEqual([0.9]);
      expect(topFive).toEqual([0.9]);
      expect(legacy).toEqual([0.9, 0.8]);
    } finally {
      rmSync(cwd, { recursive: true, force: true });
    }
  });
});
