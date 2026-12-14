// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT
#include <sqlite3.h>
#include <stdlib.h>
#include <errno.h>

static inline int trove_delivery_current_errno(void) {
    return errno;
}

// These wrappers call the host SQLite library, even when another module imports extension dispatch macros.
#pragma push_macro("sqlite3_bind_text")
#pragma push_macro("sqlite3_bind_blob")
#undef sqlite3_bind_text
#undef sqlite3_bind_blob

// SQLite copies the binding before Swift's temporary buffer leaves its scope.
static inline int trove_delivery_bind_text(sqlite3_stmt *statement, int index, const char *value, int length) {
    return sqlite3_bind_text(statement, index, value, length, SQLITE_TRANSIENT);
}
static inline int trove_delivery_bind_blob(sqlite3_stmt *statement, int index, const void *value, int length) {
    return sqlite3_bind_blob(statement, index, value, length, SQLITE_TRANSIENT);
}

#pragma pop_macro("sqlite3_bind_blob")
#pragma pop_macro("sqlite3_bind_text")

// Only used on a newly opened handle, before its pager has read the database. Take the
// first shared lock on a writable descriptor so Darwin can later reserve the writer
// lock while the checked read-only connection still holds its snapshot.
static inline int trove_delivery_inspection_lock(sqlite3 *db, int acquire) {
    sqlite3_file *file = NULL;
    int rc = sqlite3_file_control(db, "main", SQLITE_FCNTL_FILE_POINTER, &file);
    if (rc != SQLITE_OK) return rc;
    if (file == NULL || file->pMethods == NULL) return SQLITE_IOERR;
    if (!acquire) return file->pMethods->xUnlock(file, SQLITE_LOCK_NONE);
    rc = file->pMethods->xLock(file, SQLITE_LOCK_SHARED);
    if (rc != SQLITE_OK) return rc;
    // SQLite header bytes 18 and 19 are the write/read format versions. A WAL
    // reader can create -wal and -shm even on a read-only connection.
    unsigned char format[2];
    rc = file->pMethods->xRead(file, format, sizeof(format), 18);
    if (rc == SQLITE_OK && format[0] == 1 && format[1] == 1) return SQLITE_OK;
    int unlocked = file->pMethods->xUnlock(file, SQLITE_LOCK_NONE);
    if (unlocked != SQLITE_OK) return unlocked;
    return rc == SQLITE_OK ? SQLITE_FORMAT : rc;
}

static inline void trove_delivery_current_journal(sqlite3_context *context, int argc, sqlite3_value **argv) {
    sqlite3_result_int(context, 1);
}

static inline int trove_delivery_register_current_journal(sqlite3 *db) {
    return sqlite3_create_function_v2(db, "trove_current_journal", 0,
        SQLITE_UTF8 | SQLITE_DETERMINISTIC | SQLITE_INNOCUOUS, NULL, trove_delivery_current_journal, NULL, NULL, NULL);
}
