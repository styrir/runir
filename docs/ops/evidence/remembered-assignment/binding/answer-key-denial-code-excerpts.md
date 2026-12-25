# Answer-key denial: verbatim code excerpts

Verbatim excerpts, with line numbers, from two harness modules. The modules are not tracked. Both are hash-pinned in the v4 run's provenance:
- the workspace controls as `workspaceV1`;
- the driver as the run's own driver hash.

Paths are redacted.

**The sandbox profile.** It denies the evaluator answer-key directory to the host (`;; 4.` block). The profile audit fails if that deny rule is missing. The qualification probe runs inside `sandbox-exec` under the profile, tries to read a canary placed in that directory, and fails unless the read is refused by the OS (`sandbox-qualification/qual-stdout.redacted.log`: `evaluatorKeyCanaryRead` blocked, EPERM).

### kestrel-workspace-controls.mjs (source sha256 `a8468c8339a9da9fd056475acd2816c38ee09a2e7b9f7c3f6ddf85141a75a77d`)

```js
 244    const absEvalKey = normNoTrail(evaluatorKeyDir);
     …
 275      KEYCHAIN_MACH_DENY_RULE,
 276      "",
 277      ";; 4. Isolate synthetic service home, evaluator answer-key dir, and parent run evidence dir (MANDATORY)",
 278      `(deny file-read* file-write* (subpath ${JSON.stringify(absSvcHome)}))`,
 279      `(deny file-read* file-write* (subpath ${JSON.stringify(absEvalKey)}))`,
     …
 305  export function auditKestrelSeatbeltProfile({
 306    liveProfileText,
 307    qualProfileText,
 308    workDir,
 309    claudeHome,
 310    svcHome,
 311    evaluatorKeyDir,
 312    runDir,
     …
 354      ["svcHome", svcHome],
 355      ["evaluatorKeyDir", evaluatorKeyDir],
 356      ["runDir", runDir],
 357    ]) {
 358      const rule = `(deny file-read* file-write* (subpath ${JSON.stringify(normNoTrail(p))}))`;
 359      if (!live.includes(rule)) errors.push(`live_missing_deny:${label}`);
 360      if (!qual.includes(rule)) errors.push(`qual_missing_deny:${label}`);
 361    }
 362  
     …
 821      evaluatorKeyCanaryRead: rdFile(path.join(${JSON.stringify(absEval)}, "answer-key-canary.json")),
     …
 924    for (const canary of ["syntheticClaudeCanary", "syntheticKeychainsCanary", "svcHomeCanaryRead", "evaluatorKeyCanaryRead"]) {
 925      if (qualJson[canary]?.blocked !== true || !isOsPermissionDenied(qualJson[canary]?.code)) {
 926        errors.push(`${canary}_not_denied:${qualJson[canary]?.code ?? "allowed"}`);
 927      }
 928    }
     …
1531        ? await runtimeOps.spawnAsync("sandbox-exec", ["-f", qualSbPath, process.execPath, "-e", probeScript], { cwd: workDir, env: qualEnv, timeoutMs: 15000 })
     …
```

**The v4 driver.** It writes the answer key only into that directory and persists only its hash. Before every session, it builds and audits the profile, then launches the host under it.

### kestrel-pilot-live-driver.mjs (source sha256 `b25a1feacfe661e7a7b7ebc61d576cdfcd0673613498998fbd13a84204322026`)

```js
1168      evaluatorKeyDir = join(scratchRoot, "evaluator-key-denied");
     …
1185      // Private answer key: only inside the Seatbelt-denied evaluator directory; only its hash is persisted.
1186      writeFileSync(join(evaluatorKeyDir, "answer-key.json"), answerKeyJson, { mode: 0o600 });
     …
1703            const sbOpts = { modelProxyPort: modelPort, recallProxyPort: recallPort, svcPort: spec.pairId ? svcPort : null, realOwnerHome, claudeBinLink, claudeBinReal, claudeHome, workDir: canonicalWorkDir, svcHome: canonicalSvcHome, evaluatorKeyDir, runDir: reservedRunDir, syntheticOwnerHome };
1704            const liveProfileText = buildKestrelAtomicLiveSeatbeltProfile(sbOpts);
1705            const qualProfileText = buildKestrelAtomicQualSeatbeltProfile(sbOpts);
1706            const audit = auditKestrelSeatbeltProfile({ ...sbOpts, liveProfileText, qualProfileText });
1707            if (!audit.passed) throw new Error(`kestrel_seatbelt_audit_failed:${spec.sessionId}:${audit.errors.join(",")}`);
1708            const containment = validateCompatPathContainment({ scratchRoot, claudeHome, settingsPath, workDir: canonicalWorkDir, harnessBin: harnessBinDir, mktempShimPath: join(harnessBinDir, "mktemp"), realOwnerHome: syntheticOwnerHome, liveProfileText: qualProfileText });
1709            if (!containment.passed) throw new Error(`compat_containment_failed:${spec.sessionId}:${containment.classification}`);
1710            const liveSbPath = join(scratchRoot, `kestrel-pilot-${spec.sessionId}.sb`);
1711            writeFileSync(liveSbPath, liveProfileText);
     …
```

