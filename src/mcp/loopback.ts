import { request } from "node:http";

const LOOPBACK_BASE_RE = /^http:\/\/(127\.0\.0\.1|\[::1\]):([1-9]\d{0,4})\/?$/;

export type LoopbackConfig = {
  hostname: string;
  port: number;
  token: string;
};

export function resolveLoopbackConfig(opts: {
  enabled: boolean;
  baseUrl: string | undefined;
  token: string | undefined;
  tokenPattern: RegExp;
  blocked: boolean;
}): LoopbackConfig | undefined {
  const base = LOOPBACK_BASE_RE.exec(opts.baseUrl ?? "");
  if (
    !opts.enabled
    || !base
    || Number(base[2]) > 65535
    || !opts.token
    || !opts.tokenPattern.test(opts.token)
    || opts.blocked
  ) {
    return;
  }
  return { hostname: base[1] === "[::1]" ? "::1" : base[1], port: Number(base[2]), token: opts.token };
}

export type LoopbackPostResult =
  | { ok: true; text: string }
  | { ok: false; kind: "denied" | "invalid" | "unavailable" };

/**
 * Single direct loopback socket: no global agent, environment proxy, redirects,
 * or retries. Caps UTF-8 bytes by `budget * 128` (longest cl100k_base token).
 */
export async function postLoopbackJson(opts: {
  config: LoopbackConfig;
  path: string;
  body: Record<string, unknown>;
  budget: number;
  signal: AbortSignal;
}): Promise<LoopbackPostResult> {
  try {
    const response = await new Promise<import("node:http").IncomingMessage>((resolve, reject) => {
      const req = request({
        hostname: opts.config.hostname,
        port: opts.config.port,
        path: opts.path,
        method: "POST",
        agent: false,
        signal: AbortSignal.any([opts.signal, AbortSignal.timeout(15000)]),
      }, resolve);
      req.once("error", reject);
      req.setHeader("Content-Type", "application/json");
      req.setHeader("Authorization", `Bearer ${opts.config.token}`);
      req.end(JSON.stringify(opts.body));
    });
    const status = response.statusCode;
    const contentType = response.headers["content-type"]?.split(";", 1)[0]?.trim().toLowerCase();
    if (status !== 200 || contentType !== "application/json") {
      response.destroy();
      return {
        ok: false,
        kind: status === 403 || status === 401 ? "denied" : status === 400 ? "invalid" : "unavailable",
      };
    }
    const chunks: Buffer[] = [];
    let bytes = 0;
    for await (const chunk of response) {
      bytes += chunk.length;
      if (bytes > opts.budget * 128) {
        response.destroy();
        return { ok: false, kind: "unavailable" };
      }
      chunks.push(chunk);
    }
    const text = new TextDecoder("utf-8", { fatal: true }).decode(Buffer.concat(chunks));
    return { ok: true, text };
  } catch {
    return { ok: false, kind: "unavailable" };
  }
}
