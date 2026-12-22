# AGENTS.md — MinniApp

## Purpose

`MinniApp` is the local macOS 14+ menu-only capture process. It uses
`MinniCore` for policy, masking, persistence, access control and MCP.

## Ownership

This target owns NSWorkspace and AX triggers, the bounded AX reader, focused
window OCR, clipboard change observation, stop and idle scheduling, the menu,
login-item toggle and minute performance sampling. It does not own interpreted
memory or a new data store.

## Local Contracts

The app gate excludes Obsidian as a whole before any AX tree access, and excludes
clipboard changes attributed to it. `MinniCore` also unions its built-in
credential-app floor with the editable app exclusions at every app gate,
including clipboard attribution; bundle IDs and exact app names are matched
case-insensitively. The floor includes the known password-manager/Keychain
IDs, Proton Pass and the verified authenticator-vault ID. Banking and payment
seeds remain editable config defaults. For web-capable apps, the window gate climbs the
focused element's parent chain to the outermost web area, verifies its window
is the focused window, then gates its live URL and frame URL set. If focus is
unavailable or outside a web area, a leaf-pruned 150 ms / 400-node focused-window
walk discovers and gates every top-level web area and frame. An incomplete
walk skips the tick. AX text comes only from those checked areas' subtrees.
A complete supported `AXFrameSearchKey` search and a gate pass for the web
area plus every frame URL permit the primary two-call text-marker read
(`AXTextMarkerRangeForUIElement`, then `AXStringForTextMarkerRange`) on that
web area. The returned string includes iframe text. Incomplete, failed or
skipped frame search therefore never permits text markers; a complete gated
descendant search still permits the bounded element-walk fallback. The
top-level-only trust override permits neither AX content path. Use a 100 ms
messaging timeout on the web area and cap the returned text at 60,000
characters. After the cap, replace U+FFFC object separators with newlines and
collapse blank-line runs to one newline before masking and insertion. The
store's line splitter applies the same normalization to earlier rows for
near-duplicate comparison. Empty, unsupported or errored marker reads use the
bounded walk.
Only when both paths yield fewer than three letters is OCR eligible, with a
20-second minimum interval after actual recognition completion for an unchanged
window title; a title change allows one earlier. Prepared images reach the real Vision recognizer in order on every
limiter-eligible attempt, stopping at the first recognition error. A throw, nil
result or empty text after the recognizer callback is still an actual attempt;
a capture, crop, lock or other pre-recognition failure is not. Before insertion,
replace any run of at least three `•` or `●` bullets with fixed `[masked]`, then
apply credential masking. Keep the secure-focus skip.
Pass complete gated AX and OCR text to `MinniCore` for store-owned key-frame,
delta and near-duplicate selection; never construct or tag a delta in the app.
AX and legacy OCR use normalized exact line comparison, where whitespace-only
changes are intentionally equivalent and no new normalized lines means no
insert. The separate `screen-ocr/v1` formatting and provenance rules are the
canonical [OCR observation contract](../../../../docs/ops/mac-ocr-observation.md): its first
capture is a fresh full keyframe, an exact masked formatted repeat is a
near-duplicate, formatting-only changes become full keyframes, and original
masked novel lines remain exact deltas. A near-duplicate skip does not increment
the capture count. Clipboard keeps its existing insertion path. Delta recall
items expose their `anchorId` for context without claiming a reconstructed
screen.
For OCR, pass the ephemeral Vision acquisition alongside the gated text. The
acquisition contains only in-memory candidate strings, effective request
settings, capture timing, image/crop geometry and Vision observation metadata;
`MinniCore` applies the common whole-text mask before validating and storing
the bounded metadata-only `screen-ocr/v1` sidecar. Do not persist per-region
text, pixels, thumbnails, offsets or inferred message identity. A successful
nonempty attempt carries the ephemeral Vision acquisition; nil, empty and
thrown results carry no invented observation.
OCR crops each readable checked web-area frame separately, with URL and frame
rechecks before pixels and insertion. If any frame cannot be read, whole-window
OCR requires a complete full-window inventory of every reachable top-level web
area and frame before pixels and again at confirmation; incomplete, excluded
or unreadable URLs deny it. The window gate uses only title, live `AXURL`s and ephemeral `AXDocument`
paths before text or pixels are read. `AXUIElementsForSearchPredicate` with
`AXFrameSearchKey` queries frames inside a web area. Unsupported or failed
predicates invoke a bounded descendant fallback; errors never mean no frames.
`trustTopLevelWebAreaBundleIDs` defaults empty and is a case-insensitive,
operator-chosen residual: listed apps skip frame search but their observed
top-level URLs still pass every domain, private-window and Areas check.
Web-capable apps are detected from bundled engine
frameworks (including branded Chromium frameworks with an executable
`Helpers/chrome_crashpad_handler`, which also enables early manual AX preparation),
the WebKit browser IDs, or both an `Info.plist` HTTP(S) URL type
and an HTML document type (`public.html`, `public.xhtml`, `html`, or `htm`),
cached by bundle path; a missing or unreadable plist fails closed. Config
`webCapableBundleIDs` and `notWebCapableBundleIDs` default to empty and apply
case-insensitively at gate time; web-capable wins when both list an ID. Web-capable apps
also deny toolbar-only trees with no allowed live web-area
URL, including OCR. `about:blank` and `about:srcdoc` are neutral; `blob:` and
`data:` need an allowed HTTP(S) or `file:` web area. HTTP(S)
hosts and protected `file:` paths are checked across the focused area for AX
and the full inventory for OCR (top-level only for an explicitly trusted
bundle). Browser internal schemes deny that checked scope. `app:`,
`vscode-webview:` and `vscode-file://vscode-app/` (VS Code-family workbench,
e.g. Cursor) are allowed
only for Electron apps without HTTP(S) URL-type declarations, unless they
resolve to a protected file path; a `vscode-file:` path is gated like `file:`.
Only `com.t3tools.t3code` may use `t3code://app/` with an optional fragment.
The exact `com.openai.codex` bundled pages `app://-/index.html` and
`app://-/detached-window.html` are also permitted despite HTTP(S) registration:
query/fragment allowed, credentials/port denied. `app://fs`, other origins/pages
and missing addresses remain denied; all frame, domain, private and Areas checks apply. The
same-pid/window host cache feeds only the menu's Never capture domain item.
A browser that registers HTTP(S) but declares no HTML document type and bundles
no recognized engine framework is treated as a normal app: its AX web areas
are still URL-gated, but a toolbar-only tick is allowed. The operator adds its
bundle ID to `webCapableBundleIDs` to deny that tick.
A secure focused element forbids AX content and OCR. Unavailable focus permits
only the completed, checked web-area fallback or the non-web OCR residual; it
never permits an unchecked AX window read. A separate 30 ms focus budget with
a 15 ms AX timeout checks role/subrole before value reads. The app-level
fast-path `AXFocusedUIElement` query uses a separate 50 ms messaging timeout. Keep
screenshots in memory.

