import type { privateEngine } from "../src/storage/private-engine.mjs";

type Surreal = Awaited<ReturnType<typeof privateEngine>>;

export function verifyRestoreIdentity(original: Surreal, restored: Surreal, pageSize?: number, signal?: AbortSignal):
  Promise<{ equivalent: true; tables: number; indexes: number; rows: number }>;
