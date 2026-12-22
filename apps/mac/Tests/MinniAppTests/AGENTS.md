# MinniApp focused routing tests

## Purpose

This boundary owns direct tests for MinniApp's OCR routing and completion-based
attempt accounting, acquisition failure provenance and active-context fencing.

## Ownership

The tests exercise the internal helpers used by `FocusedWindowOCR` and
`CaptureService`. Production capture, privacy, storage, and recall contracts
belong to `MinniCore` and `MinniApp`.

## Local Contracts

- Use synthetic in-memory `CGImage` values and injected recognizer callbacks
  only. Never use operator pixels, Screen Recording, TCC, the Minni data
  directory, credentials, or a live menu-bar service.
- Keep the real call-path helpers under test. Do not copy the thumbnail
  detector, scheduling replay, or limiter implementation into the tests.
- Assert ordered recognition of prepared images on each eligible attempt and
  immediate short-circuiting after the first recognition error. The existing
  `pid:windowKey`/title completion limiter remains the only runtime interval.
- Exercise same-title window matching with synthetic geometry and strict ID
  matching; the live coordinator must still require one unique candidate and
  confirm geometry-selected captures before insertion.

## Verification

Run `swift test --disable-sandbox --filter OCRNoThumbnailSkipTests` from
`apps/mac`, followed by the full package suite. These tests do not qualify live
capture, permissions, energy, thermal, workday, or OCR accuracy.
