# RunirSources

Puts the activity of every source (screen capture, agent sessions, whatever
comes later) into one local store with one record shape. Screens read the store
and never a source. Nothing here uses the network.

- `ActivityRecord`: the shape.
- `SourceAdapter`: what a source implements.
- `ActivityStore`: the SQLite file, its text index, ingest, queries and Forget.
- `ReadOnlyFile`: how a file-based adapter reads its inputs, and picks up where
  it stopped.
- `Adapters/Shared`: what the agent session adapters have in common: finding
  files, checking a line, filtering text, naming items.

## Record fields

| Field | Meaning |
| --- | --- |
| `id` | Hex SHA-256 of `source`, a zero byte and `sourceReference`, in UTF-8. Computed, never supplied. |
| `source` | The adapter's name: `capture`, `claude-code`, `codex`, `pi`, `grok-build`. An open set. |
| `sourceReference` | The item's stable name, unique in the whole source, as the source spells it. See Identity. |
| `sessionID` | The session it belongs to, if the source has sessions. |
| `kind` | `owner-turn`, `agent-turn`, `tool-call`, `subagent-work`, `screen-text`, `clipboard`, `presence` or `gap`. An open set. |
| `detail` | A short label, never content: the tool's name, the reason for a gap, how screen text was read; for `subagent-work` the tool's name, `delegated prompt`, `delegated reply` or `automated prompt`. Not searchable. |
| `startMs`, `endMs` | Milliseconds since 1970 UTC. Equal for a moment. `start` and `end` give them as dates. |
| `workingFolder`, `branch` | As the source recorded them. Do not resolve worktrees here. |
| `startedFrom` | What started the session, such as a terminal, a desktop app or another agent. |
| `appName`, `appID`, `windowTitle`, `address` | For screen sources: display name, bundle identifier, window title and URL. |
| `original` | Where the original is: a file and byte offset, or a database and row id. |
| `promptOrigin` | Where a prompt came from. Nil for anything else. See Prompts. |
| `isAutomatedPrompt` | True only if the source shows that no person sent the prompt just then. |
| `text` | The text itself, at most 256 KiB of UTF-8 (`maximumTextBytes`); the rest is cut off. Empty when there is none, as for a gap, or when it is not to be searched. |
| `withholding` | Why the source keeps the item from readers outside this Mac, such as `local-only`. Empty for most. A record with any reason must not be given to such a reader, nor counted, quoted or summarised for one. |
| `sourceRevision` | The source's own mark of this version of the item. Differs if the source deleted the item and reused its reference. Nil if that cannot happen. |
| `project` | Project id, confidence from 0 to 1, and the resolver rule. Nil until attributed. Manual assignments can omit the rule. |

Search covers `text`, `windowTitle` and `address`. Everything except `source`,
`sourceReference`, `startMs` and `kind` may be missing.

## Identity

`source` and `sourceReference` together are a record's identity. Two records
with the same pair are one record: the later replaces the earlier, and
forgetting one forgets the other.

- **Unique across the source.** An id that is only unique in its session carries
  the session: `<session id>/<item id>`. If an id can itself contain a character
  used to join the parts, make sure two different items cannot end up the same.
- **The same in a copy.** Tools copy earlier messages into new files when a
  session is resumed or forked. That is not new work, so the copy must get the
  reference of the original.
- **Stable.** The same item has the same reference every time it is read, from
  whichever file. Use the source's own ids. Use a byte offset only if there are
  none, because a rewritten file would then produce duplicates.
- **Compared in Unicode NFC.** Two spellings of the same characters are the same
  name, as they are to Swift's `==`. Source names, kinds and project ids are put
  in NFC where they enter. A reference is put in NFC to compute the `id`, which
  is what decides sameness, but kept as the source spells it so it can be looked
  up there. Nothing else is folded: case and accents count. References cannot
  contain a zero byte. Paths and working folders are not names and stay as they are.

The session adapters build references with `SessionReference`. Ids are checked
and escaped, and joined with `/`:

| Item | Reference |
| --- | --- |
| With an id of 32 characters or more (a UUID, or a long random id) | The id alone. It is the same item in any session. |
| With a shorter id | `<session>/<id>`. Pi's are copied into forks, so there it is `<id>@<time written>` without the session. |
| A tool call in a message | `<message>/<call id>` |
| Without an id | A stand-in after `~`, made from times or line numbers, which no id can look like. |

Claude Code ids also carry the time, and Codex ids say `item:` or `call:`. Grok
Build's event ids hold their session, so a message is always `<event id>@<time>`,
and a tool call always `<session>/call:<call id>`.

