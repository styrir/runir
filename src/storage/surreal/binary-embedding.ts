import { endianness } from "node:os";
import type { SurrealClient } from "./surreal-client.js";

// The embedded engine is pinned to Apple silicon. Never interpret host-endian
// bytes from an unsupported runtime as little-endian coordinates.
export function packEmbedding(values: readonly number[]): ArrayBuffer {
  if (endianness() !== "LE" || !Array.isArray(values)) throw Error("invalid_embedding");
  const vector = new Float64Array(values.length);
  for (let i = 0; i < values.length; i++) {
    if (!Number.isFinite(values[i])) throw Error("invalid_embedding");
    vector[i] = values[i]!;
  }
  return vector.buffer;
}

export function vectorView(bytes: unknown): Float64Array {
  if (endianness() !== "LE" || !(bytes instanceof ArrayBuffer) || bytes.byteLength % 8) {
    throw Error("invalid_binary_embedding");
  }
  return new Float64Array(bytes);
}

export function readEmbedding(value: unknown): number[] | undefined {
  if (value instanceof ArrayBuffer) return Array.from(vectorView(value));
  return Array.isArray(value) ? value : undefined;
}

export function storedEmbedding(db: Pick<SurrealClient, "writeIndex">, table: string, values?: readonly number[] | null) {
  if (!values?.length) return null;
  return db.writeIndex && table === "semiote" ? packEmbedding(values) : values;
}
