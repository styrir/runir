# Compiler coverage after pruning

At integration `6aebcad6485c0313163341cdc884fb6457660f8b`, the strict root project passed. It checked **268 of 649 tracked TypeScript files**, including all 242 non-test sources under `src`, one imported fixture there, two CLI files, nine Studio files, the root entry point, 12 of 28 scripts and [the trace shapes](../../test/trace-types.ts). Imports can bring excluded files back into the program. Counting [configuration patterns](../../tsconfig.json) misses three scripts and the fixture.

**None of the 325 collected test files or the Pi extension entered that program.** Fast collected 318 files, Studio nine and slow seven. Together they registered 3,589 distinct cases. The 31 other tracked `.test.ts` files are outside this inventory. Vitest and the Pi harness can execute transpiled code with type errors. Lint and a green runtime suite cannot establish a compiler guarantee.

## Scope decisions

| Inputs | Strict probe before injection | Decision |
| --- | --- | --- |
| Root project | Clean | Keep CommonJS, Node resolution, strict and no emit. Keep the explicit trace fixture. |
| All 28 scripts | CommonJS produced 29 diagnostics including 28 module errors. ESNext with Bundler resolution left one TS7022 in [the scrub cursor](../../scripts/source-layer/scrub.ts#L329). | Type the cursor against its persisted checkpoint. Start the additional check here. |
| Collected Vitest files | CommonJS produced 190 diagnostics. The same ESNext options as scripts left 119 across 25 files. One is the imported scrub cursor. The other 118 affect 24 suites, including mocks inferred to accept zero arguments. | Share the script environment. Add clean suites first, then repair the affected mocks against their actual signatures. Include every lane and review the excluded files separately. |
| [Pi entry point](../../plugins/runir-pi/extensions/runir-memory.ts) | Without peers, 29 diagnostics include two missing modules. With both actual Pi 1.10.0 declaration trees, six remain. | Check the plugin with a pinned compatible host in its own package scope. Five accesses assume a user prompt on a union that also allows custom messages. Narrow on message type before reading a prompt. Type the UI call at line 1380 before passing a type argument. |

These are measured proposals. No new compiler gate is active. Keep runtime checks for parsed HTTP input, storage, lifecycle events and plugin messages. A static annotation cannot validate those inputs.

## Reproduction and fault checks

Use a disposable copy with Node 22.23.5, the lockfile install, TypeScript 5.9.3 and Vitest 4.1.2. Compare `git ls-files '*.ts'` with normalized paths from `node_modules/.bin/tsc -p tsconfig.json --listFiles`. With a fresh home and the pinned CLI on PATH, run `node scripts/test-guard.mjs --inventory inventory.json collect`. Deduplicate each profile's `cases[].file` and `cases[].id` across profiles.

For each row, copy only the root compiler options into a temporary project and set `files` to the measured inputs. For the ESM probes set `module` to `ESNext`, `moduleResolution` to `Bundler` and `allowImportingTsExtensions` to true. For Pi map `@earendil-works/*` to the installed host's `@earendil-works/*/dist/index.d.ts` in `paths`. Use the real packages, without ambient shims.

Record `tsc -p scope.json --pretty false` diagnostics, append `const __coverageProbe: number = "bad";` to the following files within their respective scopes, rerun and restore. Each named file gained exactly one TS2322. No existing diagnostic disappeared or changed.

- Root entry `index.ts` and `test/trace-types.ts`
- Script `scripts/migrate-canonical-tenant.ts`
- Suites `src/__tests__/config.test.ts`, `tools/review-studio/__tests__/app.test.ts` and `test/integration/containerized-deps.test.ts`
- Extension `plugins/runir-pi/extensions/runir-memory.ts`