The menu distinguishes app, private-window, domain, password-field and
uncertain Personal Areas exclusions. Its Forget sheet combines a time range
with an all/app/site choice. `Clear all…` confirms with `Delete captures`,
`Delete captures and Pieces import`, then default/Escape `Cancel`.
The status line becomes `Capturing · <front app>` after a readable AX result,
dedupe, near-duplicate or inserted OCR. Scheduled/throttled OCR leaves the
last completed state unchanged; a new app, window, title or live URL set shows
`Checking · <front app>`. Acquisition failure reports `window capture unavailable`;
recognizer failure reports `text recognition failed`. Fixed perf reasons
distinguish missing/ambiguous windows, scale, output size, crops, screenshot
errors and recognizer errors without titles, URLs or exception text. Only
an actual empty recognition may report `no readable content`. Every async
result checks the active context generation, including switch-away-and-back,
and failure status checks fresh window metadata. Exclusion, permission and
stop states invalidate pending context. Missing Screen Recording permission
has its own status. Show `Never capture <site>` only for
an app whose bundle declares both an HTTP(S) URL handler and an HTML document
type; web capability alone does not make it a browser. The single `Agents`
submenu lists each registered consumer with tiers and its latest lookup time
(or `no lookups yet`), then a separator, up to five disabled recent lookup
rows, and `Show access log…`.
The menu keeps registration rows, latest lookup times, five recent lookup
rows, today's event count and ordinary capture controls. `menuNeedsUpdate`
performs no file scans, integrity checks, or large reads. The registrations
come from the small `consumers.json` registry; access times and today's count
use bounded indexed SQLite queries. Snapshot verification and retention run on
the utility queue. Forget retractions of `pre-restore-*` copies also run off
the main thread. `MINNI_DATA_DIR` is a test-only override.
The internal `--build-smoke` entry requires that override and exits before
AppKit, capture or operator-data access; the bundle build uses it to check
that the hardened-runtime app executable starts.

## Work Guidance

Settings changes go through `MinniApplication.change` to `AgentSettings`. A
change that restricts capture holds at once; one that allows more holds when it
is saved. An unsaved change is tried again until it is saved, outlives a
relaunch, shows in the menu and icon, and keeps the consent prompt open. Capture
code reads `settings.current()`, never the file. Only the consent prompt reads the
file, because an unsaved answer is no answer. Main-thread store reads use
`menuStore`, since a capture on `store` can wait for another writer.

