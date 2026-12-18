# RunirReaderLink

The window and menu can watch the reader before SQLite opens. They need the
private, empty `activity.reader` that store preparation makes. Nothing here
creates the lock, opens a database or writes a file. Run all file, lock and
notification work off the main thread.

## Publishing

- Make a `ReaderLink(directory:)` for the activity folder. The login job alone
  keeps an `answerLoginPings(programMark:)` subscription, including while it
  waits for the role. Use the first four bytes of the program's SHA-256 as
  a big-endian integer. This short mark does not replace the installation
  fingerprint.
- Call `waitForRole(startedBy:)` on a dedicated thread. Keep its `ReaderRole`
  for the whole tenure. Its first phase is starting. Only the work loop
  calls `publish(_:flags:)`, between steps and in response to a ping when
  idle. Pass every outstanding fault on each publication, including a
  failed open. Use `onPing(queue:_:)` to wake that loop. Keep the subscription
  and avoid retaining the role in a callback past shutdown.
- The two Darwin notification states and the ping name share the prefix
  `user.uid.<uid>.com.styrir.runir.reader.<device>.<inode>`. A post can
  disappear. The state can outlive its publisher. Neither proves liveness.

## Observing

Keep one `ReaderMonitor(directory:onStatus:)` per asker. Call `sample()` every
two seconds while watching. A status post can prompt `sample(ping: false)`
and a check for store changes. Never ping in response to a post. A changed
instance needs another ping. After a look that failed go on judging the last
observation, which ages. The monitor starts the wait again only for another role
file, or if nobody asked for ten seconds.

- For the window, pass the latest observation and current monotonic time to
  `ReaderHealth.judge`. Recompute on changes and at expiry even if no post
  arrives. Supply the window's starts in the last five minutes, newest record
  time, mark and coverage across all sources. Unknown coverage means nil
  files left. An uncertain mark counts as present.
- Files that cannot be read do not keep the reader from being up to date. The judge
  then says `upToDateExcept` with their number, and the coverage which days they
  can hold. Always show the number.
- The judge says `checking` for as long as a mark is there. If the window knows that
  its change is over and only the mark will not go, it says `unfinishedChange` instead.
- `checksNotAllowed` is the owner's choice and no fault, so `judge` passes over
  it. Show from the status itself that projects are not looked for.
- For registration, compare `loginAnswered` with the start of this verification
  and check `login?.programMark`. A login answer says nothing about writing.
  An answer is dated from the ping, so a late observation cannot refresh it.
