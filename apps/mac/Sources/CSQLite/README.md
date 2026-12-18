# The bundled SQLite

Every target of this package uses this copy, through `import CSQLite`. Nothing links or imports the
copy that macOS has. Reasons: Forget needs the raw-page table `sqlite_dbpage`, which the system library
lacks, and it has to be tested on the version that runs, while macOS has another version in each release.

| | |
|---|---|
| Version | 3.55.0 |
| Source | `https://www.sqlite.org/2026/sqlite-amalgamation-3550000.zip` |
| SHA3-256 of the bundle, as published on sqlite.org/download.html | `d1ae05ff834bde94ce8d795034d3727ea12fae09711b96703539ba580b824214` |
| SHA-256 of `sqlite3.c` | `d16663a4682aed21b2e595c68d94758b94c1efba655636093cf18f12b4c1df5a` |
| SHA-256 of `include/sqlite3.h` | `40f64c4288bb9ec835d5f8926bfcbb610e715af625d4041a4d82beaaa3945ed6` |

Both files are unchanged. The bundle's shell and extension header are left out.

## Licence

SQLite is in the public domain. Its authors write in place of a legal notice: "The author disclaims
copyright to this source code. In place of a legal notice, here is a blessing: May you do good and not
evil. May you find forgiveness for yourself and forgive others. May you share freely, never taking more
than you give." See <https://www.sqlite.org/copyright.html>.

## How it is built

`sqlite_cfg.h` holds the options. `BUILD.txt` is what the built library says about itself. The tests and
`scripts/check-sqlite.sh` compare the two, and the script also refuses a program that links another SQLite.

Where the copy in macOS 27.2 (3.54.0) differs, or could have:

| Option | macOS | Here | Why |
|---|---|---|---|
| Deleted content (`SECURE_DELETE`) | FAST | ON | FAST leaves whole rows in free pages. Every connection gets ON without asking. |
| Raw-page table (`ENABLE_DBPAGE_VTAB`) | no | yes | Forget clears unused bytes through it. |
| `sqlite_offset` (`ENABLE_OFFSET_SQL_FUNC`) | no | yes | Before Forget clears the end of a long row, it asks SQLite whether that row really is on the page it was found on. |
| FTS5, `dbstat`, snapshot calls | yes | yes | Search, a second opinion in tests, and the read-only open. |
| Sync mode (`DEFAULT_SYNCHRONOUS`, `DEFAULT_WAL_SYNCHRONOUS`) | FULL, and NORMAL with a write-ahead log | the same | A capture does not wait for the disk. Power loss can undo the last captures but not damage the store. |
| Checkpoint sync (`DEFAULT_CKPTFULLFSYNC`) | on | on | The log is emptied only after the disk itself has the pages. Forget reports done after such a checkpoint. |
| Log size limit (`DEFAULT_JOURNAL_SIZE_LIMIT`) | 32 KiB | the same | Without it, a log that was once large keeps its size and old content. |
| Log files after the last close | kept, emptied | deleted, unless asked | No option for it. `bundled_sqlite_keep_log` asks on each connection to a store, and `bundled_sqlite_leave_log` on one that only reads. |
| File locks | survive another open and close of the file in the process | are dropped by it | No option for it ([how to corrupt, 2.2](https://www.sqlite.org/howtocorrupt.html)). Nothing here opens a store's files beside SQLite. |
| Threads (`THREADSAFE`) | 2, one thread at a time per connection | 1, SQLite's default | A connection used from two threads waits instead of breaking. |
| Page cache (`DEFAULT_CACHE_SIZE`) | 2,000 pages | the same | SQLite's own default is a quarter of that. |
| Values in a statement (`MAX_VARIABLE_NUMBER`) | 500,000 | the same | So no statement that works today can fail. |
| Statement journals (`STMTJRNL_SPILL`) | in memory up to 128 KiB | the same | The capture store holds all its temporary data in memory instead (`temp_store`). |
| Misuse checks (`ENABLE_API_ARMOR`) | on | on | An error code and not a crash. |
| Loading extensions | left out | left out | No code is loaded at run time. |
| Temporary data (`TEMP_STORE`) | files, can be changed | the same | The activity store rewrites its whole file through one. The capture store's connections ask for memory. |
| File names as URIs (`USE_URI`) | on | off, SQLite's default | The code asks for it where it needs it. |
| Longest value (`MAX_LENGTH`) | 2 GiB | 1 GB, SQLite's default | Nothing comes near it. |
| Lock waits in the kernel (`ENABLE_SETLK_TIMEOUT`) | on | off | Not used. |
| FTS3, FTS4, R-tree, sessions, percentile, carray, mathematical functions, column metadata, `UPDATE … LIMIT`, statement statistics | on | off | Not used. |

## To update it

1. Download the source bundle and compare its SHA3-256 with the one on sqlite.org/download.html.
2. Replace both files and correct the table above.
3. Run `scripts/check-sqlite.sh --record`, read the change in `BUILD.txt`, and look for new options.
4. Run the whole test suite and the large Forget runs (see the package guide). The clearing depends on
   how SQLite lays out its pages.
