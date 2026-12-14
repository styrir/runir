import { describe, expect, it } from "vitest";
import { resolveStorageMode, type StorageModeEvidence } from "../storage-mode.js";

// No binding or store is visible. That alone says nothing about install history.
function decide(evidence: Partial<StorageModeEvidence>) {
  return resolveStorageMode({
    explicitMode: null,
    binding: null,
    priorStore: "none",
    legacyExternalConfigured: false,
    confirmedFreshInstall: false,
    freshEmbeddedQualified: false,
    ...evidence,
  });
}

describe("resolveStorageMode", () => {
  it("keeps legacy external configuration even when embedded is qualified", () => {
    const legacy = { legacyExternalConfigured: true, freshEmbeddedQualified: true };
    const external = { status: "resolved", mode: "external", source: "legacy" };
    expect(decide(legacy)).toStrictEqual(external);
    expect(decide({ ...legacy, priorStore: "external" })).toStrictEqual(external);
    expect(decide({ ...legacy, explicitMode: "embedded" })).toStrictEqual({ status: "stop", code: "storage_conflict" });
  });

  it("reopens only the bound store and refuses to replace a missing one", () => {
    for (const binding of ["embedded", "external"] as const) {
      expect(decide({ binding, priorStore: binding })).toStrictEqual({ status: "resolved", mode: binding, source: "binding" });
      expect(decide({ binding, explicitMode: binding, freshEmbeddedQualified: true })).toStrictEqual({
        status: "stop", code: "bound_store_missing",
      });
    }
  });

  it("rejects conflicting evidence instead of letting one signal switch the store", () => {
    const bound = { binding: "embedded", priorStore: "embedded" } as const;
    const conflict = { status: "stop", code: "storage_conflict" };
    expect(decide({ ...bound, explicitMode: "external" })).toStrictEqual(conflict);
    expect(decide({ binding: "external", priorStore: "external", explicitMode: "embedded" })).toStrictEqual(conflict);
    expect(decide({ ...bound, legacyExternalConfigured: true })).toStrictEqual(conflict);
    expect(decide({ ...bound, priorStore: "external" })).toStrictEqual(conflict);
    expect(decide({ ...bound, confirmedFreshInstall: true })).toStrictEqual(conflict);
    expect(decide({ priorStore: "both" })).toStrictEqual(conflict);
    expect(decide({ priorStore: "embedded", legacyExternalConfigured: true })).toStrictEqual(conflict);
  });

  it("does not infer a fresh install or adopt an unbound store on upgrade", () => {
    const ambiguous = { status: "stop", code: "ambiguous_install" };
    expect(decide({ freshEmbeddedQualified: true })).toStrictEqual(ambiguous);
    expect(decide({ explicitMode: "embedded", freshEmbeddedQualified: true })).toStrictEqual(ambiguous);
    expect(decide({ priorStore: "embedded", explicitMode: "embedded", freshEmbeddedQualified: true })).toStrictEqual(ambiguous);
    expect(decide({ priorStore: "external" })).toStrictEqual(ambiguous);
    expect(decide({ binding: "unknown", legacyExternalConfigured: true })).toStrictEqual(ambiguous);
    expect(decide({ binding: "embedded", priorStore: "unknown" })).toStrictEqual(ambiguous);
    expect(decide({ priorStore: "unknown", confirmedFreshInstall: true, freshEmbeddedQualified: true })).toStrictEqual(ambiguous);
  });

  it("gates fresh embedded selection without falling back or overriding explicit external", () => {
    const fresh = { confirmedFreshInstall: true };
    const qualified = { ...fresh, freshEmbeddedQualified: true };
    const blocked = { status: "stop", code: "embedded_not_qualified" };
    expect(decide(fresh)).toStrictEqual(blocked);
    expect(decide({ ...fresh, explicitMode: "embedded" })).toStrictEqual(blocked);
    expect(decide(qualified)).toStrictEqual({ status: "resolved", mode: "embedded", source: "fresh" });
    expect(decide({ ...qualified, explicitMode: "embedded" })).toStrictEqual({ status: "resolved", mode: "embedded", source: "explicit" });
    const explicitExternal = { status: "resolved", mode: "external", source: "explicit" };
    expect(decide({ ...fresh, explicitMode: "external" })).toStrictEqual(explicitExternal);
    expect(decide({ ...qualified, explicitMode: "external" })).toStrictEqual(explicitExternal);
  });
});
