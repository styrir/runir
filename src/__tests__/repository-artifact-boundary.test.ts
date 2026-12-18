import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { describe, expect, it } from "vitest";
import { checkStyrirAdoption } from "../shared/styrir-workspace.js";

const ROOT = join(import.meta.dirname, "../..");

const DOCUMENT_EXTENSIONS = /\.(?:md|mdx|txt|html|rst)$/u;
const ALLOWED_DOCUMENTS: readonly RegExp[] = [
  /^(?:README|CHANGELOG|AGENTS|CLAUDE|IDEAL_STATE|STRATEGY)\.md$/u,
  /(?:^|\/)(?:AGENTS|README)\.md$/u,
  /(?:^|\/)SKILL\.md$/u,
  /^docs\/(?:ops|agent-guidance|assets)\//u,
  /^docs\/model-benchmark-guide\.md$/u,
  /^\.env\.example$/u,
  /(?:^|\/)fixtures\//u,
  /^scripts\/judge-benchmark\/labeler-protocol\.md$/u,
  /^apps\/mac\/Sources\/CSQLite\/BUILD\.txt$/u,
];
// Old tracker ids in every form found in the history of tracked documents:
// digit-bearing slugs (`Rúnir-pn1l`, `Rúnir-41z`, `Rúnir-5hug`), letter-only
// slugs of three or four letters (`Rúnir-szl`, `Rúnir-gpaf`), each with an
// optional dotted numeric suffix (`Rúnir-tfxt.5`, `Rúnir-78sy.9`). Letter-only
// slugs of five or more letters are ordinary words (`Rúnir-owned`); `git` is
// the one ordinary three-letter word seen.
const TRACKER_ID =
  /\bR[uú]nir-(?:(?=[a-z0-9]*\d)[a-z0-9]{2,5}|(?!git\b)[a-z]{3,4})(?:\.\d+)*\b/u;
const TRACKER_ID_FORMS = [
  "Rúnir-pn1l", "Rúnir-41z", "Rúnir-5hug", "Rúnir-12v", "Rúnir-pn1l.13.4",
  "Rúnir-78sy.9", "Rúnir-tfxt.5", "Rúnir-tfxt", "Rúnir-szl", "Rúnir-pzt.3",
  "Rúnir-gpaf.1", "Rúnir-imaf.5", "Rúnir-atg", "Runir-eiw", "(Rúnir-szl, production)",
];
const NOT_TRACKER_IDS = [
  "Rúnir-owned", "Rúnir-exported", "Rúnir-git", "Rúnir-based", "Runir-Launch",
  "Runir-CSRF", "Rúnir-shaped", "Rúnir’s ideal state", "Rúnir memory",
];

const INTERNAL_MARKERS: readonly RegExp[] = [
  /\bvk-\d+\b/u,
  TRACKER_ID,
  /\bMIM-\d+\b/u,
  /\/Users\/[a-z]/u,
  /~\/Code\//u,
  /\.beads\//u,
  /\.pipeline\//u,
  /styrir-os\//u,
];

function trackedDocuments(): string[] {
  return execFileSync("git", ["-C", ROOT, "ls-files", "-z"], { encoding: "utf8" })
    .split("\0")
    .filter((path) => path && existsSync(join(ROOT, path)))
    .filter((path) => DOCUMENT_EXTENSIONS.test(path) || path === ".env.example" || path.startsWith("docs/"));
}

