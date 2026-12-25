"""Offline client-skip split for the store-scale silence record.

Computed offline on 2026-12-25. No service, no model, no network. For each of the
25 HTTP-eligible prompts in the frozen fixture, it asks each host's shipped client
filter, read verbatim from git at the pinned product revision, whether that host
would skip recall or send the prompt to the service:

- Codex: should_skip_client_recall in plugins/runir-codex/hooks/recall_filter.py,
  imported as a module.
- Pi: shouldSkipRecall and the helpers it calls in
  plugins/runir-pi/extensions/runir-memory.ts, copied verbatim into a temporary
  file and run with Node's type stripping (the extension does not export them).
- Claude Code: the prompt read and the empty-prompt exit of
  plugins/runir-claudecode/hooks/runir-recall.sh, run verbatim in bash.

Duplicate-turn suppression and missing-credential exits are not prompt filters and
do not apply to distinct prompts with a configured client, so they are left out.

Usage (from the repository root):
  python3 -I docs/ops/evidence/store-scale-client-skips.py <fixtures.json> [revision]
Prints JSON to stdout.
"""

import hashlib
import importlib.util
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

FIXTURE_SHA256 = "7d5b338e191821334b0b3fa3842694746e1276871b23b09492d6d1b8c2aea4a4"
DEFAULT_REVISION = "2a09ef2c90e862ea56004ffcc8de5c661a6936af"
CODEX = "plugins/runir-codex/hooks/recall_filter.py"
PI = "plugins/runir-pi/extensions/runir-memory.ts"
CLAUDE = "plugins/runir-claudecode/hooks/runir-recall.sh"
COLUMNS = ["100 · 0", "1k · 0", "7k · 0", "100 · 0.55", "1k · 0.55", "7k · 0.55"]

# Per-turn outcomes of the headline runs, copied from the record's section 2.1
# (development turns). FI = false injection; Q = verified quiet; B = budget-fit drop;
# S = scoped empty, cause unverified; H = hit; M = miss.
EMPTY_TURNS = {
    "D1-03": "FI FI FI Q FI FI",
    "D1-04": "FI FI FI FI FI FI",
    "D1-05": "FI FI FI FI FI FI",
    "D1-06": "FI FI FI FI FI FI",
    "D1-07": "B B B B B B",
    "D2-03": "Q Q Q Q Q Q",
    "D2-06": "FI FI FI FI FI FI",
    "D6-01": "FI FI FI FI FI FI",
    "D6-02": "FI FI FI S FI FI",
}
REQUIRED_TURNS = {
    "D1-01": "H H M M M M",
    "D2-04": "M M M M M M",
    "D6-06": "H H H H H H",
}


def git_show(revision: str, path: str) -> str:
    return subprocess.run(["git", "show", f"{revision}:{path}"], check=True,
                          capture_output=True, text=True).stdout


def codex_filter(source: str):
    with tempfile.TemporaryDirectory() as tmp:
        file = Path(tmp) / "recall_filter.py"
        file.write_text(source)
        spec = importlib.util.spec_from_file_location("recall_filter_pinned", file)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
    return module.should_skip_client_recall


def pi_decisions(source: str, prompts: list[str]) -> list[bool]:
    def block(pattern: str, end: str) -> str:
        match = re.search(pattern, source, re.M)
        if not match:
            raise SystemExit(f"Pi filter piece not found: {pattern}")
        stop = source.index(end, match.end())
        return source[match.start():stop + len(end)]

    pieces = [
        block(r"^const ACKS = new Set\(\[", "\n]);"),
        block(r"^const SHELL_WORDS = new Set\(\[", "\n]);"),
        block(r"^const COMMON_SUBCOMMANDS = new Set\(\[", "\n]);"),
        block(r"^function normalizePrompt\(", "\n}"),
        block(r"^function isPunctuationOnly\(", "\n}"),
        block(r"^function looksLikeShellCommand\(", "\n}"),
        block(r"^function shouldSkipRecall\(", "\n}"),
    ]
    program = "\n\n".join(pieces) + (
        "\n\nconst prompts: string[] = JSON.parse(process.argv[2]);"
        "\nconsole.log(JSON.stringify(prompts.map((p) => shouldSkipRecall(p))));\n"
    )
    with tempfile.TemporaryDirectory() as tmp:
        file = Path(tmp) / "pi-filter.ts"
        file.write_text(program)
        out = subprocess.run(["node", str(file), json.dumps(prompts)], check=True,
                             capture_output=True, text=True).stdout
    return json.loads(out)


