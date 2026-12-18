#ifndef BUNDLED_SQLITE_H
#define BUNDLED_SQLITE_H

#include "sqlite3.h"

/// Call it on every connection to a store, right after opening it. The last connection to close then empties the
/// log and keeps the file and its index, as with the library of macOS. SQLite itself deletes both, so they
/// would come and go under a reader in another process.
int bundled_sqlite_keep_log(sqlite3 *db);

/// The same for a connection that only reads. It does not even shorten the log when it closes: what is in a log
/// that SQLite cannot follow would be lost, and the next read would answer from before it.
int bundled_sqlite_leave_log(sqlite3 *db);

/// Disable the last connection's automatic checkpoint before it runs any SQL.
int bundled_sqlite_no_checkpoint_on_close(sqlite3 *db);

/// Prints the version, the source id and every compile option of the SQLite this program runs on, as
/// `BUILD.txt` records them. `scripts/check-sqlite.sh` compares the two.
void bundled_sqlite_print(void);

#endif
