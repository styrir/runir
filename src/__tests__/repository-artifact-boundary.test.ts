import { existsSync, readFileSync, readdirSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { describe, expect, it } from "vitest";
import { checkStyrirAdoption } from "../shared/styrir-workspace.js";

const ROOT = join(import.meta.dirname, "../..");

describe("repository-generated artifact boundary", () => {
  it("passes the reusable Styrir adoption boundary", async () => {
    const report = await checkStyrirAdoption(ROOT);
    expect(report.ok).toBe(true);
    expect(report.checks).toEqual([
      { id: "ignore_styrir", status: "pass" },
      { id: "ignore_docs_analysis", status: "pass" },
      { id: "export_deny_styrir", status: "pass" },
      { id: "export_deny_docs_analysis", status: "pass" },
      { id: "tracked_artifacts", status: "pass" },
      { id: "styrir_toml_absent", status: "pass" },
    ]);
  });
});

describe("agent-guidance progressive disclosure", () => {
  it("keeps Verk and handoff details in separate conditional guides", () => {
    const agents = readFileSync(join(ROOT, "AGENTS.md"), "utf8");
    const claude = readFileSync(join(ROOT, "CLAUDE.md"), "utf8");
    const verk = readFileSync(
      join(ROOT, "docs/agent-guidance/verk.md"),
      "utf8",
    );
    const handoffs = readFileSync(
      join(ROOT, "docs/agent-guidance/handoffs.md"),
      "utf8",
    );
    const shell = readFileSync(
      join(ROOT, "docs/agent-guidance/non-interactive-shell.md"),
      "utf8",
    );

    expect(agents).toContain("Do not add large procedural, reference, or");
    expect(agents).toContain("docs/agent-guidance/styrir-workspace.md");
    expect(agents).toContain("docs/agent-guidance/verk.md");
    expect(agents).toContain("docs/agent-guidance/handoffs.md");
    expect(agents).toContain("docs/agent-guidance/non-interactive-shell.md");
    expect(agents).not.toContain("```");
    expect(agents).not.toContain("planning-beads-and-handoffs.md");
    expect(existsSync(
      join(ROOT, "docs/agent-guidance/planning-beads-and-handoffs.md"),
    )).toBe(false);
    expect(existsSync(join(ROOT, "docs/styrir-workspace-layout.md"))).toBe(false);
    expect(claude).not.toContain("## Generated workspace");
    expect(verk).toContain("vk brief");
    expect(handoffs).toContain("](verk.md)");
    for (const guide of [agents, claude, handoffs, verk]) {
      expect(guide).not.toMatch(/beads-and-dolt\.md|\bbd\s+(prime|create|update|close|dolt)\b/iu);
    }
    expect(handoffs).toContain("what is implemented, what is only proposed");
    expect(shell).toContain("BatchMode=yes");

    for (const text of [agents, claude, verk, handoffs, shell]) {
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