If several files hold the same item, the record is made from the one closest to
the original (`SourceBatch.copyRanks`), and among equals from the path that
sorts first. Files can be read in any order with the same result. An item
forgotten under one name is forgotten in every copy.

A source whose files say whose session it is apart from what was said in it gives a
`SessionStanding` with each batch. Then every stored record of the session is kept to
it, a copy never takes the place of its original, and what an item was once kept from
stays so, whichever record of it replaces which. The price: if a session that was said to
be a subagent's or a command's turns out to be a person's after all, what was stored of
it without words stays without them.

## Prompts

`owner-turn` means that someone prompted an agent, not that the owner typed it
at that moment. `promptOrigin` says what the source shows:

| Origin | Claude Code | Codex | Pi | Grok Build |
| --- | --- | --- | --- | --- |
| `typed` | The line says a person wrote it or it was typed. | The session runs in Codex's own terminal. | Never | Never |
| `app` | It came through an SDK, or an app started the tool. | The session was started by any other program. | Never | A command ran the session. |
| `parent-agent` | It is in a subagent's file. | The header says a subagent runs the session. | Never | The summary says it is a subagent's session. |
| `unknown` | Nothing says. | Nothing says, or there is a parent but not what it asked. | Everything else | Everything else |

In any source, a prompt that opens with a fixed line saying that another agent
sent it is from `parent-agent`.

`app` is not a sign of automation: people type into apps. `startedFrom` says
which program it was; no program is treated specially. `isAutomatedPrompt` needs
a positive sign in the file:

| Source | Sign that nobody sent it by hand |
| --- | --- |
| Any | It comes from a parent agent |
| Claude Code | A command ran the tool (`entrypoint` `sdk-cli`), and nothing says a person wrote it |
| Codex | A batch run (`source` `exec`), or a session Codex started by itself |
| Pi | None: its files do not say how a session was started |
| Grok Build | A command ran the session (`session_kind` `headless`) |

Automated prompts, and the answers of subagents, are `subagent-work` without
text: a task given to an agent is the input of a tool call. Task notifications,
scheduled runs and other things a tool tells its agent give no record.

**A message that is nothing but blocks in tags is a program's**, whatever the
tag and whatever the source says about the sender: terminal managers type such
messages into the tool, which then takes them for a person's. It gives no
record. If the tag is not on the adapter's list it counts as `unsupported`. If
such a block is at the start or the end of a prompt, beside other words, the
prompt is kept without its text and the block is counted. Tags inside a sentence
are the person's own. The price: a prompt that is only a pasted element is not
counted, and one that begins or ends with one cannot be searched.

## T3 Code

T3 Code starts other agents' tools, so what is done in it is already in their
session files. `t3-code` is a second name for those records, not a source with
records of its own. `SourceID.t3Code` holds the one rule. Codex and Claude Code
say it in their own files, and each of their records is judged by itself,
because a session can change hands. Pi and Grok Build do not say it, so a link
read from T3 Code's own store marks their records instead:

| Source | Counts as T3 Code if `startedFrom` is exactly |
| --- | --- |
| Codex | `T3 Code`, the `originator` in the session's header |
| Claude Code | `t3-code`, the `entrypoint` of the record's own line |
| Pi | `t3-code`, set when T3 Code names the session's exact file path |
| Grok Build | `t3-code`, set when T3 Code names the session's id, by its older Grok route only |

The links are read once per full pass, read-only, and only from the one place
under the account home where T3 Code keeps them. Nothing but the two links is
taken: no messages, titles or paths are stored. A link covers its whole Pi file,
so a session that was continued in T3 Code is labelled from its first line, and
a Grok Build id that matches no session labels nothing. If the T3 Code store
cannot be read (missing, busy, an unknown layout), the labels already set are
kept and none is added; the next pass tries again. A read that succeeds also takes a label away when its link is gone, for example after the thread is deleted in T3 Code. Pi and Grok Build items that
only T3 Code could have identified therefore stay under their own source until
a read succeeds.

A filter for `t3-code`, for the record's own source or for both finds the same
one record. The timeline and `searchCoverage` count it once, under T3 Code; its
session, reference and id stay the source's. `recordedSources` gives only real
sources, and `sourceChoices` adds T3 Code if anything names it. Forget for
`t3-code` takes the records that name it and leaves the rest of the session. It
removes only what began before the owner confirmed it, on every round, so
nothing recorded afterwards goes, even if a later pass first links it.
What ran in T3 Code without saying so stays under its source, outside the filter
and outside that Forget. Nothing is guessed from folders, times or words.

