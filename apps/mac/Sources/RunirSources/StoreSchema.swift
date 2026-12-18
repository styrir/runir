import Foundation

enum StoreSchema {
    /// Step n takes the store from schema version n to n + 1; the version is
    /// SQLite's `user_version`. The first step is the baseline.
    ///
    /// Append only. Version one determines the file's permanent application id.
    static let migrations: [String] = [
        """
        CREATE TABLE projects(
            id TEXT PRIMARY KEY NOT NULL,
            name TEXT NOT NULL,
            root_folder TEXT,
            automatic INTEGER NOT NULL DEFAULT 0
        ) STRICT;

        CREATE TABLE project_assignments(
            folder_key TEXT PRIMARY KEY NOT NULL,
            project_id TEXT NOT NULL REFERENCES projects(id)
        ) STRICT, WITHOUT ROWID;

        -- A grouped copy has an identity even before it has its own timeline rows.
        CREATE TABLE repository_identities(
            root_key TEXT PRIMARY KEY NOT NULL,
            directory_id TEXT NOT NULL,
            clone_key TEXT,
            project_id TEXT NOT NULL UNIQUE
        ) STRICT, WITHOUT ROWID;

        -- `row` is explicit because VACUUM may renumber an implicit rowid,
        -- which would leave the text index pointing at the wrong records.
        CREATE TABLE records(
            row INTEGER PRIMARY KEY,
            id TEXT NOT NULL UNIQUE,
            source TEXT NOT NULL,
            source_reference TEXT NOT NULL,
            session_id TEXT,
            kind TEXT NOT NULL,
            detail TEXT,
            start_ms INTEGER NOT NULL,
            end_ms INTEGER NOT NULL CHECK(end_ms >= start_ms),
            working_folder TEXT,
            branch TEXT,
            started_from TEXT,
            app_name TEXT,
            app_id TEXT,
            window_title TEXT,
            address TEXT,
            original_path TEXT,
            original_offset INTEGER,
            original_row TEXT,
            project_id TEXT REFERENCES projects(id),
            project_confidence REAL CHECK(project_confidence BETWEEN 0 AND 1),
            project_rule TEXT,
            prompt_origin TEXT,
            prompt_automated INTEGER NOT NULL DEFAULT 0,
            -- How far the line it was made from is from the original.
            copy_rank INTEGER NOT NULL DEFAULT 0,
            text TEXT NOT NULL,
            withholding TEXT, -- A JSON array of reasons, or null for none.
            source_revision TEXT,
            CHECK((project_id IS NULL) = (project_confidence IS NULL))
        ) STRICT;
        CREATE UNIQUE INDEX records_source ON records(source, source_reference);
        CREATE INDEX records_time ON records(start_ms, end_ms);
        -- Few records last over six hours, and only those can reach into a day
        -- from before the six hours ahead of it. See `overlapping`.
        CREATE INDEX records_timeline_long ON records(end_ms, start_ms) WHERE end_ms - start_ms > 21600000;
        CREATE INDEX records_project ON records(project_id, start_ms);
        CREATE INDEX records_folder ON records(working_folder);
        -- What the resolver has left to do or may improve on.
        CREATE INDEX records_pending ON records(working_folder, branch)
            WHERE project_id IS NULL OR project_confidence < 1;

        CREATE VIRTUAL TABLE records_fts USING fts5(
            text, window_title, address,
            content='records', content_rowid='row',
            tokenize='unicode61 remove_diacritics 2'
        );
        CREATE TRIGGER records_insert AFTER INSERT ON records BEGIN
            INSERT INTO records_fts(rowid, text, window_title, address)
            VALUES(new.row, new.text, new.window_title, new.address);
        END;
        CREATE TRIGGER records_delete AFTER DELETE ON records BEGIN
            INSERT INTO records_fts(records_fts, rowid, text, window_title, address)
            VALUES('delete', old.row, old.text, old.window_title, old.address);
        END;
        CREATE TRIGGER records_update AFTER UPDATE OF text, window_title, address ON records BEGIN
            INSERT INTO records_fts(records_fts, rowid, text, window_title, address)
            VALUES('delete', old.row, old.text, old.window_title, old.address);
            INSERT INTO records_fts(rowid, text, window_title, address)
            VALUES(new.row, new.text, new.window_title, new.address);
        END;

        -- `revision` goes up with every save, so a batch read before another
        -- ingest saved is recognised as stale. Resets are counted for the same reason.
        CREATE TABLE cursors(
            source TEXT NOT NULL,
            input_id TEXT NOT NULL,
            input_identity TEXT,
            position INTEGER NOT NULL,
            state TEXT,
            revision INTEGER NOT NULL,
            -- What the file looked like, and a hash of what was read from it. While
            -- that includes anything the owner forgot, there is neither a hash nor
            -- a state.
            stamp TEXT,
            digest TEXT,
            PRIMARY KEY(source, input_id)
        ) STRICT;
        CREATE TABLE cursor_resets(
            source TEXT PRIMARY KEY NOT NULL,
            count INTEGER NOT NULL
        ) STRICT, WITHOUT ROWID;

        -- Ids (hashes) of records the owner forgot, so reading the same source
        -- again cannot bring them back.
        CREATE TABLE forgotten(id TEXT PRIMARY KEY NOT NULL) STRICT, WITHOUT ROWID;

        -- One row per deletion whose text may still be in the file. Numbers are
        -- never reused, so finishing one erasure cannot hide a later one.
        CREATE TABLE erasures(generation INTEGER PRIMARY KEY AUTOINCREMENT) STRICT;

        -- What the project resolver learned from Git, as JSON.
        CREATE TABLE project_evidence(
            id INTEGER PRIMARY KEY CHECK(id = 1),
            evidence TEXT NOT NULL
        ) STRICT;
        """,
        """
        CREATE TABLE coverage(
            source TEXT PRIMARY KEY NOT NULL,
            newest_unread_change_ms INTEGER,
            files_left INTEGER NOT NULL CHECK(files_left >= 0),
            unreadable_files INTEGER NOT NULL CHECK(unreadable_files >= 0),
            first_unreadable_creation_ms INTEGER,
            last_unreadable_change_ms INTEGER,
            CHECK(files_left > 0 OR newest_unread_change_ms IS NULL),
            CHECK(unreadable_files > 0 OR (first_unreadable_creation_ms IS NULL AND last_unreadable_change_ms IS NULL))
        ) STRICT, WITHOUT ROWID;
        """
    ]

    /// SQLite's `application_id`, which tells our files from other programs'.
    /// Two letters, "Rn", and 16 bits that stand for the baseline's exact text.
    static let applicationID: Int64 = 0x526E_E7F7
    private static let family: Int64 = 0x526E
    /// The mark of the first development builds, "RUNR", whatever their version.
    private static let firstMark: Int64 = 0x5255_4E52

    /// Throws unless these two numbers from a database's header are those of a
    /// store this build can use.
    static func check(applicationID found: Int64, version: Int, supported: Int) throws {
        if found != applicationID {
            let isOurs = found == firstMark || found >> 16 == family
            throw isOurs ? ActivityStoreError.developmentStore : ActivityStoreError.notAnActivityStore
        }
        // A finished store is at least at version 1.
        guard version >= 1 else { throw ActivityStoreError.invalidSchema(found: version) }
        guard version <= supported else { throw ActivityStoreError.newerSchema(found: version, supported: supported) }
    }
}
