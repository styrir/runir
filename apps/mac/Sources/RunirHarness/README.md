# RunirHarness

One suite that every activity source has to pass, on small folders of invented
files. No app links it. It uses the public API of `RunirSources`, and reads a
store's files with plain SQLite.

- `swift test --filter SourceAcceptanceTests`: the suite, on every source.
- `swift test --filter HarnessTests`: the suite itself. A healthy adapter passes
  each check, and for each check there is a broken one that fails it.
- `swift run runir-harness accept <source>/<era>/<scenario>`: writes that one
  `expected.json` and prints what changed. Nothing else writes one.

## Adding a source

1. One line in `allSubjects` (`Subject.swift`).
2. `Corpora/<source>/source.json` with the name and the eras. An era is a span
   of versions with one file layout, and has a folder of that name.
3. Scenarios: `<era>/<scenario>/scenario.json`, `input/` and, from `accept`,
   `expected.json`.

No test code. A check that cannot apply is listed under `exempt` with the
reason. Only `any-order`, `cut-anywhere` and `oversized-line` accept that.

## Scenarios

Files under `input/` are laid out as they are, with the markers filled in:

| Written | Means |
| --- | --- |
| `{{in:owner-prompt}}` | Search has to find it |
| `{{out:tool-result}}` | It must not be anywhere |
| `{{meta:branch}}` | It may be stored, but search must not find it |

Steps are `write` (with `stopInside`, a marker in the middle of which that file
ends for now), `append` of `"the rest"`, and `ingest`. `from` says which finding
or rule the scenario is about.

The file with the most `in` markers is the one that gets cut, changed and
swapped. It needs three of them, a line the source skips, a line under 1,000
bytes that gives a record, and a `meta` marker in whatever later lines depend on.

All of it is invented. A test refuses paths outside `/work`, hosts and mail
addresses outside `example.*`, ids that do not start with `00000000-`, long
encoded values, times outside March 2026, and this Mac's own names. It also
refuses files nobody uses.

## Known failures

Each entry in `known` names the failing `check`, the affected places in
`at`, the `finding`, the fixing `contract` (prefix `vk-` followed by digits)
and the final allowed day in `until` (YYYY-MM-DD).

The check still runs. `at` is what the problem's first line begins with. Any
other problem fails the suite, and so does an entry that no longer fails, or
whose last day has passed. To land a fix:

1. Run the suite. It names the entries that no longer fail. Remove them.
2. If `golden` fails, run `accept` and review the difference. `accept` refuses
   while any other check fails.

An excluded marker may be in an `expected.json` only while it is listed under
`excluded-nowhere`, so a reviewed file shows the leak until it is fixed.

`stays` lists places where a `meta` marker may remain after Forget, as
`{ "where": "table.column", "why": "…" }`. Other markers have no such list. A
session's folder and branch in its cursor are not a case for it: they have to go.

## The checks

| Check | Holds if |
| --- | --- |
| `golden` | Counts and records are the reviewed ones |
| `first-ingest` | A first ingest only inserts |
| `twice` | Reading again writes nothing: after the cursor, after a reset, by another instance |
| `any-order` | Files listed in reverse give the same records |
| `cut-anywhere` | A file cut at any byte, read, completed and read on gives what one reading gives |
| `stop-and-resume` | Stopped after each batch and carried on by new instances, reading ends in the same place |
| `rewritten` | After nine kinds of change, every record a fresh reading gives is stored, and equal |
| `swapped` | Something else at the path when it is opened: none of it is stored, nobody waits, the next ingest is right |
| `oversized-line` | A line over the limit counts as failed once, and its neighbours are kept |
| `untouched` | Bytes, size, mode, inode, times and attributes of the source stay, and no file is added |
| `excluded-nowhere` | No `out` marker anywhere after any step, and no `meta` marker in search |
| `included-found` | Search finds each `in` marker in the records that hold it |
| `forgotten-everywhere` | By source, time, project or a single moment: gone from search and all files, not back whatever is read again, nor the paths of the files it came from, the rest untouched |
| `twin-forgotten` | Inputs that differ only in markers leave the same store after Forget |
| `twin-excluded` | Inputs that differ only in `out` markers give the same records and index |

Markers are looked for in search, every field of every record, every table the
database lists, the bytes of every file in the store's folder, and their names:
either half, in any letter case, UTF-16, hex, base64 or backwards. Hashes are
left to the twin checks.

## What it does not see

- A file opened for writing and left alone, or memory used by a long line. Both
  need a child process.
- Anything that differs between two runs on the same text. The twin checks set
  it aside word by word, in any order, and say so in their trace. A hash salted
  afresh each time is such a thing.
- Whether a rule is right. It only sees whether it is kept.