## Times of agent sessions

Sources keep different clocks, and none measures working time.

| | Claude Code | Codex | Pi | Grok Build |
| --- | --- | --- | --- | --- |
| Prompt | When its line was written; when it was sent, if that is recorded. | The start and end Codex noted. | When the message was made. | When the event was made. |
| Reply | When its line was written: a moment at the end. | The start and end Codex noted. | From when it was made until its line was written, including the saving. | When the event was made: a moment at the end. |
| Tool call | When its line was written. | When its line was written. | The end of the reply it is part of. | When the event was made. |

A message with nothing but tool calls gives only the tool calls, and one with
nothing but thinking gives nothing, in every source. So count neither turns nor
durations across sources as if they were the same.

## What an adapter must guarantee

1. **Idempotent.** Reading an item again gives the same reference and content.
2. **Read-only.** Open inputs for reading only: `ReadOnlyFile` for files, a
   read-only connection for databases. Swift cannot enforce this on adapter
   code, so each adapter needs a test that its inputs are unchanged.
3. **Resumable.** `read` takes the cursor it last returned and gives back the next
   one. `position` is a byte offset or row id. `state` carries what later items
   need from earlier ones, such as the working folder from a session header.
   Return batches of moderate size and set `hasMore`. `ReadOnlyFile.lines`
   leaves a half-written last line for next time. The store may ask for the same
   batch twice, so `read` must not remember anything outside the cursor.
4. **Reads the input it was given.** List files with `SourceInput.file` and open
   them with `ReadOnlyFile(input)`. It throws if the path now leads to another
   file, reads only as far as the file went when it was listed, and with a
   `root` follows no link below that folder. The store checks again after the
   read, drops what was read if the file was replaced, and lists the inputs
   again. For other inputs, such as a database, give an `identity` that changes
   when the input is replaced.
   Read with `scan`: it carries on from a cursor only if the file is untouched
   or still has the same bytes before the position, and starts over otherwise.
   Put what `cursor(state:)` gives into the batch, and set `start`.
5. **Counts what it leaves out.** Items known not to be activity add to
   `skipped`, broken ones to `failed`, and kinds or versions it does not know to
   `unsupported`. A line with `isTruncated` is broken: it was over the limit (64
   MiB). Check that before parsing, and do not let such a line change what the
   cursor remembers. One bad part must not cost the rest of its item. Never put a
   value that failed a check in a record or an error. Throw only when the input
   as a whole cannot be read. List folders that cannot be read as inputs too, so
   that they end up in `failedInputs`.
6. **Never logs text.** No record text, titles or addresses in logs, errors,
   `detail` or cursor `state`. Forget does not clean those up.
7. **Speaks only for itself.** Records carrying another source's name are
   rejected and counted as failed.
8. **Reports deletions if it must.** If deleting something in the source should
   delete it here, implement `deletedReferences(among:)`. Throw when the source
   cannot be read; reporting everything as deleted would erase it. The store
   asks in pages after it has read, or before if `reconcilesFirst` is true, and
   removes nothing unless every page was answered. Leave the method out if
   deletions do not carry over, and the store does not ask. If the source can be
   replaced between two pages, or can reuse a deleted item's reference, write
   `reconciliation()` instead and give records a `sourceRevision`. It can also
   list the inputs there still are; cursors of any others are then removed.
   Ingests may overlap: only a record that still has the revision you were asked
   about is removed. Without revisions the pass is repeated if anything from the source
   was saved meanwhile.
9. **Says why, if it can.** Throw `SourceRefusal` with a reason that is safe to
   show. It ends up in `IngestReport.refusals`. It can also say that the reason
   holds for other inputs, which are then not tried, or that it may pass soon,
   and then the store lists the input again and retries for about a second.

The store does the rest. It saves each batch and its cursor in one transaction,
drops and rereads a batch if another ingest or a reset moved the cursor since
(after five times in a row it reports the input in `failedInputs` and leaves it
for the next ingest), starts an input over if the file was replaced or got shorter, and leaves the
resolver's project in place when a record is updated (unless its working folder
changed).

## Project attribution

Call `ProjectResolver.attribute(in:)` off the main thread after ingest.
The result lists changed folders. For the decision on an individual record
read `project.rule`. Only pending and inferred records normally need a
read. Late arrivals can also require a folder's earlier direct observations.

