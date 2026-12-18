// Plays a program on the SQLite of macOS, such as an agent built before this package had its own copy: runs the
// SQL it reads, with that library's default settings. It loads the library itself and links none, so the check
// for linked libraries holds for it too. Takes the arguments and answers of `/usr/bin/sqlite3 -batch -bail`.
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef int (*open_call)(const char *, void **);
typedef int (*exec_call)(void *, const char *, int (*)(void *, int, char **, char **), void *, char **);
typedef int (*complete_call)(const char *);
typedef int (*timeout_call)(void *, int);

static int row(void *unused, int count, char **values, char **names) {
    for (int i = 0; i < count; i++) printf("%s%s", i ? "|" : "", values[i] ? values[i] : "");
    printf("\n");
    return 0;
}

int main(int count, char **arguments) {
    void *library = dlopen("/usr/lib/libsqlite3.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!library || count < 2) return 2;
    open_call open_database = (open_call)dlsym(library, "sqlite3_open");
    exec_call execute = (exec_call)dlsym(library, "sqlite3_exec");
    complete_call is_complete = (complete_call)dlsym(library, "sqlite3_complete");
    timeout_call wait_for = (timeout_call)dlsym(library, "sqlite3_busy_timeout");
    void *database = 0;
    if (!open_database || !execute || !is_complete || !wait_for || open_database(arguments[count - 1], &database) != 0) return 2;
    wait_for(database, 15000);
    size_t used = 0, size = 1 << 20;
    char *sql = malloc(size), *line = 0;
    size_t room = 0;
    ssize_t length;
    sql[0] = 0;
    while ((length = getline(&line, &room, stdin)) > 0) {
        while (used + (size_t)length + 1 > size) sql = realloc(sql, size *= 2);
        memcpy(sql + used, line, (size_t)length + 1);
        used += (size_t)length;
        if (!is_complete(sql)) continue;
        char *problem = 0;
        if (execute(database, sql, row, 0, &problem) != 0) { fprintf(stderr, "%s\n", problem ? problem : "error"); return 1; }
        fflush(stdout);
        used = 0;
        sql[0] = 0;
    }
    return 0;
}
