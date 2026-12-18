# Tests DOX - Test Suites And Fixtures

## Purpose

Primary Vitest and Python tests plus local fixtures for service behavior, hooks, plugins, schemas, storage, recall, capture, and harness helpers.

## Ownership

- Root `*.test.ts`: service, plugin, route, schema, hook, capture, recall, and storage tests.
- `integration/`: integration tests that may require external/local dependencies.
- `fixtures/`: test-only transcript/event/scenario fixtures.
- `helpers/`: shared test helpers.

## Local Contracts

- Tests should exercise behavior through the same surface clients use when the user asks for integration evidence.
- Raw integration artifacts must preserve exactly what the system produces; do not add presentation wrappers.
- Do not mark dependency tests as skipped simply because Docker/Ollama/service is down; start required services or report a real startup blocker.
- Mock only mapping/hydration or controlled unit seams; DB/service behavior belongs in the service.
- Native storage tests (lineage, protected writes, supersede, Noema promotion, lineage-carrying reads) may start only a fresh, owned, loopback, ephemeral SurrealDB memory process through the installed SDK, with synthetic ids and text. They must exercise the real schema, parser, authority mint and storage mappers, and must terminate the process in cleanup. They are opt-in and must never fall back to an operator endpoint.
- Protected-write tests cover valid, absent, malformed-present, spoofed and cross-user lineage rows; id collisions and concurrent same-id writes; compare-and-set races; precommit rollback; and monotonic lineage joins. Refusals must be content-free and must happen before any provider or content access.
- Unit tests for generic supersede preparation and Noema admission use the real exported functions and assert private-token identity, copied inputs, exact DB/table/user context, descriptor-checked collections, and that caller getters and traps are never invoked.
- Summary-contract codec, builder and golden tests use synthetic, hand-labeled fixtures. The evaluator must invoke the real classifier, builder and serializer and compare static expected structures that stay independent of the code under test.
- Native qualification fixtures use the production 768-dimensional phase-two schema and make no similarity-ranking claim unless they exercise ranking.

## Work Guidance

- Use `README.md` and `docs/agent-guidance/test-admission.md` when deciding quality gates.
- Keep fixtures minimal and explicit about the contract they lock.

## Verification

- Run the specific test file(s) changed.
- For broad test infrastructure changes, run `npm run test:ci` or `npm run check` when warranted.
- Schema fixture changes may require `npm run test:schema:events`.
- `test/**` is lint-covered (it is not in the eslint ignore list); `npm run lint` must stay clean here. `src/__tests__/**` remains eslint-ignored.

## Child DOX Index

This subtree has no child AGENTS.md files yet.