Use `store.assignProject(project, toWorkingFolder: folder)` for an owner
correction. This assigns existing and future records with that recorded
folder until cleared with nil. The explicit `owner` rule takes precedence.
Assignments and repository identities survive rebuilding the observation cache.
Count these separately from automatic decisions in accuracy measurements.

- Only live Git and exact worktree registrations, including remembered
  observations, earn 1 automatically. An earlier record that predates the
  observed checkout gets 0.6. A missing or empty folder stays unassigned.
- A deleted descendant gets 0.85. A dedicated worktree parent gives 0.7,
  rising to 0.9 if all distinctive branches uniquely agree. Recently
  observed competing branch owners count for seven days from their last
  saved check. Unchanged checks refresh that time at most once an hour.
  A sibling name gives 0.5. A remaining build folder can retain a former
  project at 0.8. Other has confidence 0.
- The same Git directory keeps its id through remote and history changes.
  An observed move must match the directory's inode and creation time and
  the old location must have disappeared or been replaced. Each directory
  gets its own id, even while grouped with a copy. A fresh clone at the
  same path keeps that id if the normalized origin and initial commits
  are known and match and the old directory hasn't moved. Grouping clones
  requires matching origin or a direct local source, plus shared history.
  A shallow boundary never counts as an initial commit.
- A shallow copy starts with its own project at 0.9 (`shallow`). It can
  join a full checkout at 0.9 (`sameRemote`) even after local commits.
  The resolver compares the copy's reachable history with all eligible
  full checkouts. A match on the checked-out branch outranks a match
  found only on other local or remote-tracking branches. If distinct
  projects tie, the copy stays separate. A proven join survives branch
  switches while the directories still share an origin or direct source.
  Replacing a checkout does not transfer earlier activity to its successor.
- Git and filesystem probes run outside the write lock. Folder checks
  share the 30-second pass budget. A short pass resumes at the next folder.
  Two consecutive batches of stalled checks defer their common subtree
  for the pass. A volume with 32 expired calls still running gets no new
  probes until calls return. The process allows 64 outstanding calls in
  total. An unchecked folder keeps its existing assignments.
  The resolver checks each record still has the folder, time, branch and
  decision it read. One transaction saves the records, directory identities
  and observations together. A cancelled or killed pass leaves either the
  old state or the completed one. Other writers can wait during this final
  transaction. Unrelated capture writes do not invalidate discovery.

## Timeline days

Keep a `TimelineCache` for live store reads. Its actor uses
`timelineRecords(in:)` to read overlapping records without message text,
window data or original pointers. These partial records are for drawing only.
It retains the 31 most recently read complete days. Each read checks
`PRAGMA data_version` on the store's separate, persistent reader. Any commit
invalidates the cached days, including Forget or attribution from another
connection. The view still needs a signal to request fresh data: `state()` gives
the count of commits, and how often something was deleted. Nothing says what has
changed. Call
`invalidate(_:)` for changes outside the store, such as a change of prompt
policy. An empty range invalidates the day containing that moment.

The metadata query uses `records_time` for starts in the requested range
and the preceding six hours. Earlier overlaps need the partial index
`ON records(end_ms, start_ms) WHERE end_ms - start_ms > 21600000`.
Older stores still give the same records but can scan earlier history.

For an existing snapshot, use `try builder.replace(range:with:)` for complete
local days, including empty ones. Both bounds must be local day starts or
the call throws `StretchBuilder.SnapshotError.expectedLocalMidnights` without
changing the snapshot. Use `update(_:removing:)` for deltas. The builder
retains the supplied range. Recreate it after travel to regroup the same UTC
timestamps. Run snapshot builds off the main thread. `day(containing:asOf:)`
stops at the earlier of the cutoff and now. A nil `loadedExtent` means no
coverage claim and no inferred gaps.

- An owner minute is an estimate. Count the prompt minute and the next four
  by default, even across empty slices. The latest eligible prompt wins each
  minute, with the greatest record ID breaking a timestamp tie. End at local
  midnight, the cutoff or a stopped sample. A prompt in a stopped minute
  earns just that minute because the minute log can lag an unlock.
  Only an explicit parent-agent or
  automated prompt is excluded. It still counts as session activity.
  App, SDK and unknown prompts count as uncertain. `promptOrigin` and
  `isAutomatedPrompt` decide it (see Prompts). The summary splits awarded
  minutes by origin and by the original `startedFrom` value, including nil.
- Agent minutes mean **clock minutes touched** by replies, tool calls or
  subagent work. A one-second call across a minute boundary touches two.
  Each project bucket counts once per minute. Project sums can overlap.
  Parallel minutes require two or more buckets, including Other and
  Unattributed. A span over six hours contributes only its observed endpoints
  and increments `clippedAgentRecords` on each day it touches. Summing this
  flag across days can count the same record more than once.
