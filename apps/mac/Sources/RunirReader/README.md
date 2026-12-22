# RunirReader

The life of the two programs that read sessions into the activity store.

| Program | Started by | Folder |
| --- | --- | --- |
| `runir-reader --login` | macOS, once registered | The owner's |
| `runir-reader --window` | A window, as its child | The owner's |
| `runir-reader-testrun [--login \| --window] --test-run <folder>` | Tests, scripts and test-run windows | A test run's |

The second also takes `--minute <milliseconds>`, which makes the whole schedule
shorter, and `--deaf`, which loses every file event. Both take `--build-smoke`, which
prints the SQLite build and opens nothing. Never start `runir-reader` any other way in a
test or a script. Only the capture agent's switch registers it with macOS ([its guide](../MinniApp/AGENTS.md)).
This target and `runir-reader` must not depend on capture or test-run code.

## The schedule

Every pass is a whole one: `beginPass()` and then `ingestSessions` over all four
sources in one call. What was heard only says that one is due.

| A pass begins | When |
| --- | --- |
| At the start, and when the window's mark has gone | At once |
| After a change to a session file or to the store's folder | About 2 s later |
| At a ping after a minute without one | At once |
| After a pass that failed or left a flag | A minute later |
| Otherwise | 15 minutes after the last one began |

- Passes begin at least 15 s apart, but for the first row. So a new line is in the store
  within about 20 s. In between, the word stays `current`.
- `ReaderSchedule` goes by a clock that runs on while the Mac sleeps. What came due during a
  sleep runs right after it. A shorter sleep does not cause a pass by itself.
- macOS reports a change to a file in a folder only once its tool closes the file, and Codex
  keeps its file open. `OpenSessions` therefore listens to the 32 files changed last, if that
  was within a day. An older file that is taken up again is not heard of. While a window
  pings, the reader therefore compares the dates of all files every ten seconds, without
  opening any. With no window such a file waits for the next pass.
- Two files are read at once, at utility priority. While a window pings it is four, at a
  higher one. That is settled when a pass begins.
- Before each pass the reader looks whether its program file is still the one it started
  from. If not it ends with status 1, so that macOS starts the new one.

## Projects and session folders

A reader that macOS starts has nobody in front of it who asked for anything. So `--login`
goes nowhere that macOS may ask the owner about, unless the owner allowed it.

- After a pass that left activity without a project, the reader runs the project resolver,
  which looks at the folders that the sessions were in and starts Git. At most once a
  minute: one that is held back runs by itself when the minute is over. It says `longStep`
  meanwhile and `current` only afterwards.
- `--login` does that only while `background-checks-allowed` is beside the store
  (`BackgroundChecks`). The owner makes that file in the window's Settings. The
  reader hears of it at once and looks at projects after its next pass. Without it every
  word carries `checksNotAllowed`, which is no fault and causes no earlier pass.
- `--login` reads a tool's sessions only in their usual folder, with no link on the way
  from the home folder and no `PI_CODING_AGENT_DIR` that leads elsewhere. It looks before
  each pass, and every file is then listed, opened and looked at through `PathBelow`, which
  refuses a link that came later. Ordinary calls on a path, `lstat` included, follow links in
  the middle of it, and a `URL` that is put together without `isDirectory` or asked for a
  part of itself looks at the disk too. Use neither on a session path here. Otherwise it leaves that tool out and says `sourceStalled`, so a pass
  follows every minute. A tool that is not installed is no reason for that.
- `--window` resolves as the window does, and follows links and the environment.

Test this from outside: `BackgroundChecksTests` runs the program in a sandbox that ends it
at its first look at a project folder or its first start of Git.

## What it says

- `current` only after a pass that covered every source, and never when a pass is
  overdue. A file that could not be read does not change that: the coverage has it, with
  the days it can hold. A source that could not be listed does (`sourceStalled`), because
  its coverage still says what it said before.
- `reading` is raised with every group that is saved, `longStep` before deleted text is
  cleared from the file. A pass that a commit by someone else ended stays `reading`.
- `standingAside` while the window's mark is down. It looks every second whether the mark
  has gone, without a word, because a window that died leaves it.
- While nothing is due it writes nothing and says nothing, except to a ping.

## Its life

- The main thread is parked. SIGTERM, SIGINT and the end of the parent come on the
  queue `ending`. The work is on one thread and in the pass it waits for. Only these two
  publish, never a timer. Use neither `DispatchQueue.main` nor the
  main actor here: the main queue no longer runs on the main thread.
- The reader waits for its role with no store open. Only where the lock files are
  missing does it open the store first, to make or upgrade it, and closes it again.
- `stop()` ends a reader without the role at once, and one with it within a
  second. The loop gets that second to finish its step and merge the log. A step or
  a wait that takes longer is cut off, which a store survives like a kill. It cancels a
  pass, which ends between two steps. Save nothing after the loop.
- `--window` and everything `runir-reader-testrun` starts as end with their parent.
  Start them directly, not through a program that exits.
- A store it cannot use does not end the reader. `state(after:)` says which phase and
  flags to publish. It looks again at each ping and once a minute.
- Some folders cannot be used at all, not even to say so: a lock file beside a store is
  missing, or the role file was replaced during the wait. A login reader then stays,
  silent, and looks again every minute, because macOS would start it again and again. Any
  other ends with status 1, so that its window notices.
- While an older window has a store without lock files open, the reader stands by
  without a word, because the words are named after the role file. It looks
  again every 5 seconds.

Run `swift test --disable-sandbox --filter 'ReaderProgram|ReaderLoop|BackgroundChecks'` in a debug build. A
release build does not notice a write outside the writer gate.
