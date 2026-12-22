# RunirCaptureSource

`CaptureSourceAdapter` reads the capture agent's folder (`minni.sqlite`,
`config.json`, `perf.log`) and gives activity records with the source `capture`.
It is a target of its own so that `RunirSources` does not depend on the capture
agent's code (`MinniCore`).

## Events

| Row | Kind | `detail` |
| --- | --- | --- |
| `ax` | `screen-text` | `Accessibility text` |
| `ocr` | `screen-text` | `Screen text` |
| `browser` (imports only) | `screen-text` | `Browser` |
| `clipboard` | `clipboard` | `Clipboard` |
| `audio` (imports only) | `audio` | `Audio` |

- The reference is the event's id if that is plain: ASCII letters, digits, `-`,
  `_` and `.`, as the agent's own are. An import may use any text. Other ids are
  percent-encoded after `event:`. `original` has the id as it is.
- A delta row ends in `, new lines only`. Its text is just the lines that were
  new since its key frame, so a line that stayed on screen is found once, in the
  key frame, and not again in every delta.
- An event from the historical import ends in `, imported`.
- `withholding` has the flags for which the agent keeps an event from readers
  outside this Mac: `local-only`, `audio` and `contains-excluded-source`. An
  event need not be audio to have them. The agent also masks other people's
  contact details for such readers; here they are as stored.

## What the agent does when it is asked

Agents read the capture store through the capture agent, which changes what it
gives them. This adapter reads the rows, so it has to do the same or say why not.

| The agent, for a reader | Here |
| --- | --- |
| Masks credentials once more, as a row can be older than a mask rule | Done for text, title, address, app name and bundle id |
| Masks them in ids too | An event whose id is a secret is refused and counted as failed: with another id it could not be found again |
| Masks other people's contact details, for readers outside this Mac | Not done: the activity store is for this Mac only |
| Withholds events marked local-only, for readers outside this Mac | Kept as `withholding`, for whoever lets such a reader in |
| Gives some readers summaries only | Summaries and imported conversations are not read at all |
| Cuts long texts, and logs each reader | Not done: the text is kept whole, and nothing is written to the agent's log |

If the agent learns a new mask, events already stored here keep the old one until
the activity store is made again.

## The permission gate

The agent's gate decides when it captures. This adapter asks the same gate again
about each event it reads, under the settings of that moment. That is a second
line of defence, not a repeat of the first decision: the agent saw more than it
stored.

| Rule | Asked again about a stored event? |
| --- | --- |
| App denied, or no decision yet | Yes, by bundle id. Imports from an app with no decision are let in, as the agent's gate does for imports. |
| Always-blocked apps, apps excluded by name or bundle id | Yes |
| Blocked site | Only the page's main address. Not other sites shown inside the page. |
| Private window | Only by its title, as the agent does |
| Protected folder | Only if the address is a `file:` one or contains one. A document's path is not stored. |
| Page whose address could not be read | Only for Safari-like browsers and apps listed as web-capable in the settings. What the agent found out from the app itself is not stored. |
| App showing pages of its own address scheme | Captured: refused, because nothing stored says that the app may, except for the few pages the gate itself knows by app and address. Imported: checked as a site, as the importer does. |
| Secure fields, concealed clipboard, incomplete window data, strict OCR, trust in top-level web areas | No. Nothing about them is stored. |
| An import's second and later addresses | No. Only the first is stored. |
| An import without a bundle id from an app denied by bundle id | No |

**Tightening a rule removes nothing.** New capture stops, and what is already in
the activity store stays until the owner uses Forget, as in the capture agent.
An event that had not been read yet is left out if the table says the rule can
be asked. If a rule is loosened, events that it kept out are added. Only the
events of the apps concerned are read again: for a decision about one app, that
app's; for a blocked site or protected folder, everyone's.

So events captured in most apps that show their own pages (`vscode-file:` and
the like) are left out, although the agent captured them. The known exceptions
are the bundled pages of ChatGPT and T3 Code. To let the others in, the agent
would have to store what it found out about the app.

## Minutes

References start with `minute-log:`. `detail` is a `MinuteLabel`. `Awake and
unlocked` is `presence`; the others are `gap`.