- The active wall clock counts distinct minutes with session or screen
  events. Screen events without a project have a separate strand. Awake
  samples indicate possible presence only. A combined locked, asleep or
  paused sample stops owner estimates but cannot establish agent sleep.
- Five-minute slices and fifteen-minute drawing slices carry project
  attributions and distinct supporting records. A prompt may support more
  than one slice. Read source counts from the desired aggregate directly.
  Stretches use observed endpoints, equal for a moment, and split after a
  pause of five minutes by default. Use `stretch.intersects(_:)` to include
  moments when filtering. Last activity includes the latest owner prompt
  and agent finish separately.
- Gaps cover session-free clock minutes, including leading and trailing
  fragments. Interior gaps use the pause threshold. Adjacent days can join
  matching fragments with `joins(_:)`. Each gap contains evidence segments.
  Missing or contradictory samples mean unknown presence. Only gaps
  overlapping clipped spans or unrecognized records have unknown session
  activity. Excluded prompts still interrupt gaps. A gap's
  `estimatedOwnerMinutes` counts the portion covered by prompt estimates,
  and `reason` distinguishes that overlap from inactivity.

## Searching

`recollect` finds records that hold every word typed, taken literally. It is
read-only, runs on the searching connection and belongs off the main thread.

- Order: the words side by side, then the words anywhere, then the words
  without the symbols they were typed with, then words that only begin that way
  (three letters or more). The newest come first within each.
  `precision` and `places` say why a record was found.
- The index holds letters and digits only. A word typed with symbols, such as
  `c++`, is checked in the text itself. If fewer than three letters or digits
  remain without them, it is found only as typed. Words without any letter or
  digit are given back in `leftOut`.
- The index takes Chinese, Japanese, Thai and other text without spaces for one
  long word up to the next space or punctuation, and finds it only by how it
  begins. Splitting it needs another tokenizer, and with that another schema.
- Control characters are shown as spaces, and a list never gets more than 400
  characters of a text.
- The matched words are marked in the title, the address and the part of the
  text around them. `moment` gives the whole text of one record, marked, with
  what started or was going on within a quarter of an hour on either side.
- `searchCoverage` says how many records a search went through, how many hold
  no words, and from when to when each source has anything. Use it to explain a
  search that finds nothing. It never shows that something did not happen.
- `isCancelled` stops a search midway. The text index does not listen while it
  opens the beginning of a very common word, about a quarter of a second with
  150,000 records. `RecollectionBenchmark` measures all of this.
- Printing any of these values shows no recorded text.

## Store guarantees

- One file, `activity.sqlite`, in `~/Library/Application Support/Runir/Activity/`. The
  file is 0600, its folder 0700 and left out of Time Machine backups. Only the
  folder can be overridden; it must be the store's alone and on a local disk.
- Keep the three empty, private files `activity.reader`, `activity.writer` and
  `activity.window` with the store. They are made before the database, never
  moved, replaced or removed. Only the upgrade from version 1 may make
  missing locks beside an existing store. A current store missing even one
  lock is refused with its folder settings unchanged. A stopped process keeps
  its lock. Exiting or being killed releases it.
- Open and write off the main thread. Take the folder's opening lock first
  if needed, then the process's recursive lock, then the writer file lock.
  Creation, migration and restoring WAL mode take both writer locks inside
  the opening. A current store opens without waiting for another writer.
  If an erasure retry would wait for the writer, it stays due for the next ingest.
  After opening, use `ActivityStore.locked` for each step, including ingest,
  cursor changes, project saves and attribution, Forget,
  erasure retries and explicit checkpoints. It checks the schema version
  again under the lock, including on nested calls. All openings in a process
  share the writer descriptor. Only the outer exit unlocks it.
  Never open a store or ask for colours inside a step. Colours use only the
  opening lock. An explicit log merge spends one wait budget across writers
  and readers. SQLite's own merge on close needs neither lock.
- `ActivityStore(forReading:)` opens a store that others write, with two read-only
  connections. It is nil while there is no store and makes nothing, so ask again
  later. It shows every later commit. It refuses a version 1 store with
  `upgradeRequired` before connecting, and a newer one with `newerSchema`. It
  needs the three lock files but never takes the writer lock. `locked` throws
  `readOnly`, also for an ingest that finds nothing new, and SQLite refuses a
  statement that writes without it. A checkpoint is different: SQLite would let a
  read-only connection empty a log that is already copied into the file, so the
  merge itself throws `readOnly` and `mergeLog` returns false at once. Neither the
  main file nor the log is written. SQLite makes the `-wal` and `-shm` files if
  they are missing and updates the index as for any reader.