def claude_decision(source: str, prompt: str) -> bool:
    lines = source.splitlines()
    read = next(l for l in lines if l.startswith("PROMPT=$(echo \"$INPUT\""))
    exit_line = next(l for l in lines if l.startswith('if [ -z "$PROMPT" ]; then exit 0; fi'))
    script = "INPUT=$(cat)\n" + read + "\n" + exit_line.replace("exit 0", "echo skip; exit 0") + "\necho send\n"
    out = subprocess.run(["bash", "-c", script], input=json.dumps({"prompt": prompt}),
                         check=True, capture_output=True, text=True).stdout.strip()
    return out == "skip"


def restate(skipped: set[str]) -> dict:
    result = {}
    for i, column in enumerate(COLUMNS):
        sent_empty = [t for t in EMPTY_TURNS if t not in skipped]
        fi = sum(1 for t in sent_empty if EMPTY_TURNS[t].split()[i] == "FI")
        sent_required = [t for t in REQUIRED_TURNS if t not in skipped]
        missed = sum(1 for t in sent_required if REQUIRED_TURNS[t].split()[i] == "M")
        result[column] = {
            "empty_sent": len(sent_empty),
            "false_injections_among_sent": fi,
            "empty_skipped_by_client": len(EMPTY_TURNS) - len(sent_empty),
            "required_sent": len(sent_required),
            "missed_among_sent": missed,
            "required_skipped_by_client": len(REQUIRED_TURNS) - len(sent_required),
            "missed_total": missed + len(REQUIRED_TURNS) - len(sent_required),
        }
    return result


def main() -> None:
    fixture = Path(sys.argv[1])
    revision = sys.argv[2] if len(sys.argv) > 2 else DEFAULT_REVISION
    digest = hashlib.sha256(fixture.read_bytes()).hexdigest()
    if digest != FIXTURE_SHA256:
        raise SystemExit(f"fixture sha256 {digest} is not the frozen {FIXTURE_SHA256}")
    cases = json.loads(fixture.read_text())["prompt_cases"]
    eligible = [c for c in cases if c["s1_http_eligible"]]
    excluded = [{"case_id": c["case_id"], "reason": c.get("offline_only_reason")}
                for c in cases if not c["s1_http_eligible"]]

    codex = codex_filter(git_show(revision, CODEX))
    pi = pi_decisions(git_show(revision, PI), [c["prompt"] for c in eligible])
    claude_source = git_show(revision, CLAUDE)

    turns = []
    for case, pi_skip in zip(eligible, pi):
        turns.append({
            "case_id": case["case_id"],
            "partition": case["scoring_partition"],
            "need": case["need"],
            "prompt": case["prompt"],
            "codex": "skip" if codex(case["prompt"]) else "send",
            "pi": "skip" if pi_skip else "send",
            "claude_code": "skip" if claude_decision(claude_source, case["prompt"]) else "send",
        })

    totals = {}
    for host in ("codex", "pi", "claude_code"):
        skipped = {t["case_id"] for t in turns if t[host] == "skip"}
        totals[host] = {"skipped_turns": sorted(skipped), "dev_scored": restate(skipped)}

    print(json.dumps({
        "computed": "offline, 2026-12-25",
        "filter_revision": revision,
        "fixture_sha256": digest,
        "eligible_turns": len(eligible),
        "excluded_not_http_eligible": excluded,
        "turns": turns,
        "totals": totals,
    }, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