| Label | What the log shows |
| --- | --- |
| `Awake and unlocked` | At least one look got past the check for a locked, sleeping or paused Mac. |
| `Locked, asleep or paused` | That check stopped every look. The log has one word for these. |
| `Excluded from capture` | Every look that got further found an excluded app, site, window or folder. |
| `Capture off: …` | Every look that got further found no Accessibility permission, unreadable settings, or both. |
| `Unknown` | There is a line, but it settles none of the above. |
| `Log missing` | No lines for a while. The agent may have quit, the Mac may have slept, writing may have failed or the clock may have been moved. |

- A line counts what happened since the line before it, at least a minute. Its
  record is a moment, the start of the minute it names, which always lies in that
  time. The label is about the looks that settled something in that time, not
  about that very instant. Take it to stand for about a minute.
- Lines are slightly over a minute apart. Now and then a minute has none, and
  that is not reported. `Log missing` is a stretch of at least two, from the
  first minute without a line to the next line.
- Two lines in one minute are taken together.
- If the clock goes back, the minutes after that are kept apart from the same
  minutes before it. Each `Log missing` that reaches past the new time becomes an
  `Unknown` moment, since only the clock may have made it. The last thousand in
  each log file are looked at.
- The log does not say whether anyone was at the Mac: it has no idle time.
- A stretch without lines exactly where the log was rotated is not reported.
- Lines from before the agent counted outcomes give no record.

## Deletions

An event is removed here at the next ingest, before anything is read, when

- it is gone from the capture store, by Forget or by the agent's 30-day expiry.
  The store does not say which it was. Or
- its id now belongs to another event, as after clearing the store and importing
  again. `sourceRevision` tells them apart. The old text goes even if the new
  event is refused; the new one is then read like any other.

One pass over all events sees one capture store: no snapshot can be restored
until it is over and the events are removed, and if the database is replaced in
some other way the pass is given up. If any part of it fails nothing is removed,
and `deletionCheckFailed` is set.

Two ingests may overlap. One that had read an event just before it was forgotten
can still save it after the other has looked. The next ingest removes it. So
after a Forget, wait for an ingest that was running, and then run one more,
before telling the owner that it is gone here too.

Minutes stay, because Forget in the capture agent does not touch its log.

## Reading safely

- The store is opened only through `ReadOnlyStore`, which says what it
  guarantees. It refuses a write-ahead log that is cut short or damaged, where
  SQLite would quietly show an earlier state. Settings come from
  `DataDirectory.readConfig`.
- `LogIndex` is stricter in one case. If the log has no usable index, as after a
  power cut, `ReadOnlyStore` goes by the log alone and cannot see that whole
  saves are missing from its end. Then nothing is read or removed here until the
  agent has opened the store. Damage to the database file itself is not looked
  for.
- Nothing here waits for a named pipe in place of a file.
- Every batch checks that the database and the rules about its app are the ones
  that were listed. If not, the app is listed again and retried for about a
  second, and then left for the next ingest.
- `IngestReport.refusals` says why inputs failed. What holds for the whole store
  is found out once, not app by app. Whoever schedules ingests should show it,
  and wait longer each time it repeats: until the cause is gone, what is stored
  is out of date and forgotten events may still be in it.
- Cursors hold row numbers and hashes, never ids, because they outlive both
  refused and forgotten events. `original` does hold the id. An app's input is
  named by a hash of its bundle id, and its cursor goes at the next ingest after
  the app's last event is gone from the capture store. An ingest with nothing new
  writes nothing.
- **Do not ingest in a process that keeps a writable `EventStore` open on the
  same folder.** The ingest waits three seconds for it to close and then throws.
  If one is opened later, during the ingest, the events are left for next time.
  A Forget whose rows are gone, and that only clears the disk, lets the ingest in.
  A writable store opened by other code than `EventStore`, or a reader that does
  not use `ReadOnlyStore`, is not noticed, and then reading can write to `-shm`.
- A pass over the deletions looks up every event, also when nothing is new. A
  single event's text is read whole, whatever its size. An ingest can take
  minutes, and a removal rewrites the activity store's file. Keep it off the
  main thread.

`CaptureBenchmark` measures it.

An activity store written by a development build from before the store's first
release must be deleted and read again from the sources. Nothing is carried over
from it.
