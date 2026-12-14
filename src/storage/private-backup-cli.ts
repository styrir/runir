import { spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { addAbortListener } from "node:events";
import { constants, createReadStream, createWriteStream } from "node:fs";
import { chmod, copyFile, lstat } from "node:fs/promises";
import { isAbsolute, join } from "node:path";
import { pipeline } from "node:stream/promises";

// SurrealDB 4.1.0 Darwin arm64: digest of the extracted executable, NOT the archive.
const binary = "b0478f7812f8fc1aeab56fef38d519bdc85ff44303859c258715f241f1246b0a";

export async function digest(file: string, signal: AbortSignal) {
  const hash = createHash("sha256");
  for await (const chunk of createReadStream(file, { signal })) hash.update(chunk);
  return hash.digest("hex");
}

// Never execute the supplied path after checking it: pin a private snapshot.
export async function stageExecutable(source: string, cwd: string, signal: AbortSignal) {
  if (`${process.platform}-${process.arch}-${process.version}` !== "darwin-arm64-v26.13.1" ||
      !isAbsolute(source) || !(await lstat(source)).isFile()) throw Error("unsupported_backup_cli");
  const cli = join(cwd, "surreal");
  await copyFile(source, cli, constants.COPYFILE_EXCL | constants.COPYFILE_FICLONE);
  await chmod(cli, 0o500);
  if (await digest(cli, signal) !== binary) throw Error("backup_cli_checksum");
  return cli;
}

export interface Invocation {
  cli: string;
  cwd: string;
  signal: AbortSignal;
}

/** Export returns a digest of stdout, never the dump. Other commands return only
 * bounded version/witness output. No inherited endpoint, auth, loader or log env. */
export async function runCli({ cli, cwd, signal }: Invocation, args: string[], dump?: string) {
  signal.throwIfAborted();
  const child = spawn(cli, args, { cwd, env: { HOME: cwd, TMPDIR: cwd }, stdio: ["pipe", "pipe", "ignore"] });
  // An error event (including a failed kill) is NOT evidence the file lock is free.
  let failed = false;
  child.on("error", () => { failed = true; });
  child.stdin.on("error", () => { failed = true; });
  const closed = new Promise<number | null>(resolve => child.once("close", resolve));
  const stop = () => { child.kill("SIGKILL"); };
  const cancellation = addAbortListener(signal, stop);
  try {
    child.stdin.end(args[0] === "sql" ? "SELECT VALUE witness FROM runir_binding:owner;\n" : undefined);
    let result = "";
    if (dump) {
      const hash = createHash("sha256");
      await pipeline(child.stdout, async function* (chunks) {
        for await (const chunk of chunks) {
          hash.update(chunk);
          yield chunk;
        }
      }, createWriteStream(dump, { flags: "wx", mode: 0o600, flush: true }), { signal });
      result = hash.digest("hex");
    } else {
      for await (const chunk of child.stdout) {
        if (result.length + chunk.length > 1024) throw Error("unexpected_cli_output");
        result += chunk;
      }
    }
    const code = await closed;
    signal.throwIfAborted();
    if (failed || code !== 0) throw Error(`backup_cli_failed:${args[0]}`);
    return result.trim();
  } finally {
    cancellation[Symbol.dispose]();
    if (child.exitCode === null && child.signalCode === null) stop();
    await closed;
  }
}
