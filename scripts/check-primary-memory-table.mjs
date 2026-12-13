import assert from "node:assert/strict";
import { ESLint } from "eslint";

const eslint = new ESLint();
const filePath = "src/primary-memory-table-control.ts";
const rejected = [
  'export const choices = { tableName: "semiote" };',
  'export const choices = { "targetTable": "semiote" };',
  'export function read(evidenceTable = "semiote") { return evidenceTable; }',
  'export class Reader { constructor(readonly memoryTable: "semiote" | "memories" = "semiote") {} }',
  'export const tableName = "semiote" as const;',
  'export const current = ({ tableName: null })?.tableName ?? "semiote";',
  'export const choices = { tableName: process.env.BACKFILL_TABLE || `semiote` };',
  'export const choices = { evidenceTable: process.env.LEGACY ? "memories" : "semiote" };',
  'const choices = { tableName: "memories" }; choices["tableName"] = "semiote";',
  'export function read({ tableName: table = "semiote" }) { return table; }',
];
const accepted = [
  'import { PRIMARY_MEMORY_TABLE } from "./domain/memory/types.js"; export const choices = { tableName: PRIMARY_MEMORY_TABLE };',
  'export function read(targetTable = "memories") { return targetTable; }',
  'export type MemoryTable = "semiote" | "memories"; export const schema = "DEFINE TABLE semiote";',
  'export const response = { type: "semiote" };',
  'export function isCurrent(tableName: string) { return tableName === "semiote"; }',
  'const tableName = "kind"; export const choice = { [tableName]: "semiote" };',
];
for (const code of rejected) {
  const [{ messages }] = await eslint.lintText(code, { filePath });
  assert.equal(messages.length, 1, code);
  assert(messages.every(({ ruleId }) => ruleId === "memory/use-primary-table"), code);
}
for (const code of accepted) {
  const [{ messages }] = await eslint.lintText(code, { filePath });
  assert.deepEqual(messages, [], code);
}
console.log(`Passed ${rejected.length + accepted.length} table choice controls (${rejected.length} rejected, ${accepted.length} accepted)`);