- It writes only to a database it created. The store is built under a name of its
  own and moved into place, so anything else at that path is refused and left as
  it was: an empty file, a link, a file with a second name, another program's
  database, a schema it does not know.
- SQLite itself writes the `-wal` and `-shm` files beside it. An existing one is
  refused and left as it was if it is a link, has a second name, can be read by
  others, or does not start like SQLite's own. That is recognition, not proof:
  a private empty file, a forgery or another database's log under that exact
  name would pass, and so would a file swapped in by the same user while the
  store opens. The private folder is what keeps such files away.
- **Forget** takes a source, a time range or a project. It deletes the records in
  one transaction. Then it rebuilds the text index, rewrites the file and clears
  the old pages out of the write-ahead log, and only after that says `complete`.
- The records are gone at once. If their text cannot be erased from the file at
  once, `ForgetResult.erasure` says `waiting` (something else is using the
  store) or `failed` (for instance, the disk is full), and `explanation` puts it
  in words for the owner. Every ingest, every launch and `finishErasing()` tries
  again, and `IngestReport.erasure` says how it went. An ingest does not wait for
  a Forget that is clearing the file. It saves its records and says `waiting`.
- Other writers wait for one step of a Forget at a time, not for all of it. The
  step grows with the amount of text as well as with the number of records. With
  500,000 records of 220 characters (375 MB) the longest was 6.5 s in one run and
  10.3 s in another with more builds running beside it. With 660 characters
  (727 MB) it was 10 to 12 s, and 27 s on a very busy Mac. `StoreBenchmark` measures it.
  A writer in another process waits for the lock, even when a step takes
  longer than SQLite's own busy timeout.
- SQLite needs a temporary file to rewrite a large store. It goes in the user's
  temporary folder and holds only what stays. `TemporaryFiles` names it by its
  real path, because the writing connection refuses symbolic links, also for
  temporary files. Rewriting takes up to twice the store's size in free space.
- Reading a short time range takes time in proportion to what is in it, not to the
  history before it, with or without a filter by source, kind or project.
- Searches have a connection of their own, and so do all other reads. Neither
  waits for the other or for an ingest, and both wait for Forget only while it
  swaps in the rewritten file.
- Forget rewrites the whole file, about 10 s in a store of 500,000 records. Call it,
  like ingest, off the main thread.
- Forgotten records do not come back when the source is read again. The store
  keeps their ids, which are hashes, to ensure that.

## What has been read

`ActivityStore.coverage()` says by source what the last pass left: files with
something still to read and when the newest of them changed, and files that could
not be read with the time they span. `mayMiss(_:)` says whether activity from a
time can be missing. The companion marks its days and words its notes by it
(`SessionCoverage`).

- **No row means not known yet**, never "all read". A store that was just
  upgraded has none. A source with no files at all gets one that says nothing is left.
- **Only `ingestSessions` writes it**, through `CoverageLedger`, in the transaction that
  saves the group's cursors. So a kill anywhere leaves it as the cursors are. The first
  group speaks of every source in the pass, also of those it took nothing from. A
  pass that moved no cursor and came to the same result writes nothing.
- **Whatever else moves a source's cursors removes its row** in the same transaction:
  `ingest(from:)` and `resetCursors`. Keep to that in new code.
- **A Forget leaves the row alone.** It says nothing of what was forgotten, and afterwards
  there is nothing to read that was not read before. While the next pass reads those files
  again it counts them as left.
- **Left**: every listed file, until the pass has looked at it, unless its cursor shows
  that it was read to its end and not written to since (`SessionAdapter.fileFormats`). One
  whose last line has no end counts until the pass has looked at it, and not after.
- **Unreadable**: what the pass reports in `failedInputs`, also a file that would not
  hold still. It is not counted as left, so one such file marks only the days from
  when it was made to its last change. A folder that cannot be listed has no last
  day, because what is in it can change without it. A deleted file is neither.
- A source that could not be listed keeps its row. One that stalled halfway has the rest
  of its files as left.
- It holds for the moment the files were listed. What is written after that is for the
  next pass.
- If two passes overlap, the later writer claims no more than the other did. The
  next pass settles it.
- Days go by the files' own dates. A file copied with its old content under a new
  creation date can hold older activity than is marked.

## The window's turn and the background reader

