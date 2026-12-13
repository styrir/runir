import assert from "node:assert/strict";
import { ESLint } from "eslint";

const eslint = new ESLint();
const domain = "src/domain/memory/domain-import-control.ts";
const cases = [
  [domain, 'import "../../app/server.js";', 1],
  [domain, 'export { createApp } from "src/app/server.js";', 1],
  [domain, 'export * from "../../storage/surreal/client.js";', 1],
  [domain, 'import type { Context } from "hono"; export type C = Context;', 1],
  [domain, 'import "@hono/node-server";', 1],
  [domain, 'import "hono/logger";', 1],
  [domain, 'type X = import("surrealdb").Surreal; export type { X };', 1],
  [domain, 'import SDK = require("surrealdb"); export { SDK };', 1],
  [domain, 'export const sdk = import(`surrealdb`);', 1],
  [domain, 'export const sdk = require("surrealdb");', 1],
  [domain, 'import "./boundary.js"; import "node:crypto";', 0],
  [domain, 'import "../storage/example.js";', 0],
  [domain, 'import "../../storage-extra/example.js";', 0],
  ["src/app/domain-import-control.ts", 'import "hono"; import "../storage/surreal/client.js";', 0],
  ["src/storage/domain-import-control.ts", 'import "surrealdb";', 0],
];
for (const [filePath, code, expectedErrors] of cases) {
  const [{ messages }] = await eslint.lintText(code, { filePath });
  if (!expectedErrors) assert.deepEqual(messages, []);
  const boundaryErrors = messages.filter(({ ruleId }) => ruleId === "domain/no-adapter-imports");
  assert.equal(boundaryErrors.length, expectedErrors, `${filePath}: ${code}`);
}
const rejected = cases.filter(([, , expectedErrors]) => expectedErrors).length;
console.log(`Passed ${cases.length} domain import controls (${rejected} rejected, ${cases.length - rejected} accepted)`);