describe("repository-generated artifact boundary", () => {
  it("passes the reusable Styrir adoption boundary", async () => {
    const report = await checkStyrirAdoption(ROOT);
    expect(report.ok).toBe(true);
    expect(report.checks).toEqual([
      { id: "ignore_styrir", status: "pass" },
      { id: "ignore_docs_analysis", status: "pass" },
      { id: "tracked_artifacts", status: "pass" },
      { id: "styrir_toml_absent", status: "pass" },
    ]);
    for (const id of TRACKER_ID_FORMS) expect(TRACKER_ID.test(id), id).toBe(true);
    for (const word of NOT_TRACKER_IDS) expect(TRACKER_ID.test(word), word).toBe(false);
    // Tracked documents are limited to what helps a user or an outside
    // contributor; internal notes and tracker ids stay in `.styrir/`.
    const stray = trackedDocuments().filter(
      (path) => !ALLOWED_DOCUMENTS.some((pattern) => pattern.test(path)),
    );
    expect(
      stray,
      "internal documents belong in .styrir/; add a path to ALLOWED_DOCUMENTS only if it helps a user or contributor",
    ).toEqual([]);
    const hits: string[] = [];
    for (const path of trackedDocuments()) {
      if (/(?:^|\/)fixtures\//u.test(path) || /\.(?:png|jpe?g|gif)$/u.test(path)) continue;
      const text = readFileSync(join(ROOT, path), "utf8");
      for (const marker of INTERNAL_MARKERS) {
        if (marker.test(text)) hits.push(`${path}: ${marker}`);
      }
    }
    expect(hits).toEqual([]);
  });
});

describe("agent-guidance progressive disclosure", () => {
  it("keeps Verk and handoff details in separate conditional guides", () => {
    const agents = readFileSync(join(ROOT, "AGENTS.md"), "utf8");
    const claude = readFileSync(join(ROOT, "CLAUDE.md"), "utf8");
    const shell = readFileSync(
      join(ROOT, "docs/agent-guidance/non-interactive-shell.md"),
      "utf8",
    );

    expect(agents).toContain("Do not add large procedural, reference, or");
    expect(agents).toContain("docs/agent-guidance/styrir-workspace.md");
    expect(agents).toContain("docs/agent-guidance/non-interactive-shell.md");
    expect(agents).not.toContain("```");
    expect(agents).not.toContain("planning-beads-and-handoffs.md");
    expect(existsSync(
      join(ROOT, "docs/agent-guidance/planning-beads-and-handoffs.md"),
    )).toBe(false);
    expect(existsSync(join(ROOT, "docs/styrir-workspace-layout.md"))).toBe(false);
    expect(claude).not.toContain("## Generated workspace");
    for (const guide of [agents, claude]) {
      expect(guide).not.toMatch(/beads-and-dolt\.md|\bbd\s+(prime|create|update|close|dolt)\b/iu);
    }
    expect(shell).toContain("BatchMode=yes");

    for (const text of [agents, claude, shell]) {
      expect(text).not.toMatch(/~\/|\/Users\/|agent-ops|runir-archive/u);
    }

    function agentGuides(dir: string): string[] {
      return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
        const path = join(dir, entry.name);
        if (entry.isDirectory() && !entry.name.startsWith(".") && !["node_modules", "dist", "coverage"].includes(entry.name)) return agentGuides(path);
        return entry.isFile() && entry.name === "AGENTS.md" ? [path] : [];
      });
    }
    const guidanceDir = join(ROOT, "docs/agent-guidance");
    const guides = [
      ...agentGuides(ROOT),
      join(ROOT, "CLAUDE.md"),
      ...readdirSync(guidanceDir).filter((name) => name.endsWith(".md")).map((name) => join(guidanceDir, name)),
    ];
    for (const guide of guides) {
      const text = readFileSync(guide, "utf8");
      const links = [...text.matchAll(/\]\(([^\s)#]+\.md)(?:#[^\s)]*)?\)/gu)]
        .map((match) => resolve(ROOT, dirname(guide), match[1]));
      const paths = [...text.matchAll(/`((?:docs|scripts)\/[^`\s<>]+\.md)`/gu)]
        .map((match) => resolve(ROOT, match[1]));
      for (const target of [...links, ...paths]) {
        expect(existsSync(target), `${guide}: ${target}`).toBe(true);
      }
    }
  });
});