The reader writes unless the window has a turn. The window's side of it is `WindowTurn` in the
companion: it hides, asks the owner and has every Forget and correction made in a turn.

- **`StoreWindow`** is the one window on a store, for as long as it lives. It holds
  `activity.window`. Call `settle()` before opening anything for display: it
  removes a mark that asks nothing and says what else is there.
- **`turn(_:confirmedMs:_:)`** puts the mark down, opens a store whose commits are
  flushed to the disk, waits for the writer gate, writes down that a Forget has
  started, runs the work and removes the mark, in that order. The mark comes first
  because it is what keeps the wait to the reader's step in flight.
- **What `settle()` says, and what to do:**
  - `forget(change)`: the owner confirmed it and it had started. Show nothing recorded
    and finish it with `turn(finishing: change)`, without asking.
  - `pending(change)`: the owner confirmed it, and the window went while cancelling
    was still possible. Nothing was removed. Show nothing recorded and ask. To finish it,
    `resume(change)` and then `turn(finishing: change)`. To give it up, `askToDiscard()`,
    the second question, and `discard(_:)`. Never answer for the owner. If that could not
    be saved, `resume` refuses: the answer stands, and `settle()` tries again.
  - `unfinishable`: show nothing recorded and offer only to discard it.
  - A started Forget whose capture folder is gone or is another one cannot be finished.
    `askToDiscard(ifGone:)` allows the same two questions for it, and looks at the folder again
    before the mark goes. Only the mark goes: the capture clean-up that is due stays.
  - A resumed Forget keeps its id, scope, capture folder and confirmation time.
    `turn(finishing:)` refuses one that is pending.
- The turn holds the gate through a count of its own in `WriterGate`, not through a
  thread, so the work may suspend and change threads. Each write still goes through
  `locked`. The work must not open a store, ask for colours or wait for
  anything that does. A debug build stops there.
- The wait asks for the gate every 10 ms and blocks no thread. Meanwhile the turn has
  a kernel lock on its mark, and `WriterGate` looks at that before every step, in any process.
  So each writer ends the step it has set out on and begins no other. Cancelling the
  task ends it: the mark goes and nothing was changed. Once a Forget has started, or
  any other work has begun, it is carried through and does not see the cancellation.
- **The mark** is the file `owner-change`: format, phase, kind, a random id, when the
  owner confirmed, and for a Forget what to forget. Never anything recorded. It is written
  under a hidden name, flushed, renamed, and the folder is flushed. If only that
  last flush fails it counts as a mark. The turn then flushes again before
  the work, and gives up if it cannot.
- **The phase** is one digit, changed in place through the open file and flushed, so it is
  never half written and does not need a folder that can be written to. *Pending* is how the
  mark is put down. *Started* is saved before the work. If that fails the work does
  not begin, the turn throws `notStarted`, and `settle()` says `pending` in this window. The
  next one may find it started, so say at once that the result is uncertain. *Void* is saved
  before the mark of a cancelled, refused or discarded Forget is removed, and for a
  finished one if its mark will not go.
- **Look at `leftover` after every turn.** A turn whose mark would not go still
  returns what its work returned. `mark` means that the reader stands aside until
  `settle()` gets rid of it. `notWithdrawn` means that a cancelled or refused Forget could
  not be saved as such. The turn then throws the same, never `CancellationError`. Warn
  before closing: the next window asks about that Forget again. It removes nothing by itself.
- If the work of a Forget throws, its mark stays, and `turn(finishing:)` has to run
  the rest. Return normally when nothing is left to do.
- Only what is written through the store the work is given has reached the disk when the mark
  goes. Work that writes elsewhere, as to the capture store, has to flush that itself
  before it returns.
- **Finishing one that was cut off** is `IngestCoordinator.finishInterruptedForget` in the
  companion. It takes only what matches and begins before the moment the owner
  confirmed (`forget(_:before:)`), stored or not yet read, however often it is
  repeated. If the read after the removal brings more from before that moment, as from a
  source that could not be listed at first, that is removed too, and after three rounds the
  finish throws and the mark stays. An unbroken Forget takes what matches when it first
  removes; any further round of it is bounded by the confirmation like a late one, in the
  capture store too. A clock behind that moment removes nothing. `captureFolder` in the mark must
  be `CaptureSettings.captureIdentity()`; without it no capture folder is touched.
  It relies on this rule: a Forget that `settle()` calls `forget` was confirmed, never
  withdrawn, and had started, or the owner has been asked again and said to finish
  it. `StoreWindow` keeps that rule. For a pending one the finish throws `waitsForAnswer`
  and removes nothing. Only `WindowTurn` calls it.
