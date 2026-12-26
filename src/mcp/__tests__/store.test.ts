import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import {
  buildStoreBody,
  formatStoreOutcome,
  httpBodySnippet,
  parseStoreResponse,
  resolveStoreConfig,
  storeMemory,
  type FetchLike,
} from "../store.js";

describe("runir mcp store", () => {
  it("formats all four outcomes with id", () => {
    expect(formatStoreOutcome("create", "a")).toBe("Remembered (new): a");
    expect(formatStoreOutcome("skip", "b")).toBe(
      "Already remembered — no new record: b",
    );
    expect(formatStoreOutcome("merge-update", "c")).toBe(
      "Updated existing memory: c",
    );
    expect(formatStoreOutcome("supersede", "d")).toBe(
      "Superseded prior version: d",
    );
    // A save kept beside a similar fact says why and names that fact; a replace names
    // the fact it retired.
    const keptBoth = parseStoreResponse({
      success: true, id: "a", outcome: "create", matchedId: "m",
      reason: "kept both (value-preservation guard: incoming carries a value the matched memory lacks; cosine 0.981)",
    }).text;
    expect(keptBoth).toContain("Remembered (new): a\nKept beside similar memory m; both stay active.");
    expect(keptBoth).toContain("value-preservation guard");
    expect(keptBoth).toContain('replaces: "m"');
    expect(formatStoreOutcome("create", "a", { reason: "no recent duplicate or merge candidate found" }))
      .toBe("Remembered (new): a");
    expect(parseStoreResponse({ success: true, id: "d", outcome: "supersede", replacedId: "old" }).text)
      .toBe("Replaced memory old with: d");
  });

  it("requires success===true and non-empty id including skip", () => {
    expect(() =>
      parseStoreResponse({ success: false, id: "x", outcome: "create" }),
    ).toThrow(/success was not true/);
    expect(() =>
      parseStoreResponse({ id: "x", outcome: "create" }),
    ).toThrow(/success was not true/);
    expect(() =>
      parseStoreResponse({ success: true, outcome: "skip" }),
    ).toThrow(/missing id for outcome skip/);
    expect(
      parseStoreResponse({ success: true, id: "s1", outcome: "skip" }).text,
    ).toBe("Already remembered — no new record: s1");
  });

  it("buildStoreBody is user-scope only with raw text", () => {
    const body = buildStoreBody("  keep spaces  ", {
      baseUrl: "http://127.0.0.1:7700",
      apiKey: "k",
      userId: "u",
      client: "claude",
      timeoutMs: 1000,
    });
    expect(body).toEqual({
      text: "  keep spaces  ",
      userId: "u",
      client: "claude",
      scope: "user",
    });
    expect(Object.keys(body).sort()).toEqual([
      "client",
      "scope",
      "text",
      "userId",
    ]);
  });

  it("rejects empty text before HTTP body build", () => {
    expect(() =>
      buildStoreBody("   ", {
        baseUrl: "http://x",
        apiKey: "k",
        userId: "u",
        client: "c",
        timeoutMs: 1,
      }),
    ).toThrow(/non-empty string/);
  });

  it("resolveStoreConfig refuses missing tenant/key", () => {
    const validStore = `rst_${"b".repeat(64)}`;
    const hookTok = `rhk_${"c".repeat(64)}`;
    const ctxTok = `rctx_${"d".repeat(64)}`;
    const srcTok = `rpsg_${"e".repeat(64)}`;
    const sesTok = `rses_${"a".repeat(64)}`;
    expect(() => resolveStoreConfig({})).toThrow(/RUNIR_USER_ID is required/);
    expect(() =>
      resolveStoreConfig({ RUNIR_USER_ID: "u" }),
    ).toThrow(/RUNIR_STORE_TOKEN is required/);
    // Never falls back to owner RUNIR_API_KEY or accepts non-store token kinds.
    expect(() =>
      resolveStoreConfig({ RUNIR_USER_ID: "u", RUNIR_API_KEY: "owner-secret-key" }),
    ).toThrow(/RUNIR_STORE_TOKEN is required/);
    expect(() =>
      resolveStoreConfig({ RUNIR_USER_ID: "u", RUNIR_STORE_TOKEN: hookTok }),
    ).toThrow(/scoped rst_ credential/);
    expect(() =>
      resolveStoreConfig({ RUNIR_USER_ID: "u", RUNIR_STORE_TOKEN: ctxTok, RUNIR_CONTEXT_TOKEN: ctxTok }),
    ).toThrow(/separate scoped RUNIR_STORE_TOKEN/);
    expect(() =>
      resolveStoreConfig({ RUNIR_USER_ID: "u", RUNIR_STORE_TOKEN: srcTok, RUNIR_SOURCE_TOKEN: srcTok }),
    ).toThrow(/separate scoped RUNIR_STORE_TOKEN/);
    expect(() =>
      resolveStoreConfig({ RUNIR_USER_ID: "u", RUNIR_STORE_TOKEN: srcTok }),
    ).toThrow(/scoped rst_ credential/);
    expect(() =>
      resolveStoreConfig({ RUNIR_USER_ID: "u", RUNIR_STORE_TOKEN: sesTok, RUNIR_SESSION_SEARCH_TOKEN: sesTok }),
    ).toThrow(/separate scoped RUNIR_STORE_TOKEN/);
    expect(() =>
      resolveStoreConfig({ RUNIR_USER_ID: "u", RUNIR_STORE_TOKEN: sesTok }),
    ).toThrow(/scoped rst_ credential/);
    expect(() =>
      resolveStoreConfig({ RUNIR_USER_ID: "u", RUNIR_STORE_TOKEN: "plain-owner-key" }),
    ).toThrow(/scoped rst_ credential/);
    const cfg = resolveStoreConfig({
      RUNIR_USER_ID: "u",
      RUNIR_STORE_TOKEN: validStore,
      RUNIR_BASE: "http://example:9/",
      RUNIR_CLIENT: "codex",
    });
    expect(cfg.apiKey).toBe(validStore);
    expect(cfg.baseUrl).toBe("http://example:9");
    expect(cfg.client).toBe("codex");
  });

  it("resolveStoreConfig prefers RUNIR_PI_STORE_TOKEN only for the Pi client", () => {
    const shared = `rst_${"b".repeat(64)}`;
    const own = `rst_${"9".repeat(64)}`;
    const dir = mkdtempSync(join(tmpdir(), "runir-mcp-pi-env-"));
    const envFile = join(dir, "pi.env");
    writeFileSync(envFile, `RUNIR_PI_STORE_TOKEN=${own}\n`);
    try {
      const base = { RUNIR_USER_ID: "u", RUNIR_STORE_TOKEN: shared };
      expect(resolveStoreConfig({ ...base, RUNIR_CLIENT: "pi", RUNIR_PI_STORE_TOKEN: own }).apiKey).toBe(own);
      expect(resolveStoreConfig({ ...base, RUNIR_CLIENT: "pi", RUNIR_ENV_FILE: envFile }).apiKey).toBe(own);
      expect(resolveStoreConfig({ ...base, RUNIR_CLIENT: "pi" }).apiKey).toBe(shared);
      // Claude Code and Codex keep reading the shared name only.
      expect(resolveStoreConfig({ ...base, RUNIR_CLIENT: "claude", RUNIR_PI_STORE_TOKEN: own }).apiKey).toBe(shared);
      let message = "";
      try {
        resolveStoreConfig({ ...base, RUNIR_CLIENT: "pi", RUNIR_PI_STORE_TOKEN: "rst_secretish" });
      } catch (error) {
        message = (error as Error).message;
      }
      expect(message).toMatch(/RUNIR_PI_STORE_TOKEN must be a valid scoped rst_ credential/);
      expect(message).not.toContain("rst_secretish");
      expect(message).not.toContain(shared);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("httpBodySnippet caps length", () => {
    const s = httpBodySnippet("E".repeat(500), 200);
    expect(s.endsWith("…")).toBe(true);
    expect(s.length).toBe(201);
    const tok = `rst_${"f".repeat(64)}`;
    const srcTok = `rpsg_${"e".repeat(64)}`;
    const sesTok = `rses_${"a".repeat(64)}`;
    const redacted = httpBodySnippet(`Authorization: Bearer ${tok} echoed ${tok}, ${srcTok}, and ${sesTok}`);
    expect(redacted).not.toContain(tok);
    expect(redacted).not.toContain(srcTok);
    expect(redacted).not.toContain(sesTok);
    expect(redacted).toContain("[REDACTED]");
  });

  it("storeMemory posts exact body and formats create", async () => {
    let seen: { url: string; init: { body: string; headers: Record<string, string> } } | undefined;
    const fetchImpl: FetchLike = async (url, init) => {
      seen = { url, init };
      return {
        ok: true,
        status: 200,
        text: async () => "",
        json: async () => ({
          success: true,
          id: "mem-1",
          outcome: "create",
        }),
      };
    };
    const result = await storeMemory(
      "I like dark mode",
      {
        baseUrl: "http://127.0.0.1:7700",
        apiKey: "secret",
        userId: "owner",
        client: "claude",
        timeoutMs: 5000,
      },
      fetchImpl,
    );
    expect(result.text).toBe("Remembered (new): mem-1");
    expect(seen!.url).toBe("http://127.0.0.1:7700/memory/store");
    expect(seen!.init.headers.Authorization).toBe("Bearer secret");
    expect(JSON.parse(seen!.init.body)).toEqual({
      text: "I like dark mode",
      userId: "owner",
      client: "claude",
      scope: "user",
    });
    await storeMemory("I like light mode", { baseUrl: "http://127.0.0.1:7700", apiKey: "secret", userId: "owner", client: "claude", timeoutMs: 5000 }, fetchImpl, undefined, "mem-0");
    expect(JSON.parse(seen!.init.body).replaces).toBe("mem-0");
  });

  it("storeMemory surfaces non-2xx with snippet", async () => {
    const fetchImpl: FetchLike = async () => ({
      ok: false,
      status: 502,
      text: async () => "E".repeat(400),
      json: async () => ({}),
    });
    await expect(
      storeMemory(
        "x",
        {
          baseUrl: "http://127.0.0.1:7700",
          apiKey: "k",
          userId: "u",
          client: "c",
          timeoutMs: 1000,
        },
        fetchImpl,
      ),
    ).rejects.toThrow(/HTTP 502.*…/);
  });
});
