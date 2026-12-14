import type { Surreal } from "surrealdb";

export function verifyRestoreIdentity(original: Surreal, restored: Surreal, pageSize?: number, signal?: AbortSignal):
  Promise<{ equivalent: true; tables: number; indexes: number; rows: number }>;