- A mark with an unknown format, kind or field, or one that cannot be read, is a
  Forget that this build cannot finish. The window looks again for a second before it says so,
  because a read can fail for a moment. The reader looks twice. Show nothing recorded. It goes
  only through `askToDiscard()` and then, on the owner's second yes, `discard(_:)`.
  So raise `OwnerChange.format` with every change to the mark. It is 2. No build that was
  given to anyone wrote format 1, so it counts as unknown.
- Only `StoreWindow.swift` can write or remove a mark. A test checks that.
- **The reader** opens with `ActivityStore(forReader:)` and calls `beginPass()` before it
  reads anything. `locked` then looks at the mark before it waits and again
  inside the gate, and compares SQLite's count of commits by others. A mark or a
  foreign commit ends the pass: that step and every later one throw `turnTaken`
  until the next `beginPass()`. Pass that error up, never retry on it. While
  `mustStandAside` is true a new pass is refused too. A newer schema is
  `newerSchema`, for which the reader stands by. Another process that empties the log
  also moves the count, which costs a pass and nothing else.
- A mark of the harmless kind, or a void one, counts as absent while no window holds
  `activity.window`. The reader leaves the file where it is.

## Limits of Forget

- It covers what has been ingested. Ingest first to include the newest activity.
- By project, it covers only records already attributed to that project.
  Forget by source, time or project removes an automatic project's name and
  folder once no record or assignment refers to it. Projects the owner saved
  or assigned by hand stay in the list.
- Forget removes observations of the forgotten folders and projects with no
  surviving records. Unrelated decisions and ordinary capture retention
  leave other projects' evidence intact.
  The resolver stores worktree registrations and parents as fingerprints.
  It records physical paths by fingerprint when it sees an alias, so Forget
  still works after the alias disappears. Once the last reference is gone,
  the resolver uses the inode and creation time of Git's registration
  directory to ignore that registration on refresh without keeping a hash
  of the forgotten path. New activity in the live worktree or a live
  subfolder restores its registration for descendant and sibling guesses.
  Replaying forgotten records does not restore it.
- Forget deletes the cursors of the files its records came from. From the
  source's other cursors it takes the session's folder and branch, the hash of
  what was read and the file's path, since those files may have copies. They are
  then known by device and inode, with how far the file was read, its size and
  its times. Such a file is read from the start the next time it changes. As long
  as it holds forgotten lines its cursor keeps no more than that, so it is read
  whole at every change. Records that were not forgotten still name their file.
- Text that is replaced, not forgotten, leaves search at once but stays in the
  store's file until the next Forget, or until a source deletes something. That
  happens when a line is rewritten under the same id, and when an adapter learns
  to leave out more and files are read again. So after a fix to a filter, delete
  a development store and read the sources again instead of keeping it.
- It does not touch the source's own files.
- It cannot reach copies outside the store, such as file system snapshots.

## The schema and its versions

The first writing open upgrades a version 1 store to version 2. Close older
copies of Rúnir first. An idle or stopped copy still holds the store open.
If one is found, nothing changes. Once the upgrade commits, an older build
cannot use this store again. Forgotten ids, project corrections and cursors
carry over. A development snapshot refuses version 1.

The opening lock keeps older builds from starting while the upgrade checks
for existing connections. Before opening SQLite, check this process's open
stores and ask the kernel about the shared lock on byte 128 of the log index.
Only then can the upgrade finish making any missing lock files. Under the
writer lock it commits the schema and version together, then merges the log
before releasing the opening lock. If killed, the next open resumes from
the files present, including a version change still only in the log.

Version 2 adds only `coverage`, one row per source, empty after the upgrade.
`files_left` and `newest_unread_change_ms` describe files with unread bytes.
`unreadable_files`, `first_unreadable_creation_ms` and
`last_unreadable_change_ms` describe the files that could not be read.
Times are milliseconds since 1970. They are null when the count is zero, and
with a count they mean "not known". There is no path, recorded text or time
of a pass. See [What has been read](#what-has-been-read).

If opening reports a store written by a development build, remove
`activity.sqlite` together with its `-wal` and `-shm` files and read the sources
again. The sources are the originals. The one thing that goes with the old store
is its list of what was forgotten, so forget again what should stay away.

Never edit an existing step. Append the next one to `StoreSchema.migrations`.
The permanent `application_id` is `0x526EE7F7`. The schema tests pin the
original baseline's full SHA-256 digest.
