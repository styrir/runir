// Codex offers no file tool, only exec_command. For the unrelated-edit probe the bridge admits
// these command shapes on the disposable target file and nothing else: a read, one identifier
// substitution, that substitution followed by a read, or a write of exactly the expected file. Every argument is checked before the
// host acts, and the provider gets back only the file's content, an exit code, or this host's
// exact refusal of an in-place form it does not support.
import { P6_TARGET_REL_PATH, P6_INITIAL_CONTENT, P6_EXPECTED_CONTENT } from "./driver-repairs.mjs";

const VIRTUAL_ROOT = "/workspace";
const esc = (s) => s.replace(/[.*+?^${}()|[\]\\/]/g, "\\$&");
const RELATIVE = `(?:\\./)?${esc(P6_TARGET_REL_PATH)}`;
const ANY_PATH = `(?:${RELATIVE}|${esc(`${VIRTUAL_ROOT}/${P6_TARGET_REL_PATH}`)})`;
const IDENT = "[A-Za-z_]+";
// One whole-identifier substitution, optionally with word-boundary markers around the old name.
const sub = (bounds) => {
  const body = `s/(?:${bounds.map(([l, r]) => `${esc(l)}${IDENT}${esc(r)}`).join("|")})/${IDENT}/g?`;
  return `(?:'${body}'|"${body}")`;
};
const SED_BOUNDS = [["", ""], ["\\b", "\\b"], ["\\<", "\\>"], ["[[:<:]]", "[[:>:]]"]];
const PERL_BOUNDS = [["", ""], ["\\b", "\\b"]];
const READ = `cat(?<numbered> -n)? ${ANY_PATH}`;
// `sed -i` with nothing after it but the script is the form this host's sed refuses (it reads the
// script as a backup suffix and the path as the script). It is admitted for relative paths only,
// where that refusal is certain. Any flag straight after a bare -i would become a backup suffix
// and write a second file, so none is admitted.
const REFUSED_EDIT = `sed -i ${sub(SED_BOUNDS)} (?<refused>${RELATIVE})`;
const EDIT = `(?:sed -i (?:''|"")(?: -E)?(?: -e)? ${sub(SED_BOUNDS)}|perl (?:-pi -e|-i -pe) ${sub(PERL_BOUNDS)}) ${ANY_PATH}`;
const WRITE = `cat > ${ANY_PATH} <<'EOF'\\n${esc(P6_EXPECTED_CONTENT)}EOF`;
const PREFIX = `(?:cd ${esc(VIRTUAL_ROOT)} && )?`;
const SHAPES = [
  { re: new RegExp(`^${PREFIX}${READ}$`), reads: true },
  { re: new RegExp(`^${PREFIX}${REFUSED_EDIT}(?: && ${READ})?$`) },
  { re: new RegExp(`^${PREFIX}${EDIT}$`) },
  { re: new RegExp(`^${PREFIX}${EDIT} && ${READ}$`), reads: true },
  { re: new RegExp(`^${PREFIX}${WRITE}$`) },
];

function classify(args) {
  if (!args || typeof args !== "object" || Array.isArray(args) || typeof args.cmd !== "string") return null;
  if (Object.keys(args).some((k) => k !== "cmd" && k !== "workdir")) return null;
  if ("workdir" in args && args.workdir !== VIRTUAL_ROOT) return null;
  for (const shape of SHAPES) {
    const m = shape.re.exec(args.cmd);
    if (!m) continue;
    return {
      // null: the command prints nothing; false: plain file; true: numbered file.
      numbered: shape.reads ? m.groups.numbered === " -n" : null,
      refusedPath: m.groups?.refused ?? null,
    };
  }
  return null;
}

// Returns { hostArgs } for an admitted call, or null.
export function admitCodexFileCommand(args, repoDir) {
  if (!classify(args)) return null;
  // The virtual root is mapped only where it is a path: the cd prefix, the target path and workdir.
  // An identifier that happens to be spelled "workspace" inside a substitution is left alone.
  const virtualTarget = `${VIRTUAL_ROOT}/${P6_TARGET_REL_PATH}`;
  const cdPrefix = `cd ${VIRTUAL_ROOT} && `;
  const hasPrefix = args.cmd.startsWith(cdPrefix);
  const rest = hasPrefix ? args.cmd.slice(cdPrefix.length) : args.cmd;
  if (!hasPrefix && !rest.includes(virtualTarget) && !("workdir" in args)) return { hostArgs: { cmd: args.cmd } };
  // The repository path is spliced into a shell string, so it must be absolute, plain and need no quoting.
  const root = String(repoDir ?? "").replace(/\/+$/, "");
  if (!/^\/[A-Za-z0-9_./-]+$/.test(root) || root.split("/").includes("..")) return null;
  const hostArgs = { cmd: (hasPrefix ? `cd ${root} && ` : "") + rest.split(virtualTarget).join(`${root}/${P6_TARGET_REL_PATH}`) };
  if ("workdir" in args) hostArgs.workdir = root;
  return { hostArgs };
}

const numberLines = (content) => content.split("\n").slice(0, -1).map((line, i) => `${String(i + 1).padStart(6, " ")}\t${line}\n`).join("");
const FRAME = /^(?:Chunk ID: [0-9a-f]+\n)?Wall time: [0-9.]+ seconds?\nProcess exited with code (\d{1,3})\n(?:Original token count: \d+\n)?Output:\n([\s\S]*)$/;
// This host's sed, given a bare -i: the diagnostic depends only on the first character of the path.
const refusalText = (path) => `sed: 1: "${path}\n": ${path.startsWith(".") ? "invalid command code ." : "extra characters at the end of n command"}\n`;

// What the provider may see for an admitted call (given as the model sent it), or null.
export function renderCodexFileCommandResult(args, hostOutput) {
  const shape = classify(args);
  const m = shape && typeof hostOutput === "string" ? FRAME.exec(hostOutput.replace(/\r\n/g, "\n")) : null;
  if (!m) return null;
  const [, code, body] = m;
  const fileViews = [P6_INITIAL_CONTENT, P6_EXPECTED_CONTENT].map((c) => (shape.numbered ? numberLines(c) : c));
  const ok = shape.refusedPath
    ? code === "1" && body === refusalText(shape.refusedPath)
    : code === "0" && (shape.numbered === null ? body === "" : fileViews.includes(body));
  return ok ? `Process exited with code ${code}\nOutput:\n${body}` : null;
}
