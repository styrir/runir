// Seam checks for the delivery-holds driver: how control verdicts decide holds.
// Run with: node --test scripts/qualify-mcp-delivery-holds.test.mjs
import assert from "node:assert/strict";
import { test } from "node:test";
import { HOLDS, controlVerdict, resolveHolds } from "./qualify-mcp-delivery-holds.mjs";

// Builds a control the way the driver records one: the verdict comes only from its checks.
const control = (id, checks) => ({ id, checks, ...controlVerdict(checks) });
const allTrue = (names, extra = {}) => ({ ...Object.fromEntries(names.map((n) => [n, true])), ...extra });

test("a hold resolves only when its control passed and every named check is true", () => {
  for (const hold of HOLDS) {
    const [resolved] = resolveHolds([hold], [control(hold.control, allTrue(hold.checks))]);
    assert.equal(resolved.resolved, true, hold.id);
  }
  const [noControl] = resolveHolds([HOLDS[0]], []);
  assert.equal(noControl.resolved, false);
  assert.deepEqual(noControl.missing, HOLDS[0].checks);
});

test("any single false check leaves that hold open", () => {
  for (const hold of HOLDS) {
    for (const name of hold.checks) {
      const [res] = resolveHolds([hold], [control(hold.control, allTrue(hold.checks, { [name]: false }))]);
      assert.equal(res.resolved, false, `${hold.id} with ${name} false`);
      assert.deepEqual(res.failed, [name]);
    }
  }
});

test("a control with a failed precondition leaves its holds open even when the named checks are true", () => {
  for (const [id, precondition] of [["C3D", "hiddenRowsAdded"], ["C12", "slowCallLongEnough"], ["C7B", "positiveBefore"]]) {
    const holds = HOLDS.filter((h) => h.control === id && !h.checks.includes(precondition));
    assert.ok(holds.length > 0, id);
    const names = [...new Set(holds.flatMap((h) => h.checks))];
    const ctrl = control(id, allTrue(names, { [precondition]: false }));
    assert.equal(ctrl.passed, false, id);
    for (const res of resolveHolds(holds, [ctrl])) {
      assert.equal(res.resolved, false, `${res.id} with ${precondition} false`);
      assert.deepEqual(res.failed, []);
    }
  }
});

test("a control with no checks never passes", () => {
  assert.equal(controlVerdict({}).passed, false);
  assert.equal(controlVerdict({ a: "true" }).passed, false);
});
