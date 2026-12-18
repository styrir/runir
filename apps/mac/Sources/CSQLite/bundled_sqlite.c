#include "include/bundled_sqlite.h"
#include <stdio.h>
#include <string.h>

int bundled_sqlite_keep_log(sqlite3 *db) {
    int on = 1;
    return sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &on);
}

int bundled_sqlite_leave_log(sqlite3 *db) {
    int code = bundled_sqlite_keep_log(db);
    return code != SQLITE_OK ? code : sqlite3_exec(db, "PRAGMA journal_size_limit=-1", 0, 0, 0);
}

int bundled_sqlite_no_checkpoint_on_close(sqlite3 *db) {
    return sqlite3_db_config(db, SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, 1, (int *)0);
}

void bundled_sqlite_print(void) {
    printf("sqlite %s\nsource %s\n", sqlite3_libversion(), sqlite3_sourceid());
    const char *option;
    for (int i = 0; (option = sqlite3_compileoption_get(i)) != 0; i++) {
        // The compiler changes with the tools on the Mac that builds.
        if (strncmp(option, "COMPILER=", 9) != 0) printf("option %s\n", option);
    }
    fflush(stdout);
}
