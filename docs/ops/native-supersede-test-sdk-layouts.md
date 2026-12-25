# Native supersede test in both storage layouts

Record for Verk contract vk-5046. It shows that `test/processing-lineage-supersede-compose-native.test.ts` passes whether or not the storage engine is installed under `src/node_modules`.

## Cause

`npm run setup` installs a second copy of the `surrealdb` SDK under `src/node_modules` (2.2.2); the root copy is 2.0.3. Code under `src/` resolves the bare `surrealdb` import to the `src/` copy. The test imported `DateTime`, `RecordId` and `Uuid` from `test/`, which resolves to the root copy. Values returned through the storage code therefore failed the test's `instanceof` checks.

Production is not exposed. The service entry `index.ts` imports only from `src/`, and every SDK import there resolves to one copy.

## Change

- `src/storage/surreal/__tests__/sdk-values.ts` re-exports the three classes from inside `src/`. The production build excludes `__tests__`.
- The test imports them from that helper. No assertion changed.

## Runs

Revision `d884b1f6d6212e8bfd4e64e43bd58fecf13ff750`, Node v26.15.1, Vitest 4.1.2, darwin-arm64. File hashes at that revision:

- test file sha256 `16b6919aadbc198b076797294dda0a306524cd320165c615068da308d2e7e7c1`
- helper sha256 `ceb735be0c52b66597ed30e87d185caa4124fd0007e1a13bf6a6c21e7798e880`

The setup layout was built with `npm ci --prefix src --include=optional --ignore-scripts --no-audit --no-fund`. That is the same install `npm run setup` performs, without starting storage. It gives `src/node_modules/surrealdb` 2.2.2 alongside root 2.0.3.

Command: `npx vitest run test/processing-lineage-supersede-compose-native.test.ts`

| Layout | Test file | Result |
| --- | --- | --- |
| `src/node_modules` present | `d884b1f6` | 24 passed of 24 |
| `src/node_modules` absent | `d884b1f6` | 24 passed of 24 |
| `src/node_modules` present (control) | base `3b788eb8` | 7 failed, 17 passed |

## To repeat

```sh
npm ci --prefix src --include=optional --ignore-scripts --no-audit --no-fund
npx vitest run test/processing-lineage-supersede-compose-native.test.ts   # present
mv src/node_modules ../src-nm-aside
npx vitest run test/processing-lineage-supersede-compose-native.test.ts   # absent
mv ../src-nm-aside src/node_modules
```

No storage service is started, and port 7700 is not touched. The test runs its own in-memory `surreal` server on a free port.

## Out of scope

- The same defect class makes 2 cases in `test/processing-lineage-overlay-native.test.ts` fail in the setup layout. That test binds a root-copy `RecordId` into the storage client. This contract doesn't cover that file.
- `SDK_VERSION` in the test is resolved from the root copy and asserted as 2.0.3. In the setup layout, that isn't the copy the storage code runs.
