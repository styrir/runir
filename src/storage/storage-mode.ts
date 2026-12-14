export type StorageMode = "external" | "embedded";

/** Normalized startup observations. No paths, credentials or runtime defaults. */
export interface StorageModeEvidence {
  readonly explicitMode: StorageMode | null;
  /** Persisted selection, not an environment override. Null means known absent. */
  readonly binding: StorageMode | "unknown" | null;
  /** With a binding, a matching mode must identify the exact bound store.
   * Use unknown when identity or presence cannot be verified, not none. */
  readonly priorStore: StorageMode | "none" | "both" | "unknown";
  /** Actual legacy settings, before filling in SURREAL_* defaults. */
  readonly legacyExternalConfigured: boolean;
  readonly confirmedFreshInstall: boolean;
  /** Release qualification for new installs, not permission to migrate. */
  readonly freshEmbeddedQualified: boolean;
}

export type StorageModeDecision =
  | { status: "resolved"; mode: StorageMode; source: "binding" | "legacy" | "explicit" | "fresh" }
  | { status: "stop"; code: "storage_conflict" | "bound_store_missing" | "ambiguous_install" | "embedded_not_qualified" };

/** Decide only. Neither an explicit mode nor a release gate can authorize a switch. */
export function resolveStorageMode(evidence: StorageModeEvidence): StorageModeDecision {
  const { explicitMode, binding, priorStore, legacyExternalConfigured, confirmedFreshInstall } = evidence;
  const modes = [explicitMode, binding, priorStore];
  const external = legacyExternalConfigured || modes.includes("external");
  if (priorStore === "both" || (external && modes.includes("embedded"))) {
    return { status: "stop", code: "storage_conflict" };
  }
  if (binding === "unknown" || priorStore === "unknown") return { status: "stop", code: "ambiguous_install" };
  if (binding !== null && priorStore === "none") return { status: "stop", code: "bound_store_missing" };
  if (confirmedFreshInstall && priorStore !== "none") return { status: "stop", code: "storage_conflict" };

  if (binding !== null) return { status: "resolved", mode: binding, source: "binding" };
  if (legacyExternalConfigured) return { status: "resolved", mode: "external", source: "legacy" };

  // An orphaned store or lost configuration requires recovery, not initialization.
  if (!confirmedFreshInstall) return { status: "stop", code: "ambiguous_install" };
  if (explicitMode === "external") return { status: "resolved", mode: "external", source: "explicit" };
  if (!evidence.freshEmbeddedQualified) return { status: "stop", code: "embedded_not_qualified" };
  return { status: "resolved", mode: "embedded", source: explicitMode === null ? "fresh" : "explicit" };
}