Keep capture work on the utility queue.
On launch, a utility-queue task creates a verified snapshot when none exists
or the newest verified snapshot is older than `snapshotIntervalHours` (default
12, `snapshotKeep` 2). A timer repeats that due check at the configured interval. On launch and
daily, `retentionPurge()` deletes expired captured events and access
logs without taking or retracting snapshots. Rolling snapshots age out within
`snapshotKeep` × `snapshotIntervalHours` past live-store retention (24 hours
by default). Operator `minni purge` and every app-initiated forget retain
snapshot retraction and replacement off the capture thread. Capture may
continue inserting between bounded online backup steps. Snapshot failures are
recorded in content-free `perf.log` lines. `perf.log` rotates once to
`perf.log.1` at 32 MB. Startup, MCP port, snapshot, purge, config-save and
login-item errors go to the unified log (subsystem `com.styrir.minni`), never
with captured content; check with
`log show --last 7d --predicate 'subsystem == "com.styrir.minni"'`.
The menu's "Read session history in the background" switch (`ReaderSwitch`) asks one
`BackgroundReading` controller and shows what it answers: the switch, a line saying what was
verified or why it cannot be turned on (ad hoc signing, another data folder, outside
Applications), and one button (Repair, or Open Login Items). Every call to the registration
service runs inside that controller's actor; the menu only reads the cached answer. Opening it
starts a look and says "Checking…" until the look ends, then the open rows follow. A Repair
pressed during a look is queued behind it, and an Off pressed meanwhile cancels it. On is not
offered while an Off runs and is queued, not lost, while macOS has not finished a removal; the
retry takes its action from the owner's latest press. A removal macOS refuses shows the switch
still on, and the next press asks for Off again. The settled line is kept in the agent's preferences as a `ReaderSwitchRecord`
for the window's Settings to show.
`BackgroundReading.forLaunch` gives the switch its controller only in an app signed with an identity and
launched without `--test-run`. Any other launch, an ad hoc build included, reads "Not available in this
build" and never reaches macOS's service. `ReaderLoginItem.swift` holds the one place that calls
`SMAppService` for the reader (`BundledReader`); tests put a stand-in there and must never call the real
one. A look asks macOS for the status first, says what that is whatever was saved, and never registers or
removes anything; Off is offered whenever macOS has the reader on. Only a press starts a registration or
a removal; a launch carries out the saved choice (an unfinished Off, or the repair of a changed app). A press is carried out even when something else is running,
and macOS's late answer to an Off that is already settled changes nothing. Status is asked of macOS each time, and "verified" needs the reader's own answer through
`RunirReaderLink`. A refused registration is tried once more after removing what macOS kept of an earlier
build, never when the owner does not allow it; after that the line gives macOS's own reason, which also
goes to the unified log.
With the default-on config toggle,
set only `AXManualAccessibility` for Electron/Chromium-engine apps before
metadata; fall back once to `AXEnhancedUserInterface` only when manual is
unsupported. Other apps set enhanced only if their first complete metadata
snapshot is empty. Latch final AX results per pid; retry only
`cannotComplete`, at most three attempts at least 30 seconds apart. After
success, skip that pid's capture and clipboard metadata for one second. Limit
capture metadata to one walk per pid/window per two seconds and clipboard
metadata independently to one walk per pid/window per one-second poll. A focused
window or title change bypasses either limit; a focused-element change alone
does not. Every eligible clipboard poll needs a fresh metadata walk. A rate or
warm-up skip, failed walk, or denied poll discards any pending change and breaks
attribution; no old URL evidence can authorize content, clipboard or OCR.
OCR inventory and confirmation bypass these limiters.
Incomplete first non-web inventory does
not latch the empty-tree enhancement decision. The focused-web fast path has
a 150 ms / 60 AX-call ceiling. OCR full-window inventory has a 400 ms /
3,000-node ceiling. Non-web metadata has a shared 400-node / 150 ms ceiling,
including predicate fallback. Incomplete non-web metadata denies AX content;
window OCR is allowed only after app, title/private and observed AXDocument
checks when `strictNonWebOCR` is false (default). Set it true for the prior
deny behavior. A slow non-browser tree may hide an embedded web view; this
OCR path then cannot check its URL. Metadata
inventory prunes `AXButton`, `AXStaticText`, `AXImage`, `AXRadioButton`,
`AXCheckBox`, `AXPopUpButton`, `AXMenuButton`, `AXTextField` and `AXLink`
before requesting `AXChildren`. A web area hidden below one of these leaf
roles is undiscoverable by inventory; this is the pruning residual. Content has
its own 1,500-node / 40 ms budget, extended to 150 ms for a checked web-area
window fallback; an empty tree waits for the next tick. Batch
metadata role, subrole, children and URL reads with
`AXUIElementCopyMultipleAttributeValues` and retain an app-element AX timeout.
Fetch AX
children with a bounded `AXUIElementCopyAttributeValues` call. Probe the
current lock, screen saver and main-display sleep state at the start of each
capture tick, before AX content, before OCR recognition, before each insert,
and before a clipboard read. Per-read AX budget checks use only notification
and pause latches; the direct session probe never runs during a node walk.
Notification starts latch until their
matching end notification; a direct probe can only add a stop. The direct
probe reads CGSession lock/screen-saver keys and display sleep at the
listed boundaries; it does not scan running applications. Recheck the
current config, focused app/window and live web-area URL set after OCR before
insertion. Check stop latches before reading the pasteboard string.
At every completed clipboard poll, record focused-element secure status and
compare pid, focused-window key and live focused-web-area URL set against the
immediately prior walked poll. Accept a changed count only when both endpoints
have safe focus, passed gates and matching evidence, and are at most 1.2 seconds
apart. A skipped or failed poll clears the prior snapshot and advances the
change-count baseline without reading clipboard text. Pass the observed capture state through insert and
the store's config recheck.
`SCShareableContent` runs only when a gated capture actually needs OCR. The
window match requires process/title and the AX window ID when available. With
no ID, focused AX geometry disambiguates same-title windows; multiple matches
still deny OCR. Geometry-selected whole-window OCR requires the fresh focused
AX frame to remain unchanged and match the selected capture before insertion.
Do not cache the window mapping across attempts. The
window screenshot request scales display-backing pixels by the lesser of 1,
1,600 / width and 1,200 / height, rounding each axis independently. Set
`scalesToFit = true` and `preservesAspectRatio = false` so the window fills the
requested image without padding. A returned image-size mismatch denies OCR
before Vision. Map checked web-area frames with separate X/Y image-pixel-per-point
factors, round inward and inset each edge by two pixels; drop empty crops and
require retained crops to stay inside the image. A changed frame denies OCR.
The exact full-window image or retained web-area crops stay in memory. An
eligible attempt recognizes them in order and stops at the first error. Runtime OCR has no
thumbnail comparison, pending candidate, or insertion commit handshake. The
`OCRThumbnail` factory and `OCRChangeDetector` remain measurement-only
references; their legacy perf fields and
exit enum values remain available for parser compatibility, but runtime
unchanged exits are no longer produced. Record the limiter at completion of
an actual recognizer attempt, including nil, empty and thrown results; do not
advance it for pre-recognition failures. Use Vision `.accurate`
with `usesLanguageCorrection = false` and no explicit language override, leaving
the platform's default language selection in force. The
menu's custom surfaces are the Forget sheet, the consent prompt and the Apps
window.
Minute `perf.log` lines and `minni stats --perf` expose the dominant frontmost
bundle ID, fastpath_ticks, fastpath_no_web_focus, fastpath_ms, fastpath_calls,
inventory_walks, inventory_ms, inventory_incomplete, warm-up skips,
metadata_ticks_capture, metadata_ticks_clipboard, nodes,
AX calls, walk end reasons (including non-frame predicate results), enhancement
set attempts/results by AXError name, rate skips and predicate support by bundle ID only. They contain
no titles, URLs, paths or text.
Each capture, clipboard and OCR task records exactly one named exit reason.
The minute line uses content-free `reason_<name>` counts and
`minni stats --perf` aggregates them.
The line also has content-free `reason_ax_textmarker`, `textmarker_ms` sum,
`textmarker_errors`, and `textmarker_truncated` counters.
It retains content-free `reason_ocr_unchanged` and summed `ocr_thumb_ms` for
backward-compatible perf parsing; the no-skip runtime leaves these legacy
thumbnail fields at zero and does not emit an unchanged exit.
For AX and OCR frame storage it also has `reason_near_duplicate`,
`inserted_keyframe`, `inserted_delta`, `delta_chars`, and `keyframe_chars` as
totals, plus `inserted_keyframe_ocr`, `inserted_delta_ocr`,
`keyframe_chars_ocr`, and `delta_chars_ocr`. Framed OCR insertions count as
`reason_ocr_inserted` and store owns the insertion outcome; no thumbnail is
committed by MinniApp. Predicate observations use
one `predicate_<status>=<bundle>:<count>` token per bundle/status.

## Verification

Run `swift test --disable-sandbox`, `swift build --disable-sandbox -c release
--product MinniApp`, and `scripts/build-app.sh` from `apps/mac`. Live permission,
thermal and installed-app behavior need checking on a real Mac.
