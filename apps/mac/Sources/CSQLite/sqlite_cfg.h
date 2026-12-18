// How the bundled SQLite is built. `sqlite3.c` includes this file because the package defines
// `_HAVE_SQLITE_CONFIG_H`. README.md says why each option is as it is, next to what macOS uses.
// After a change, run `scripts/check-sqlite.sh --record` and the whole test suite.

// What this package needs.
#define SQLITE_ENABLE_FTS5 1
#define SQLITE_ENABLE_DBPAGE_VTAB 1
#define SQLITE_ENABLE_DBSTAT_VTAB 1
#define SQLITE_ENABLE_OFFSET_SQL_FUNC 1
#define SQLITE_ENABLE_SNAPSHOT 1
#define SQLITE_SECURE_DELETE 1

// How safely and when it writes to the disk: as on macOS.
#define SQLITE_DEFAULT_SYNCHRONOUS 2
#define SQLITE_DEFAULT_WAL_SYNCHRONOUS 1
#define SQLITE_DEFAULT_CKPTFULLFSYNC 1
#define SQLITE_DEFAULT_JOURNAL_SIZE_LIMIT 32768

// Limits and memory: as on macOS.
#define SQLITE_DEFAULT_CACHE_SIZE 2000
#define SQLITE_DEFAULT_MEMSTATUS 0
#define SQLITE_STMTJRNL_SPILL 131072
#define SQLITE_MAX_VARIABLE_NUMBER 500000

// Misuse by the caller is an error code, not a crash. No code is loaded at run time.
#define SQLITE_ENABLE_API_ARMOR 1
#define SQLITE_OMIT_LOAD_EXTENSION 1
#define SQLITE_THREADSAFE 1

// What macOS has.
#define HAVE_USLEEP 1
#define HAVE_LOCALTIME_R 1
#define HAVE_GMTIME_R 1
#define HAVE_ISNAN 1
