import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum DatabaseError: LocalizedError {
    case openFailed(String)
    case execFailed(String)
    case prepareFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let m): return "SQLite open error: \(m)"
        case .execFailed(let m): return "SQLite exec error: \(m)"
        case .prepareFailed(let m): return "SQLite prepare error: \(m)"
        }
    }
}

public final class MeMeetDatabase: @unchecked Sendable {
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.memeet.database")
    private var ftsEnabled = false

    public static var defaultPath: String {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("MeMeet", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("memeet.sqlite").path
    }

    public init(path: String = MeMeetDatabase.defaultPath) throws {
        var handle: OpaquePointer?
        if sqlite3_open_v2(path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) != SQLITE_OK {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            if let handle { sqlite3_close(handle) }
            throw DatabaseError.openFailed(msg)
        }
        self.db = handle
        try migrate()
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private func migrate() throws {
        try exec("""
        PRAGMA journal_mode = WAL;
        PRAGMA foreign_keys = ON;

        CREATE TABLE IF NOT EXISTS dictionary_terms (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            phrase TEXT NOT NULL,
            phrase_norm TEXT NOT NULL,
            app_bundle_id TEXT,
            boost_score REAL NOT NULL DEFAULT 1.45,
            usage_count INTEGER NOT NULL DEFAULT 1,
            source TEXT NOT NULL DEFAULT 'manual',
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            UNIQUE(phrase_norm, app_bundle_id)
        );
        CREATE INDEX IF NOT EXISTS idx_dict_usage ON dictionary_terms(usage_count DESC, updated_at DESC);

        CREATE TABLE IF NOT EXISTS correction_pairs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            wrong_text TEXT NOT NULL,
            wrong_norm TEXT NOT NULL,
            right_text TEXT NOT NULL,
            app_bundle_id TEXT,
            confirm_count INTEGER NOT NULL DEFAULT 1,
            auto_apply INTEGER NOT NULL DEFAULT 1,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            UNIQUE(wrong_norm, app_bundle_id)
        );
        CREATE INDEX IF NOT EXISTS idx_corr_norm ON correction_pairs(wrong_norm);

        CREATE TABLE IF NOT EXISTS dictations (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            title TEXT NOT NULL,
            raw_text TEXT NOT NULL,
            final_text TEXT NOT NULL,
            edited_text TEXT,
            app_name TEXT,
            app_bundle_id TEXT,
            window_title TEXT,
            language TEXT NOT NULL DEFAULT 'ru',
            duration_ms INTEGER NOT NULL DEFAULT 0,
            context_phrases_count INTEGER NOT NULL DEFAULT 0,
            applied_corrections_count INTEGER NOT NULL DEFAULT 0,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_dictations_created ON dictations(created_at DESC);

        CREATE TABLE IF NOT EXISTS meetings (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            title TEXT NOT NULL,
            started_at REAL NOT NULL,
            ended_at REAL,
            language TEXT NOT NULL DEFAULT 'ru',
            context_hint TEXT NOT NULL DEFAULT '',
            summary_md TEXT NOT NULL DEFAULT '',
            status TEXT NOT NULL DEFAULT 'recording',
            duration_ms INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_meetings_started ON meetings(started_at DESC);

        CREATE TABLE IF NOT EXISTS meeting_segments (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
            channel TEXT NOT NULL,
            speaker_cluster_id TEXT NOT NULL DEFAULT 'spk_1',
            speaker_profile_id INTEGER,
            speaker_label TEXT NOT NULL,
            start_sec REAL NOT NULL,
            end_sec REAL NOT NULL,
            raw_text TEXT NOT NULL,
            edited_text TEXT,
            embedding_blob BLOB,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_segments_meeting_time ON meeting_segments(meeting_id, start_sec ASC, id ASC);

        CREATE TABLE IF NOT EXISTS speaker_profiles (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            name_norm TEXT NOT NULL UNIQUE,
            centroid_blob BLOB NOT NULL,
            sample_count INTEGER NOT NULL DEFAULT 1,
            notes TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_speaker_profiles_name ON speaker_profiles(name_norm);

        CREATE TABLE IF NOT EXISTS meeting_chat_threads (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
            title TEXT NOT NULL DEFAULT 'New Chat',
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_chat_threads_meeting ON meeting_chat_threads(meeting_id, updated_at DESC);

        CREATE TABLE IF NOT EXISTS meeting_chat_messages (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            meeting_id INTEGER NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
            thread_id INTEGER NOT NULL REFERENCES meeting_chat_threads(id) ON DELETE CASCADE,
            role TEXT NOT NULL,
            text TEXT NOT NULL,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_chat_messages_thread ON meeting_chat_messages(thread_id, id ASC);

        CREATE TABLE IF NOT EXISTS meeting_embeddings (
            meeting_id INTEGER PRIMARY KEY REFERENCES meetings(id) ON DELETE CASCADE,
            content_hash TEXT NOT NULL,
            embedding_blob BLOB NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS router_negative_examples (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            text TEXT NOT NULL,
            app_bundle_id TEXT,
            embedding_blob BLOB NOT NULL,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_router_neg_app ON router_negative_examples(app_bundle_id, created_at DESC);

        CREATE TABLE IF NOT EXISTS learned_action_aliases (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            query TEXT NOT NULL,
            query_norm TEXT NOT NULL,
            tool TEXT NOT NULL,
            target_title TEXT NOT NULL,
            target_path TEXT,
            app_bundle_id TEXT,
            confirm_count INTEGER NOT NULL DEFAULT 1,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            UNIQUE(query_norm, tool, app_bundle_id)
        );
        CREATE INDEX IF NOT EXISTS idx_action_aliases_lookup ON learned_action_aliases(query_norm, app_bundle_id);

        CREATE TABLE IF NOT EXISTS global_chat_threads (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            title TEXT NOT NULL DEFAULT 'New Question',
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_global_chat_threads_updated ON global_chat_threads(updated_at DESC);

        CREATE TABLE IF NOT EXISTS global_chat_messages (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            thread_id INTEGER NOT NULL REFERENCES global_chat_threads(id) ON DELETE CASCADE,
            role TEXT NOT NULL,
            text TEXT NOT NULL,
            citations_json TEXT NOT NULL DEFAULT '[]',
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_global_chat_messages_thread ON global_chat_messages(thread_id, id ASC);
        """)

        // Idempotent column migrations for existing Stage 2 / v0.4.0 databases
        addColumnIfMissing(table: "meeting_segments", column: "speaker_cluster_id", definition: "TEXT NOT NULL DEFAULT 'spk_1'")
        addColumnIfMissing(table: "meeting_segments", column: "speaker_profile_id", definition: "INTEGER")
        addColumnIfMissing(table: "meeting_segments", column: "embedding_blob", definition: "BLOB")
        addColumnIfMissing(table: "meetings", column: "audio_path", definition: "TEXT")

        setupFTS5()
    }

    private func addColumnIfMissing(table: String, column: String, definition: String) {
        queue.sync {
            guard let db else { return }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            var found = false
            while sqlite3_step(stmt) == SQLITE_ROW {
                if columnString(stmt, 1) == column {
                    found = true
                    break
                }
            }
            if !found {
                _ = sqlite3_exec(db, "ALTER TABLE \(table) ADD COLUMN \(column) \(definition);", nil, nil, nil)
            }
        }
    }

    private func exec(_ sql: String) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            var errMsg: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
                let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
                sqlite3_free(errMsg)
                throw DatabaseError.execFailed(msg)
            }
        }
    }

    // MARK: - Dictionary Terms

    @discardableResult
    public func upsertTerm(
        phrase: String,
        appBundleId: String? = nil,
        boostScore: Double = 1.45,
        source: TermSource = .manual
    ) throws -> DictionaryTerm {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        let norm = trimmed.lowercased()
        let bundle = appBundleId?.isEmpty == true ? nil : appBundleId
        let now = Date().timeIntervalSince1970

        return try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }

            // Handle NULL uniqueness cleanly by checking existing row first.
            let selectSQL = bundle == nil
                ? "SELECT id, usage_count, created_at FROM dictionary_terms WHERE phrase_norm = ? AND app_bundle_id IS NULL LIMIT 1;"
                : "SELECT id, usage_count, created_at FROM dictionary_terms WHERE phrase_norm = ? AND app_bundle_id = ? LIMIT 1;"
            var existingId: Int64?
            var existingCount = 0
            var existingCreated = now

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, selectSQL, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, norm, -1, SQLITE_TRANSIENT)
            if let bundle {
                sqlite3_bind_text(stmt, 2, bundle, -1, SQLITE_TRANSIENT)
            }
            if sqlite3_step(stmt) == SQLITE_ROW {
                existingId = sqlite3_column_int64(stmt, 0)
                existingCount = Int(sqlite3_column_int(stmt, 1))
                existingCreated = sqlite3_column_double(stmt, 2)
            }

            if let id = existingId {
                let upd = "UPDATE dictionary_terms SET phrase = ?, boost_score = ?, usage_count = ?, updated_at = ? WHERE id = ?;"
                var uStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, upd, -1, &uStmt, nil) == SQLITE_OK else {
                    throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
                }
                defer { sqlite3_finalize(uStmt) }
                sqlite3_bind_text(uStmt, 1, trimmed, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(uStmt, 2, boostScore)
                sqlite3_bind_int(uStmt, 3, Int32(existingCount + 1))
                sqlite3_bind_double(uStmt, 4, now)
                sqlite3_bind_int64(uStmt, 5, id)
                guard sqlite3_step(uStmt) == SQLITE_DONE else {
                    throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
                }
                return DictionaryTerm(
                    id: id,
                    phrase: trimmed,
                    appBundleId: bundle,
                    boostScore: boostScore,
                    usageCount: existingCount + 1,
                    source: source,
                    createdAt: Date(timeIntervalSince1970: existingCreated),
                    updatedAt: Date(timeIntervalSince1970: now)
                )
            } else {
                let ins = """
                INSERT INTO dictionary_terms (phrase, phrase_norm, app_bundle_id, boost_score, usage_count, source, created_at, updated_at)
                VALUES (?, ?, ?, ?, 1, ?, ?, ?);
                """
                var iStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, ins, -1, &iStmt, nil) == SQLITE_OK else {
                    throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
                }
                defer { sqlite3_finalize(iStmt) }
                sqlite3_bind_text(iStmt, 1, trimmed, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(iStmt, 2, norm, -1, SQLITE_TRANSIENT)
                if let bundle {
                    sqlite3_bind_text(iStmt, 3, bundle, -1, SQLITE_TRANSIENT)
                } else {
                    sqlite3_bind_null(iStmt, 3)
                }
                sqlite3_bind_double(iStmt, 4, boostScore)
                sqlite3_bind_text(iStmt, 5, source.rawValue, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(iStmt, 6, now)
                sqlite3_bind_double(iStmt, 7, now)
                guard sqlite3_step(iStmt) == SQLITE_DONE else {
                    throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
                }
                let newId = sqlite3_last_insert_rowid(db)
                return DictionaryTerm(
                    id: newId,
                    phrase: trimmed,
                    appBundleId: bundle,
                    boostScore: boostScore,
                    usageCount: 1,
                    source: source,
                    createdAt: Date(timeIntervalSince1970: now),
                    updatedAt: Date(timeIntervalSince1970: now)
                )
            }
        }
    }

    public func fetchTerms(forAppBundleId bundleId: String? = nil, limit: Int = 500) throws -> [DictionaryTerm] {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql: String
            if bundleId != nil {
                sql = """
                SELECT id, phrase, app_bundle_id, boost_score, usage_count, source, created_at, updated_at
                FROM dictionary_terms
                WHERE app_bundle_id = ? OR app_bundle_id IS NULL
                ORDER BY (CASE WHEN app_bundle_id = ? THEN 1 ELSE 0 END) DESC, usage_count DESC, updated_at DESC
                LIMIT ?;
                """
            } else {
                sql = """
                SELECT id, phrase, app_bundle_id, boost_score, usage_count, source, created_at, updated_at
                FROM dictionary_terms
                ORDER BY usage_count DESC, updated_at DESC
                LIMIT ?;
                """
            }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            if let bundleId {
                sqlite3_bind_text(stmt, 1, bundleId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, bundleId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 3, Int32(limit))
            } else {
                sqlite3_bind_int(stmt, 1, Int32(limit))
            }

            var out: [DictionaryTerm] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(DictionaryTerm(
                    id: sqlite3_column_int64(stmt, 0),
                    phrase: columnString(stmt, 1),
                    appBundleId: columnOptionalString(stmt, 2),
                    boostScore: sqlite3_column_double(stmt, 3),
                    usageCount: Int(sqlite3_column_int(stmt, 4)),
                    source: TermSource(rawValue: columnString(stmt, 5)) ?? .manual,
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6)),
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))
                ))
            }
            return out
        }
    }

    public func deleteTerm(id: Int64) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM dictionary_terms WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            _ = sqlite3_step(stmt)
        }
    }

    // MARK: - Correction Pairs

    @discardableResult
    public func upsertCorrection(
        wrongText: String,
        rightText: String,
        appBundleId: String? = nil,
        autoApply: Bool = true
    ) throws -> CorrectionPair {
        let wrong = wrongText.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = rightText.trimmingCharacters(in: .whitespacesAndNewlines)
        let norm = wrong.lowercased()
        let bundle = appBundleId?.isEmpty == true ? nil : appBundleId
        let now = Date().timeIntervalSince1970

        return try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }

            let selectSQL = bundle == nil
                ? "SELECT id, confirm_count, created_at FROM correction_pairs WHERE wrong_norm = ? AND app_bundle_id IS NULL LIMIT 1;"
                : "SELECT id, confirm_count, created_at FROM correction_pairs WHERE wrong_norm = ? AND app_bundle_id = ? LIMIT 1;"
            var existingId: Int64?
            var existingCount = 0
            var existingCreated = now

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, selectSQL, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, norm, -1, SQLITE_TRANSIENT)
            if let bundle {
                sqlite3_bind_text(stmt, 2, bundle, -1, SQLITE_TRANSIENT)
            }
            if sqlite3_step(stmt) == SQLITE_ROW {
                existingId = sqlite3_column_int64(stmt, 0)
                existingCount = Int(sqlite3_column_int(stmt, 1))
                existingCreated = sqlite3_column_double(stmt, 2)
            }

            if let id = existingId {
                let upd = "UPDATE correction_pairs SET wrong_text = ?, right_text = ?, confirm_count = ?, auto_apply = ?, updated_at = ? WHERE id = ?;"
                var uStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, upd, -1, &uStmt, nil) == SQLITE_OK else {
                    throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
                }
                defer { sqlite3_finalize(uStmt) }
                sqlite3_bind_text(uStmt, 1, wrong, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(uStmt, 2, right, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(uStmt, 3, Int32(existingCount + 1))
                sqlite3_bind_int(uStmt, 4, autoApply ? 1 : 0)
                sqlite3_bind_double(uStmt, 5, now)
                sqlite3_bind_int64(uStmt, 6, id)
                guard sqlite3_step(uStmt) == SQLITE_DONE else {
                    throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
                }
                return CorrectionPair(
                    id: id,
                    wrongText: wrong,
                    rightText: right,
                    appBundleId: bundle,
                    confirmCount: existingCount + 1,
                    autoApply: autoApply,
                    createdAt: Date(timeIntervalSince1970: existingCreated),
                    updatedAt: Date(timeIntervalSince1970: now)
                )
            } else {
                let ins = """
                INSERT INTO correction_pairs (wrong_text, wrong_norm, right_text, app_bundle_id, confirm_count, auto_apply, created_at, updated_at)
                VALUES (?, ?, ?, ?, 1, ?, ?, ?);
                """
                var iStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, ins, -1, &iStmt, nil) == SQLITE_OK else {
                    throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
                }
                defer { sqlite3_finalize(iStmt) }
                sqlite3_bind_text(iStmt, 1, wrong, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(iStmt, 2, norm, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(iStmt, 3, right, -1, SQLITE_TRANSIENT)
                if let bundle {
                    sqlite3_bind_text(iStmt, 4, bundle, -1, SQLITE_TRANSIENT)
                } else {
                    sqlite3_bind_null(iStmt, 4)
                }
                sqlite3_bind_int(iStmt, 5, autoApply ? 1 : 0)
                sqlite3_bind_double(iStmt, 6, now)
                sqlite3_bind_double(iStmt, 7, now)
                guard sqlite3_step(iStmt) == SQLITE_DONE else {
                    throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
                }
                return CorrectionPair(
                    id: sqlite3_last_insert_rowid(db),
                    wrongText: wrong,
                    rightText: right,
                    appBundleId: bundle,
                    confirmCount: 1,
                    autoApply: autoApply,
                    createdAt: Date(timeIntervalSince1970: now),
                    updatedAt: Date(timeIntervalSince1970: now)
                )
            }
        }
    }

    public func fetchCorrections(forAppBundleId bundleId: String? = nil, onlyAutoApply: Bool = false) throws -> [CorrectionPair] {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            var clauses: [String] = []
            if onlyAutoApply { clauses.append("auto_apply = 1") }
            if bundleId != nil { clauses.append("(app_bundle_id = ? OR app_bundle_id IS NULL)") }
            let whereClause = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let orderClause = bundleId != nil
                ? "ORDER BY (CASE WHEN app_bundle_id = ? THEN 1 ELSE 0 END) DESC, LENGTH(wrong_text) DESC, confirm_count DESC"
                : "ORDER BY confirm_count DESC, updated_at DESC"
            let sql = """
            SELECT id, wrong_text, right_text, app_bundle_id, confirm_count, auto_apply, created_at, updated_at
            FROM correction_pairs
            \(whereClause)
            \(orderClause);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            if let bundleId {
                sqlite3_bind_text(stmt, 1, bundleId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, bundleId, -1, SQLITE_TRANSIENT)
            }
            var out: [CorrectionPair] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(CorrectionPair(
                    id: sqlite3_column_int64(stmt, 0),
                    wrongText: columnString(stmt, 1),
                    rightText: columnString(stmt, 2),
                    appBundleId: columnOptionalString(stmt, 3),
                    confirmCount: Int(sqlite3_column_int(stmt, 4)),
                    autoApply: sqlite3_column_int(stmt, 5) != 0,
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6)),
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))
                ))
            }
            return out
        }
    }

    public func setCorrectionAutoApply(id: Int64, enabled: Bool) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE correction_pairs SET auto_apply = ?, updated_at = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, enabled ? 1 : 0)
            sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
            sqlite3_bind_int64(stmt, 3, id)
            _ = sqlite3_step(stmt)
        }
    }

    public func deleteCorrection(id: Int64) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM correction_pairs WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            _ = sqlite3_step(stmt)
        }
    }

    // MARK: - Dictation History

    @discardableResult
    public func insertDictation(_ record: DictationRecord) throws -> DictationRecord {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql = """
            INSERT INTO dictations (
                title, raw_text, final_text, edited_text, app_name, app_bundle_id, window_title,
                language, duration_ms, context_phrases_count, applied_corrections_count, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, record.title, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, record.rawText, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, record.finalText, -1, SQLITE_TRANSIENT)
            bindOptionalText(stmt, 4, record.editedText)
            bindOptionalText(stmt, 5, record.appName)
            bindOptionalText(stmt, 6, record.appBundleId)
            bindOptionalText(stmt, 7, record.windowTitle)
            sqlite3_bind_text(stmt, 8, record.language, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 9, Int32(record.durationMs))
            sqlite3_bind_int(stmt, 10, Int32(record.contextPhrasesCount))
            sqlite3_bind_int(stmt, 11, Int32(record.appliedCorrectionsCount))
            sqlite3_bind_double(stmt, 12, record.createdAt.timeIntervalSince1970)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
            }
            var saved = record
            saved.id = sqlite3_last_insert_rowid(db)
            syncDictationFTSLocked(db: db, dictationId: saved.id)
            return saved
        }
    }

    public func updateDictationEdit(id: Int64, editedText: String) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE dictations SET edited_text = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, editedText, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 2, id)
            _ = sqlite3_step(stmt)
            syncDictationFTSLocked(db: db, dictationId: id)
        }
    }

    public func deleteDictation(id: Int64) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM dictations WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            _ = sqlite3_step(stmt)
            deleteDictationFTSLocked(db: db, dictationId: id)
        }
    }

    public func fetchDictations(search: String = "", limit: Int = 200) throws -> [DictationRecord] {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let trimmed = search.trimmingCharacters(in: .whitespacesAndNewlines)
            let sql: String
            if trimmed.isEmpty {
                sql = """
                SELECT id, title, raw_text, final_text, edited_text, app_name, app_bundle_id, window_title,
                       language, duration_ms, context_phrases_count, applied_corrections_count, created_at
                FROM dictations
                ORDER BY created_at DESC
                LIMIT ?;
                """
            } else {
                sql = """
                SELECT id, title, raw_text, final_text, edited_text, app_name, app_bundle_id, window_title,
                       language, duration_ms, context_phrases_count, applied_corrections_count, created_at
                FROM dictations
                WHERE title LIKE ? OR raw_text LIKE ? OR final_text LIKE ? OR edited_text LIKE ? OR app_name LIKE ?
                ORDER BY created_at DESC
                LIMIT ?;
                """
            }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            if trimmed.isEmpty {
                sqlite3_bind_int(stmt, 1, Int32(limit))
            } else {
                let pattern = "%\(trimmed)%"
                for i in 1...5 {
                    sqlite3_bind_text(stmt, Int32(i), pattern, -1, SQLITE_TRANSIENT)
                }
                sqlite3_bind_int(stmt, 6, Int32(limit))
            }
            var out: [DictationRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(DictationRecord(
                    id: sqlite3_column_int64(stmt, 0),
                    title: columnString(stmt, 1),
                    rawText: columnString(stmt, 2),
                    finalText: columnString(stmt, 3),
                    editedText: columnOptionalString(stmt, 4),
                    appName: columnOptionalString(stmt, 5),
                    appBundleId: columnOptionalString(stmt, 6),
                    windowTitle: columnOptionalString(stmt, 7),
                    language: columnString(stmt, 8),
                    durationMs: Int(sqlite3_column_int(stmt, 9)),
                    contextPhrasesCount: Int(sqlite3_column_int(stmt, 10)),
                    appliedCorrectionsCount: Int(sqlite3_column_int(stmt, 11)),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 12))
                ))
            }
            return out
        }
    }

    // MARK: - Meetings & Segments

    @discardableResult
    public func insertMeeting(_ meeting: MeetingRecord) throws -> MeetingRecord {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql = """
            INSERT INTO meetings (title, started_at, ended_at, language, context_hint, summary_md, status, duration_ms, audio_path)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, meeting.title, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 2, meeting.startedAt.timeIntervalSince1970)
            if let ended = meeting.endedAt {
                sqlite3_bind_double(stmt, 3, ended.timeIntervalSince1970)
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            sqlite3_bind_text(stmt, 4, meeting.language, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 5, meeting.contextHint, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 6, meeting.summaryMarkdown, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 7, meeting.status.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 8, Int32(meeting.durationMs))
            bindOptionalText(stmt, 9, meeting.audioPath)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
            }
            var saved = meeting
            saved.id = sqlite3_last_insert_rowid(db)
            syncMeetingFTSLocked(db: db, meetingId: saved.id)
            return saved
        }
    }

    public func finishMeeting(id: Int64, endedAt: Date, durationMs: Int) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql = "UPDATE meetings SET ended_at = ?, duration_ms = ?, status = 'completed' WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, endedAt.timeIntervalSince1970)
            sqlite3_bind_int(stmt, 2, Int32(durationMs))
            sqlite3_bind_int64(stmt, 3, id)
            _ = sqlite3_step(stmt)
        }
    }

    public func updateMeetingMeta(id: Int64, title: String? = nil, contextHint: String? = nil, summaryMarkdown: String? = nil) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            if let title {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "UPDATE meetings SET title = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
                    defer { sqlite3_finalize(stmt) }
                    sqlite3_bind_text(stmt, 1, title, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_int64(stmt, 2, id)
                    _ = sqlite3_step(stmt)
                }
            }
            if let contextHint {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "UPDATE meetings SET context_hint = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
                    defer { sqlite3_finalize(stmt) }
                    sqlite3_bind_text(stmt, 1, contextHint, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_int64(stmt, 2, id)
                    _ = sqlite3_step(stmt)
                }
            }
            if let summaryMarkdown {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "UPDATE meetings SET summary_md = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
                    defer { sqlite3_finalize(stmt) }
                    sqlite3_bind_text(stmt, 1, summaryMarkdown, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_int64(stmt, 2, id)
                    _ = sqlite3_step(stmt)
                }
            }
            syncMeetingFTSLocked(db: db, meetingId: id)
        }
    }

    public func updateMeetingAudioPath(id: Int64, audioPath: String?) {
        queue.sync {
            guard let db else { return }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE meetings SET audio_path = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                return
            }
            defer { sqlite3_finalize(stmt) }
            let cleaned = audioPath?.trimmingCharacters(in: .whitespacesAndNewlines)
            bindOptionalText(stmt, 1, (cleaned?.isEmpty == false) ? cleaned : nil)
            sqlite3_bind_int64(stmt, 2, id)
            _ = sqlite3_step(stmt)
        }
    }

    public func deleteMeeting(id: Int64) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM meetings WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            _ = sqlite3_step(stmt)
            deleteMeetingFTSLocked(db: db, meetingId: id)
        }
    }

    public func fetchMeeting(id: Int64) -> MeetingRecord? {
        queue.sync {
            guard let db else { return nil }
            let sql = """
            SELECT m.id, m.title, m.started_at, m.ended_at, m.language, m.context_hint, m.summary_md, m.status, m.duration_ms,
                   (SELECT COUNT(*) FROM meeting_segments s WHERE s.meeting_id = m.id) AS seg_count,
                   COALESCE(
                       (SELECT COALESCE(s.edited_text, s.raw_text) FROM meeting_segments s
                        WHERE s.meeting_id = m.id ORDER BY s.start_sec ASC, s.id ASC LIMIT 1),
                       ''
                   ) AS preview_text,
                   m.audio_path
            FROM meetings m
            WHERE m.id = ?
            LIMIT 1;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            let endedAt: Date? = sqlite3_column_type(stmt, 3) == SQLITE_NULL
                ? nil
                : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            return MeetingRecord(
                id: sqlite3_column_int64(stmt, 0),
                title: columnString(stmt, 1),
                startedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                endedAt: endedAt,
                language: columnString(stmt, 4),
                contextHint: columnString(stmt, 5),
                summaryMarkdown: columnString(stmt, 6),
                status: MeetingStatus(rawValue: columnString(stmt, 7)) ?? .completed,
                durationMs: Int(sqlite3_column_int(stmt, 8)),
                segmentCount: Int(sqlite3_column_int(stmt, 9)),
                previewText: columnString(stmt, 10),
                audioPath: columnOptionalString(stmt, 11)
            )
        }
    }

    public func fetchMeetings(search: String = "", limit: Int = 200) throws -> [MeetingRecord] {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let trimmed = search.trimmingCharacters(in: .whitespacesAndNewlines)
            let whereClause = trimmed.isEmpty
                ? ""
                : """
                  WHERE m.title LIKE ? OR m.summary_md LIKE ? OR m.context_hint LIKE ?
                     OR EXISTS (
                        SELECT 1 FROM meeting_segments s
                        WHERE s.meeting_id = m.id AND (s.raw_text LIKE ? OR s.edited_text LIKE ?)
                     )
                  """
            let sql = """
            SELECT m.id, m.title, m.started_at, m.ended_at, m.language, m.context_hint, m.summary_md, m.status, m.duration_ms,
                   (SELECT COUNT(*) FROM meeting_segments s WHERE s.meeting_id = m.id) AS seg_count,
                   COALESCE(
                       (SELECT COALESCE(s.edited_text, s.raw_text) FROM meeting_segments s
                        WHERE s.meeting_id = m.id ORDER BY s.start_sec ASC, s.id ASC LIMIT 1),
                       ''
                   ) AS preview_text,
                   m.audio_path
            FROM meetings m
            \(whereClause)
            ORDER BY m.started_at DESC
            LIMIT ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            if trimmed.isEmpty {
                sqlite3_bind_int(stmt, 1, Int32(limit))
            } else {
                let pattern = "%\(trimmed)%"
                for i in 1...5 {
                    sqlite3_bind_text(stmt, Int32(i), pattern, -1, SQLITE_TRANSIENT)
                }
                sqlite3_bind_int(stmt, 6, Int32(limit))
            }
            var out: [MeetingRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let endedAt: Date? = sqlite3_column_type(stmt, 3) == SQLITE_NULL
                    ? nil
                    : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
                out.append(MeetingRecord(
                    id: sqlite3_column_int64(stmt, 0),
                    title: columnString(stmt, 1),
                    startedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                    endedAt: endedAt,
                    language: columnString(stmt, 4),
                    contextHint: columnString(stmt, 5),
                    summaryMarkdown: columnString(stmt, 6),
                    status: MeetingStatus(rawValue: columnString(stmt, 7)) ?? .completed,
                    durationMs: Int(sqlite3_column_int(stmt, 8)),
                    segmentCount: Int(sqlite3_column_int(stmt, 9)),
                    previewText: columnString(stmt, 10),
                    audioPath: columnOptionalString(stmt, 11)
                ))
            }
            return out
        }
    }

    @discardableResult
    public func insertMeetingSegment(_ segment: MeetingSegment) throws -> MeetingSegment {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql = """
            INSERT INTO meeting_segments (
                meeting_id, channel, speaker_cluster_id, speaker_profile_id, speaker_label,
                start_sec, end_sec, raw_text, edited_text, embedding_blob, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, segment.meetingId)
            sqlite3_bind_text(stmt, 2, segment.channel.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, segment.speakerClusterId, -1, SQLITE_TRANSIENT)
            if let pid = segment.speakerProfileId {
                sqlite3_bind_int64(stmt, 4, pid)
            } else {
                sqlite3_bind_null(stmt, 4)
            }
            sqlite3_bind_text(stmt, 5, segment.speakerLabel, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 6, segment.startSec)
            sqlite3_bind_double(stmt, 7, segment.endSec)
            sqlite3_bind_text(stmt, 8, segment.rawText, -1, SQLITE_TRANSIENT)
            bindOptionalText(stmt, 9, segment.editedText)
            bindOptionalBlob(stmt, 10, segment.embedding.map { SpeakerProfile.encodeEmbedding($0) })
            sqlite3_bind_double(stmt, 11, segment.createdAt.timeIntervalSince1970)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
            }
            var saved = segment
            saved.id = sqlite3_last_insert_rowid(db)
            syncSegmentFTSLocked(db: db, segmentId: saved.id)
            return saved
        }
    }

    public func deleteMeetingSegments(meetingId: Int64) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM meeting_segments WHERE meeting_id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, meetingId)
            _ = sqlite3_step(stmt)
            deleteMeetingSegmentsFTSLocked(db: db, meetingId: meetingId)
        }
    }

    public func fetchMeetingSegments(meetingId: Int64) throws -> [MeetingSegment] {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql = """
            SELECT id, meeting_id, channel, speaker_cluster_id, speaker_profile_id, speaker_label,
                   start_sec, end_sec, raw_text, edited_text, embedding_blob, created_at
            FROM meeting_segments
            WHERE meeting_id = ?
            ORDER BY start_sec ASC, id ASC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, meetingId)

            var out: [MeetingSegment] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let channel = MeetingChannel(rawValue: columnString(stmt, 2)) ?? .me
                let rawCluster = columnString(stmt, 3)
                let clusterId = rawCluster.isEmpty ? (channel == .me ? "me" : "spk_1") : rawCluster
                let profileId: Int64? = sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 4)
                out.append(MeetingSegment(
                    id: sqlite3_column_int64(stmt, 0),
                    meetingId: sqlite3_column_int64(stmt, 1),
                    channel: channel,
                    speakerClusterId: clusterId,
                    speakerProfileId: profileId,
                    speakerLabel: columnString(stmt, 5),
                    startSec: sqlite3_column_double(stmt, 6),
                    endSec: sqlite3_column_double(stmt, 7),
                    rawText: columnString(stmt, 8),
                    editedText: columnOptionalString(stmt, 9),
                    embedding: SpeakerProfile.decodeEmbedding(columnOptionalBlob(stmt, 10)),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11))
                ))
            }
            return out
        }
    }

    public func updateSegmentSpeaker(id: Int64, clusterId: String, label: String, profileId: Int64?) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql = "UPDATE meeting_segments SET speaker_cluster_id = ?, speaker_label = ?, speaker_profile_id = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, clusterId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, label, -1, SQLITE_TRANSIENT)
            if let profileId {
                sqlite3_bind_int64(stmt, 3, profileId)
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            sqlite3_bind_int64(stmt, 4, id)
            _ = sqlite3_step(stmt)
            syncSegmentFTSLocked(db: db, segmentId: id)
        }
    }

    public func renameSpeakerCluster(meetingId: Int64, clusterId: String, newLabel: String, profileId: Int64? = nil) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql = "UPDATE meeting_segments SET speaker_label = ?, speaker_profile_id = COALESCE(?, speaker_profile_id) WHERE meeting_id = ? AND speaker_cluster_id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, newLabel, -1, SQLITE_TRANSIENT)
            if let profileId {
                sqlite3_bind_int64(stmt, 2, profileId)
            } else {
                sqlite3_bind_null(stmt, 2)
            }
            sqlite3_bind_int64(stmt, 3, meetingId)
            sqlite3_bind_text(stmt, 4, clusterId, -1, SQLITE_TRANSIENT)
            _ = sqlite3_step(stmt)
            syncMeetingSegmentsFTSForMeetingLocked(db: db, meetingId: meetingId)
        }
    }

    public func mergeSpeakerClusters(meetingId: Int64, sourceClusterId: String, targetClusterId: String, targetLabel: String, targetProfileId: Int64?) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql = "UPDATE meeting_segments SET speaker_cluster_id = ?, speaker_label = ?, speaker_profile_id = ? WHERE meeting_id = ? AND speaker_cluster_id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, targetClusterId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, targetLabel, -1, SQLITE_TRANSIENT)
            if let targetProfileId {
                sqlite3_bind_int64(stmt, 3, targetProfileId)
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            sqlite3_bind_int64(stmt, 4, meetingId)
            sqlite3_bind_text(stmt, 5, sourceClusterId, -1, SQLITE_TRANSIENT)
            _ = sqlite3_step(stmt)
            syncMeetingSegmentsFTSForMeetingLocked(db: db, meetingId: meetingId)
        }
    }

    // MARK: - Speaker Voice Profiles

    @discardableResult
    public func upsertSpeakerProfile(name: String, newEmbeddings: [[Float]], notes: String = "") throws -> SpeakerProfile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let norm = trimmed.lowercased()
        let now = Date().timeIntervalSince1970

        return try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }

            var existing: (id: Int64, centroid: [Float], count: Int, notes: String, createdAt: Double)?
            var selStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT id, centroid_blob, sample_count, notes, created_at FROM speaker_profiles WHERE name_norm = ? LIMIT 1;", -1, &selStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(selStmt) }
                sqlite3_bind_text(selStmt, 1, norm, -1, SQLITE_TRANSIENT)
                if sqlite3_step(selStmt) == SQLITE_ROW,
                   let vec = SpeakerProfile.decodeEmbedding(columnOptionalBlob(selStmt, 1)) {
                    existing = (
                        sqlite3_column_int64(selStmt, 0),
                        vec,
                        Int(sqlite3_column_int(selStmt, 2)),
                        columnString(selStmt, 3),
                        sqlite3_column_double(selStmt, 4)
                    )
                }
            }

            if let existing {
                let merged = Self.blendCentroids(existing: existing.centroid, existingCount: existing.count, additions: newEmbeddings)
                let newCount = existing.count + newEmbeddings.count
                let mergedNotes = notes.isEmpty ? existing.notes : notes
                let upd = "UPDATE speaker_profiles SET name = ?, centroid_blob = ?, sample_count = ?, notes = ?, updated_at = ? WHERE id = ?;"
                var uStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, upd, -1, &uStmt, nil) == SQLITE_OK else {
                    throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
                }
                defer { sqlite3_finalize(uStmt) }
                sqlite3_bind_text(uStmt, 1, trimmed, -1, SQLITE_TRANSIENT)
                bindOptionalBlob(uStmt, 2, SpeakerProfile.encodeEmbedding(merged))
                sqlite3_bind_int(uStmt, 3, Int32(newCount))
                sqlite3_bind_text(uStmt, 4, mergedNotes, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(uStmt, 5, now)
                sqlite3_bind_int64(uStmt, 6, existing.id)
                guard sqlite3_step(uStmt) == SQLITE_DONE else {
                    throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
                }
                return SpeakerProfile(
                    id: existing.id,
                    name: trimmed,
                    centroid: merged,
                    sampleCount: newCount,
                    notes: mergedNotes,
                    createdAt: Date(timeIntervalSince1970: existing.createdAt),
                    updatedAt: Date(timeIntervalSince1970: now)
                )
            } else {
                let centroid = Self.averageNormalized(newEmbeddings)
                let ins = """
                INSERT INTO speaker_profiles (name, name_norm, centroid_blob, sample_count, notes, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?);
                """
                var iStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, ins, -1, &iStmt, nil) == SQLITE_OK else {
                    throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
                }
                defer { sqlite3_finalize(iStmt) }
                sqlite3_bind_text(iStmt, 1, trimmed, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(iStmt, 2, norm, -1, SQLITE_TRANSIENT)
                bindOptionalBlob(iStmt, 3, SpeakerProfile.encodeEmbedding(centroid))
                sqlite3_bind_int(iStmt, 4, Int32(max(1, newEmbeddings.count)))
                sqlite3_bind_text(iStmt, 5, notes, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(iStmt, 6, now)
                sqlite3_bind_double(iStmt, 7, now)
                guard sqlite3_step(iStmt) == SQLITE_DONE else {
                    throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
                }
                return SpeakerProfile(
                    id: sqlite3_last_insert_rowid(db),
                    name: trimmed,
                    centroid: centroid,
                    sampleCount: max(1, newEmbeddings.count),
                    notes: notes,
                    createdAt: Date(timeIntervalSince1970: now),
                    updatedAt: Date(timeIntervalSince1970: now)
                )
            }
        }
    }

    public func fetchSpeakerProfiles() throws -> [SpeakerProfile] {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql = "SELECT id, name, centroid_blob, sample_count, notes, created_at, updated_at FROM speaker_profiles ORDER BY updated_at DESC;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            var out: [SpeakerProfile] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let centroid = SpeakerProfile.decodeEmbedding(columnOptionalBlob(stmt, 2)) ?? []
                out.append(SpeakerProfile(
                    id: sqlite3_column_int64(stmt, 0),
                    name: columnString(stmt, 1),
                    centroid: centroid,
                    sampleCount: Int(sqlite3_column_int(stmt, 3)),
                    notes: columnString(stmt, 4),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5)),
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
                ))
            }
            return out
        }
    }

    public func deleteSpeakerProfile(id: Int64) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM speaker_profiles WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            _ = sqlite3_step(stmt)
        }
    }

    private static func averageNormalized(_ vectors: [[Float]]) -> [Float] {
        guard let first = vectors.first, !first.isEmpty else { return [] }
        let dim = first.count
        var sum = [Float](repeating: 0, count: dim)
        var valid = 0
        for v in vectors where v.count == dim {
            for i in 0..<dim { sum[i] += v[i] }
            valid += 1
        }
        guard valid > 0 else { return first }
        let norm = sqrt(sum.reduce(0) { $0 + $1 * $1 })
        guard norm > 1e-6 else { return sum }
        return sum.map { $0 / norm }
    }

    private static func blendCentroids(existing: [Float], existingCount: Int, additions: [[Float]]) -> [Float] {
        guard !additions.isEmpty else { return existing }
        let dim = existing.count
        var sum = existing.map { $0 * Float(max(1, existingCount)) }
        for v in additions where v.count == dim {
            for i in 0..<dim { sum[i] += v[i] }
        }
        let norm = sqrt(sum.reduce(0) { $0 + $1 * $1 })
        guard norm > 1e-6 else { return existing }
        return sum.map { $0 / norm }
    }

    public func updateMeetingSegmentEdit(id: Int64, editedText: String) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE meeting_segments SET edited_text = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, editedText, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 2, id)
            _ = sqlite3_step(stmt)
            syncSegmentFTSLocked(db: db, segmentId: id)
        }
    }

    public func renameMeetingChannelSpeaker(meetingId: Int64, channel: MeetingChannel, newLabel: String) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "UPDATE meeting_segments SET speaker_label = ? WHERE meeting_id = ? AND channel = ?;",
                -1, &stmt, nil
            ) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, newLabel, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 2, meetingId)
            sqlite3_bind_text(stmt, 3, channel.rawValue, -1, SQLITE_TRANSIENT)
            _ = sqlite3_step(stmt)
            syncMeetingSegmentsFTSForMeetingLocked(db: db, meetingId: meetingId)
        }
    }

    // MARK: - Meeting Chat Threads & Messages

    @discardableResult
    public func createChatThread(meetingId: Int64, title: String = "New Chat") throws -> MeetingChatThread {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let now = Date()
            let ts = now.timeIntervalSince1970
            let sql = """
            INSERT INTO meeting_chat_threads (meeting_id, title, created_at, updated_at)
            VALUES (?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, meetingId)
            sqlite3_bind_text(stmt, 2, title, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 3, ts)
            sqlite3_bind_double(stmt, 4, ts)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
            }
            return MeetingChatThread(
                id: sqlite3_last_insert_rowid(db),
                meetingId: meetingId,
                title: title,
                createdAt: now,
                updatedAt: now
            )
        }
    }

    public func fetchChatThreads(meetingId: Int64) throws -> [MeetingChatThread] {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql = """
            SELECT id, meeting_id, title, created_at, updated_at
            FROM meeting_chat_threads
            WHERE meeting_id = ?
            ORDER BY updated_at DESC, id DESC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, meetingId)
            var out: [MeetingChatThread] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(MeetingChatThread(
                    id: sqlite3_column_int64(stmt, 0),
                    meetingId: sqlite3_column_int64(stmt, 1),
                    title: columnString(stmt, 2),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)),
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
                ))
            }
            return out
        }
    }

    public func updateChatThreadTitle(id: Int64, title: String) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql = "UPDATE meeting_chat_threads SET title = ?, updated_at = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, title, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
            sqlite3_bind_int64(stmt, 3, id)
            _ = sqlite3_step(stmt)
        }
    }

    public func deleteChatThread(id: Int64) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM meeting_chat_threads WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            _ = sqlite3_step(stmt)
        }
    }

    @discardableResult
    public func insertChatMessage(_ message: MeetingChatMessage) throws -> MeetingChatMessage {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let ts = message.createdAt.timeIntervalSince1970
            let sql = """
            INSERT INTO meeting_chat_messages (meeting_id, thread_id, role, text, created_at)
            VALUES (?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, message.meetingId)
            sqlite3_bind_int64(stmt, 2, message.threadId)
            sqlite3_bind_text(stmt, 3, message.role.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, message.text, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 5, ts)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
            }
            let insertedId = sqlite3_last_insert_rowid(db)

            var touchStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "UPDATE meeting_chat_threads SET updated_at = ? WHERE id = ?;", -1, &touchStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(touchStmt) }
                sqlite3_bind_double(touchStmt, 1, ts)
                sqlite3_bind_int64(touchStmt, 2, message.threadId)
                _ = sqlite3_step(touchStmt)
            }

            var saved = message
            saved.id = insertedId
            return saved
        }
    }

    public func fetchChatMessages(threadId: Int64) throws -> [MeetingChatMessage] {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql = """
            SELECT id, meeting_id, thread_id, role, text, created_at
            FROM meeting_chat_messages
            WHERE thread_id = ?
            ORDER BY id ASC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, threadId)
            var out: [MeetingChatMessage] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(MeetingChatMessage(
                    id: sqlite3_column_int64(stmt, 0),
                    meetingId: sqlite3_column_int64(stmt, 1),
                    threadId: sqlite3_column_int64(stmt, 2),
                    role: MeetingChatRole(rawValue: columnString(stmt, 3)) ?? .user,
                    text: columnString(stmt, 4),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
                ))
            }
            return out
        }
    }

    // MARK: - Semantic Embeddings & Router Negative Examples

    public func upsertMeetingEmbedding(meetingId: Int64, contentHash: String, embedding: [Float]) throws {
        guard !embedding.isEmpty else { return }
        let blob = SpeakerProfile.encodeEmbedding(embedding)
        let now = Date().timeIntervalSince1970

        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql = """
            INSERT INTO meeting_embeddings (meeting_id, content_hash, embedding_blob, updated_at)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(meeting_id) DO UPDATE SET
                content_hash = excluded.content_hash,
                embedding_blob = excluded.embedding_blob,
                updated_at = excluded.updated_at;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, meetingId)
            sqlite3_bind_text(stmt, 2, contentHash, -1, SQLITE_TRANSIENT)
            bindOptionalBlob(stmt, 3, blob)
            sqlite3_bind_double(stmt, 4, now)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    public func fetchMeetingEmbeddings() throws -> [Int64: (contentHash: String, embedding: [Float])] {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql = "SELECT meeting_id, content_hash, embedding_blob FROM meeting_embeddings;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            var out: [Int64: (contentHash: String, embedding: [Float])] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                let meetingId = sqlite3_column_int64(stmt, 0)
                let contentHash = columnString(stmt, 1)
                if let embedding = SpeakerProfile.decodeEmbedding(columnOptionalBlob(stmt, 2)), !embedding.isEmpty {
                    out[meetingId] = (contentHash: contentHash, embedding: embedding)
                }
            }
            return out
        }
    }

    public func insertRouterNegativeExample(text: String, appBundleId: String?, embedding: [Float]) throws {
        guard !embedding.isEmpty else { return }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedBundle = appBundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundle = (normalizedBundle?.isEmpty == false) ? normalizedBundle : nil
        let blob = SpeakerProfile.encodeEmbedding(embedding)
        let now = Date().timeIntervalSince1970

        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql = """
            INSERT INTO router_negative_examples (text, app_bundle_id, embedding_blob, created_at)
            VALUES (?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, trimmedText, -1, SQLITE_TRANSIENT)
            bindOptionalText(stmt, 2, bundle)
            bindOptionalBlob(stmt, 3, blob)
            sqlite3_bind_double(stmt, 4, now)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    public func fetchRouterNegativeExamples(forAppBundleId bundleId: String? = nil, limit: Int = 100) throws -> [[Float]] {
        let normalizedBundle = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let filterBundle = (normalizedBundle?.isEmpty == false) ? normalizedBundle : nil

        return try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql: String
            if filterBundle != nil {
                sql = """
                SELECT embedding_blob
                FROM router_negative_examples
                WHERE app_bundle_id = ? OR app_bundle_id IS NULL
                ORDER BY created_at DESC, id DESC
                LIMIT ?;
                """
            } else {
                sql = """
                SELECT embedding_blob
                FROM router_negative_examples
                ORDER BY created_at DESC, id DESC
                LIMIT ?;
                """
            }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            if let filterBundle {
                sqlite3_bind_text(stmt, 1, filterBundle, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 2, Int32(limit))
            } else {
                sqlite3_bind_int(stmt, 1, Int32(limit))
            }
            var out: [[Float]] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let embedding = SpeakerProfile.decodeEmbedding(columnOptionalBlob(stmt, 0)), !embedding.isEmpty {
                    out.append(embedding)
                }
            }
            return out
        }
    }

    public func clearRouterNegativeExamples() throws {
        try exec("DELETE FROM router_negative_examples;")
    }

    // MARK: - Learned Action Aliases

    @discardableResult
    public func upsertActionAlias(
        query: String,
        tool: String,
        targetTitle: String,
        targetPath: String? = nil,
        appBundleId: String? = nil
    ) throws -> LearnedActionAlias {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedQuery = PartialMatchResolver.normalize(trimmedQuery)
        let queryNorm = normalizedQuery.isEmpty ? trimmedQuery.lowercased() : normalizedQuery
        let trimmedTool = tool.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = targetTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedPath = targetPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String? = (cleanedPath?.isEmpty == false) ? cleanedPath : nil
        let cleanedBundle = appBundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundle: String? = (cleanedBundle?.isEmpty == false) ? cleanedBundle : nil
        let now = Date().timeIntervalSince1970

        return try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }

            // Handle NULL app_bundle_id uniqueness explicitly since SQLite UNIQUE treats NULLs as distinct.
            let selectSQL = """
            SELECT id, confirm_count, created_at
            FROM learned_action_aliases
            WHERE query_norm = ? AND tool = ? AND ((? IS NULL AND app_bundle_id IS NULL) OR app_bundle_id = ?)
            LIMIT 1;
            """
            var existingId: Int64?
            var existingCount = 0
            var existingCreated = now

            var selStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, selectSQL, -1, &selStmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(selStmt) }
            sqlite3_bind_text(selStmt, 1, queryNorm, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(selStmt, 2, trimmedTool, -1, SQLITE_TRANSIENT)
            bindOptionalText(selStmt, 3, bundle)
            bindOptionalText(selStmt, 4, bundle)

            if sqlite3_step(selStmt) == SQLITE_ROW {
                existingId = sqlite3_column_int64(selStmt, 0)
                existingCount = Int(sqlite3_column_int(selStmt, 1))
                existingCreated = sqlite3_column_double(selStmt, 2)
            }

            if let id = existingId {
                let newCount = existingCount + 1
                let updateSQL = """
                UPDATE learned_action_aliases
                SET query = ?, target_title = ?, target_path = ?, confirm_count = confirm_count + 1, updated_at = ?
                WHERE id = ?;
                """
                var uStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, updateSQL, -1, &uStmt, nil) == SQLITE_OK else {
                    throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
                }
                defer { sqlite3_finalize(uStmt) }
                sqlite3_bind_text(uStmt, 1, trimmedQuery, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(uStmt, 2, trimmedTitle, -1, SQLITE_TRANSIENT)
                bindOptionalText(uStmt, 3, path)
                sqlite3_bind_double(uStmt, 4, now)
                sqlite3_bind_int64(uStmt, 5, id)
                guard sqlite3_step(uStmt) == SQLITE_DONE else {
                    throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
                }
                return LearnedActionAlias(
                    id: id,
                    query: trimmedQuery,
                    queryNorm: queryNorm,
                    tool: trimmedTool,
                    targetTitle: trimmedTitle,
                    targetPath: path,
                    appBundleId: bundle,
                    confirmCount: newCount,
                    createdAt: Date(timeIntervalSince1970: existingCreated),
                    updatedAt: Date(timeIntervalSince1970: now)
                )
            } else {
                let insertSQL = """
                INSERT INTO learned_action_aliases (
                    query, query_norm, tool, target_title, target_path, app_bundle_id, confirm_count, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, 1, ?, ?);
                """
                var iStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, insertSQL, -1, &iStmt, nil) == SQLITE_OK else {
                    throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
                }
                defer { sqlite3_finalize(iStmt) }
                sqlite3_bind_text(iStmt, 1, trimmedQuery, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(iStmt, 2, queryNorm, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(iStmt, 3, trimmedTool, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(iStmt, 4, trimmedTitle, -1, SQLITE_TRANSIENT)
                bindOptionalText(iStmt, 5, path)
                bindOptionalText(iStmt, 6, bundle)
                sqlite3_bind_double(iStmt, 7, now)
                sqlite3_bind_double(iStmt, 8, now)
                guard sqlite3_step(iStmt) == SQLITE_DONE else {
                    throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
                }
                return LearnedActionAlias(
                    id: sqlite3_last_insert_rowid(db),
                    query: trimmedQuery,
                    queryNorm: queryNorm,
                    tool: trimmedTool,
                    targetTitle: trimmedTitle,
                    targetPath: path,
                    appBundleId: bundle,
                    confirmCount: 1,
                    createdAt: Date(timeIntervalSince1970: now),
                    updatedAt: Date(timeIntervalSince1970: now)
                )
            }
        }
    }

    public func fetchActionAliases(appBundleId: String? = nil, limit: Int = 200) throws -> [LearnedActionAlias] {
        let cleanedBundle = appBundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let filterBundle: String? = (cleanedBundle?.isEmpty == false) ? cleanedBundle : nil

        return try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            let sql: String
            if filterBundle != nil {
                sql = """
                SELECT id, query, query_norm, tool, target_title, target_path, app_bundle_id, confirm_count, created_at, updated_at
                FROM learned_action_aliases
                WHERE app_bundle_id = ? OR app_bundle_id IS NULL
                ORDER BY (CASE WHEN app_bundle_id = ? THEN 1 ELSE 0 END) DESC, confirm_count DESC, updated_at DESC, id DESC
                LIMIT ?;
                """
            } else {
                sql = """
                SELECT id, query, query_norm, tool, target_title, target_path, app_bundle_id, confirm_count, created_at, updated_at
                FROM learned_action_aliases
                ORDER BY confirm_count DESC, updated_at DESC, id DESC
                LIMIT ?;
                """
            }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            if let filterBundle {
                sqlite3_bind_text(stmt, 1, filterBundle, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, filterBundle, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 3, Int32(limit))
            } else {
                sqlite3_bind_int(stmt, 1, Int32(limit))
            }

            var out: [LearnedActionAlias] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(readActionAliasRow(stmt))
            }
            return out
        }
    }

    public func findActionAlias(
        query: String,
        appBundleId: String? = nil,
        tool: String? = nil
    ) throws -> LearnedActionAlias? {
        let queryNorm = PartialMatchResolver.normalize(query)
        guard !queryNorm.isEmpty else { return nil }

        let cleanedBundle = appBundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let filterBundle: String? = (cleanedBundle?.isEmpty == false) ? cleanedBundle : nil
        let cleanedTool = tool?.trimmingCharacters(in: .whitespacesAndNewlines)
        let filterTool: String? = (cleanedTool?.isEmpty == false) ? cleanedTool : nil

        return try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }

            var clauses = ["query_norm = ?"]
            if filterTool != nil {
                clauses.append("tool = ?")
            }
            if filterBundle != nil {
                clauses.append("(app_bundle_id = ? OR app_bundle_id IS NULL)")
            } else {
                clauses.append("app_bundle_id IS NULL")
            }

            let orderClause = filterBundle != nil
                ? "ORDER BY (CASE WHEN app_bundle_id = ? THEN 1 ELSE 0 END) DESC, confirm_count DESC, updated_at DESC, id DESC"
                : "ORDER BY confirm_count DESC, updated_at DESC, id DESC"

            let sql = """
            SELECT id, query, query_norm, tool, target_title, target_path, app_bundle_id, confirm_count, created_at, updated_at
            FROM learned_action_aliases
            WHERE \(clauses.joined(separator: " AND "))
            \(orderClause)
            LIMIT 1;
            """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }

            var paramIndex: Int32 = 1
            sqlite3_bind_text(stmt, paramIndex, queryNorm, -1, SQLITE_TRANSIENT)
            paramIndex += 1
            if let filterTool {
                sqlite3_bind_text(stmt, paramIndex, filterTool, -1, SQLITE_TRANSIENT)
                paramIndex += 1
            }
            if let filterBundle {
                sqlite3_bind_text(stmt, paramIndex, filterBundle, -1, SQLITE_TRANSIENT)
                paramIndex += 1
                sqlite3_bind_text(stmt, paramIndex, filterBundle, -1, SQLITE_TRANSIENT)
            }

            guard sqlite3_step(stmt) == SQLITE_ROW else {
                return nil
            }
            return readActionAliasRow(stmt)
        }
    }

    public func deleteActionAlias(id: Int64) throws {
        try queue.sync {
            guard let db else { throw DatabaseError.execFailed("DB closed") }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM learned_action_aliases WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            _ = sqlite3_step(stmt)
        }
    }

    public func clearActionAliases() throws {
        try exec("DELETE FROM learned_action_aliases;")
    }

    private func readActionAliasRow(_ stmt: OpaquePointer?) -> LearnedActionAlias {
        LearnedActionAlias(
            id: sqlite3_column_int64(stmt, 0),
            query: columnString(stmt, 1),
            queryNorm: columnString(stmt, 2),
            tool: columnString(stmt, 3),
            targetTitle: columnString(stmt, 4),
            targetPath: columnOptionalString(stmt, 5),
            appBundleId: columnOptionalString(stmt, 6),
            confirmCount: Int(sqlite3_column_int(stmt, 7)),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9))
        )
    }

    // MARK: - SQLite FTS5 Instant Search

    private func setupFTS5() {
        queue.sync {
            guard let db else { return }
            let ddl = """
            CREATE VIRTUAL TABLE IF NOT EXISTS meetings_fts USING fts5(
                meeting_id UNINDEXED,
                title,
                context_hint,
                summary_md,
                tokenize='unicode61'
            );
            CREATE VIRTUAL TABLE IF NOT EXISTS meeting_segments_fts USING fts5(
                segment_id UNINDEXED,
                meeting_id UNINDEXED,
                speaker_label,
                content,
                tokenize='unicode61'
            );
            CREATE VIRTUAL TABLE IF NOT EXISTS dictations_fts USING fts5(
                dictation_id UNINDEXED,
                title,
                content,
                app_name,
                tokenize='unicode61'
            );
            """
            guard sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK else {
                ftsEnabled = false
                return
            }
            ftsEnabled = true

            // Auto-backfill if an FTS table is empty while its source table has rows.
            if scalarIntLocked(db: db, sql: "SELECT COUNT(*) FROM meetings_fts;") == 0,
               scalarIntLocked(db: db, sql: "SELECT COUNT(*) FROM meetings;") > 0 {
                _ = sqlite3_exec(db, """
                    INSERT INTO meetings_fts(meeting_id, title, context_hint, summary_md)
                    SELECT id, title, context_hint, summary_md FROM meetings;
                    """, nil, nil, nil)
            }
            if scalarIntLocked(db: db, sql: "SELECT COUNT(*) FROM meeting_segments_fts;") == 0,
               scalarIntLocked(db: db, sql: "SELECT COUNT(*) FROM meeting_segments;") > 0 {
                _ = sqlite3_exec(db, """
                    INSERT INTO meeting_segments_fts(segment_id, meeting_id, speaker_label, content)
                    SELECT id, meeting_id, speaker_label, COALESCE(NULLIF(TRIM(edited_text), ''), raw_text)
                    FROM meeting_segments;
                    """, nil, nil, nil)
            }
            if scalarIntLocked(db: db, sql: "SELECT COUNT(*) FROM dictations_fts;") == 0,
               scalarIntLocked(db: db, sql: "SELECT COUNT(*) FROM dictations;") > 0 {
                _ = sqlite3_exec(db, """
                    INSERT INTO dictations_fts(dictation_id, title, content, app_name)
                    SELECT id, title, COALESCE(NULLIF(TRIM(edited_text), ''), final_text, raw_text), COALESCE(app_name, '')
                    FROM dictations;
                    """, nil, nil, nil)
            }
        }
    }

    public func rebuildFTSIndexes() {
        queue.sync {
            guard let db, ftsEnabled else { return }
            let sql = """
            BEGIN IMMEDIATE;
            DELETE FROM meetings_fts;
            INSERT INTO meetings_fts(meeting_id, title, context_hint, summary_md)
            SELECT id, title, context_hint, summary_md FROM meetings;

            DELETE FROM meeting_segments_fts;
            INSERT INTO meeting_segments_fts(segment_id, meeting_id, speaker_label, content)
            SELECT id, meeting_id, speaker_label, COALESCE(NULLIF(TRIM(edited_text), ''), raw_text)
            FROM meeting_segments;

            DELETE FROM dictations_fts;
            INSERT INTO dictations_fts(dictation_id, title, content, app_name)
            SELECT id, title, COALESCE(NULLIF(TRIM(edited_text), ''), final_text, raw_text), COALESCE(app_name, '')
            FROM dictations;
            COMMIT;
            """
            if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
                _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            }
        }
    }

    private func syncMeetingFTSLocked(db: OpaquePointer, meetingId: Int64) {
        guard ftsEnabled else { return }
        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM meetings_fts WHERE meeting_id = ?;", -1, &delStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(delStmt) }
            sqlite3_bind_int64(delStmt, 1, meetingId)
            _ = sqlite3_step(delStmt)
        }
        var insStmt: OpaquePointer?
        let insSQL = """
        INSERT INTO meetings_fts(meeting_id, title, context_hint, summary_md)
        SELECT id, title, context_hint, summary_md FROM meetings WHERE id = ?;
        """
        if sqlite3_prepare_v2(db, insSQL, -1, &insStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(insStmt) }
            sqlite3_bind_int64(insStmt, 1, meetingId)
            _ = sqlite3_step(insStmt)
        }
    }

    private func deleteMeetingFTSLocked(db: OpaquePointer, meetingId: Int64) {
        guard ftsEnabled else { return }
        var delMeetingStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM meetings_fts WHERE meeting_id = ?;", -1, &delMeetingStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(delMeetingStmt) }
            sqlite3_bind_int64(delMeetingStmt, 1, meetingId)
            _ = sqlite3_step(delMeetingStmt)
        }
        deleteMeetingSegmentsFTSLocked(db: db, meetingId: meetingId)
    }

    private func deleteMeetingSegmentsFTSLocked(db: OpaquePointer, meetingId: Int64) {
        guard ftsEnabled else { return }
        var delSegStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM meeting_segments_fts WHERE meeting_id = ?;", -1, &delSegStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(delSegStmt) }
            sqlite3_bind_int64(delSegStmt, 1, meetingId)
            _ = sqlite3_step(delSegStmt)
        }
    }

    private func syncSegmentFTSLocked(db: OpaquePointer, segmentId: Int64) {
        guard ftsEnabled else { return }
        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM meeting_segments_fts WHERE segment_id = ?;", -1, &delStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(delStmt) }
            sqlite3_bind_int64(delStmt, 1, segmentId)
            _ = sqlite3_step(delStmt)
        }
        var insStmt: OpaquePointer?
        let insSQL = """
        INSERT INTO meeting_segments_fts(segment_id, meeting_id, speaker_label, content)
        SELECT id, meeting_id, speaker_label, COALESCE(NULLIF(TRIM(edited_text), ''), raw_text)
        FROM meeting_segments WHERE id = ?;
        """
        if sqlite3_prepare_v2(db, insSQL, -1, &insStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(insStmt) }
            sqlite3_bind_int64(insStmt, 1, segmentId)
            _ = sqlite3_step(insStmt)
        }
    }

    private func syncMeetingSegmentsFTSForMeetingLocked(db: OpaquePointer, meetingId: Int64) {
        guard ftsEnabled else { return }
        deleteMeetingSegmentsFTSLocked(db: db, meetingId: meetingId)
        var insStmt: OpaquePointer?
        let insSQL = """
        INSERT INTO meeting_segments_fts(segment_id, meeting_id, speaker_label, content)
        SELECT id, meeting_id, speaker_label, COALESCE(NULLIF(TRIM(edited_text), ''), raw_text)
        FROM meeting_segments WHERE meeting_id = ?;
        """
        if sqlite3_prepare_v2(db, insSQL, -1, &insStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(insStmt) }
            sqlite3_bind_int64(insStmt, 1, meetingId)
            _ = sqlite3_step(insStmt)
        }
    }

    private func syncDictationFTSLocked(db: OpaquePointer, dictationId: Int64) {
        guard ftsEnabled else { return }
        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM dictations_fts WHERE dictation_id = ?;", -1, &delStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(delStmt) }
            sqlite3_bind_int64(delStmt, 1, dictationId)
            _ = sqlite3_step(delStmt)
        }
        var insStmt: OpaquePointer?
        let insSQL = """
        INSERT INTO dictations_fts(dictation_id, title, content, app_name)
        SELECT id, title, COALESCE(NULLIF(TRIM(edited_text), ''), final_text, raw_text), COALESCE(app_name, '')
        FROM dictations WHERE id = ?;
        """
        if sqlite3_prepare_v2(db, insSQL, -1, &insStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(insStmt) }
            sqlite3_bind_int64(insStmt, 1, dictationId)
            _ = sqlite3_step(insStmt)
        }
    }

    private func deleteDictationFTSLocked(db: OpaquePointer, dictationId: Int64) {
        guard ftsEnabled else { return }
        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM dictations_fts WHERE dictation_id = ?;", -1, &delStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(delStmt) }
            sqlite3_bind_int64(delStmt, 1, dictationId)
            _ = sqlite3_step(delStmt)
        }
    }

    public static func buildFTS5Query(_ raw: String) -> String? {
        var tokens: [String] = []
        var current = ""
        for scalar in raw.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        let cleaned = tokens
            .map { $0.replacingOccurrences(of: "\"", with: "") }
            .filter { !$0.isEmpty }
            .prefix(12)
        guard !cleaned.isEmpty else { return nil }
        return cleaned.map { "\"\($0)\"*" }.joined(separator: " ")
    }

    public func searchFTS(query: String, limit: Int = 40) -> [FTSSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }

        return queue.sync {
            guard let db else { return [] }
            guard ftsEnabled, let ftsQuery = Self.buildFTS5Query(trimmed) else {
                return searchFallbackLikeLocked(db: db, query: trimmed, limit: limit)
            }

            var hits: [FTSSearchHit] = []
            let perTableLimit = Int32(max(10, limit))

            // 1. Meetings FTS
            let meetingsSQL = """
            SELECT meetings_fts.meeting_id,
                   m.title,
                   snippet(meetings_fts, -1, '«', '»', '…', 18) AS snip,
                   bm25(meetings_fts) AS rank,
                   m.summary_md,
                   m.context_hint
            FROM meetings_fts
            JOIN meetings m ON m.id = meetings_fts.meeting_id
            WHERE meetings_fts MATCH ?
            ORDER BY rank ASC
            LIMIT ?;
            """
            var mStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, meetingsSQL, -1, &mStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(mStmt) }
                sqlite3_bind_text(mStmt, 1, ftsQuery, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(mStmt, 2, perTableLimit)
                while sqlite3_step(mStmt) == SQLITE_ROW {
                    let meetingId = sqlite3_column_int64(mStmt, 0)
                    let title = columnString(mStmt, 1)
                    let rawSnip = columnString(mStmt, 2).trimmingCharacters(in: .whitespacesAndNewlines)
                    let rank = sqlite3_column_double(mStmt, 3)
                    let fallback = columnString(mStmt, 4).isEmpty ? columnString(mStmt, 5) : columnString(mStmt, 4)
                    let snippet = rawSnip.isEmpty ? String(fallback.prefix(140)) : rawSnip
                    hits.append(FTSSearchHit(
                        kind: .meeting,
                        recordId: meetingId,
                        parentMeetingId: meetingId,
                        title: title,
                        snippet: snippet,
                        rank: rank
                    ))
                }
            }

            // 2. Meeting Segments FTS
            let segmentsSQL = """
            SELECT meeting_segments_fts.segment_id,
                   meeting_segments_fts.meeting_id,
                   m.title,
                   meeting_segments_fts.speaker_label,
                   snippet(meeting_segments_fts, 3, '«', '»', '…', 18) AS content_snip,
                   snippet(meeting_segments_fts, -1, '«', '»', '…', 18) AS any_snip,
                   bm25(meeting_segments_fts) AS rank
            FROM meeting_segments_fts
            JOIN meetings m ON m.id = meeting_segments_fts.meeting_id
            WHERE meeting_segments_fts MATCH ?
            ORDER BY rank ASC
            LIMIT ?;
            """
            var sStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, segmentsSQL, -1, &sStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(sStmt) }
                sqlite3_bind_text(sStmt, 1, ftsQuery, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(sStmt, 2, perTableLimit)
                while sqlite3_step(sStmt) == SQLITE_ROW {
                    let segId = sqlite3_column_int64(sStmt, 0)
                    let meetingId = sqlite3_column_int64(sStmt, 1)
                    let meetingTitle = columnString(sStmt, 2)
                    let speaker = columnString(sStmt, 3).trimmingCharacters(in: .whitespacesAndNewlines)
                    let contentSnip = columnString(sStmt, 4).trimmingCharacters(in: .whitespacesAndNewlines)
                    let anySnip = columnString(sStmt, 5).trimmingCharacters(in: .whitespacesAndNewlines)
                    let rank = sqlite3_column_double(sStmt, 6)
                    let chosenSnip = !contentSnip.isEmpty ? contentSnip : anySnip
                    let formattedSnip: String
                    if !speaker.isEmpty && !chosenSnip.hasPrefix(speaker) && !chosenSnip.hasPrefix("«\(speaker)") {
                        formattedSnip = "\(speaker): \(chosenSnip)"
                    } else {
                        formattedSnip = chosenSnip
                    }
                    hits.append(FTSSearchHit(
                        kind: .segment,
                        recordId: segId,
                        parentMeetingId: meetingId,
                        title: meetingTitle,
                        snippet: formattedSnip,
                        rank: rank
                    ))
                }
            }

            // 3. Dictations FTS
            let dictationsSQL = """
            SELECT dictations_fts.dictation_id,
                   d.title,
                   COALESCE(d.app_name, ''),
                   snippet(dictations_fts, -1, '«', '»', '…', 18) AS snip,
                   bm25(dictations_fts) AS rank
            FROM dictations_fts
            JOIN dictations d ON d.id = dictations_fts.dictation_id
            WHERE dictations_fts MATCH ?
            ORDER BY rank ASC
            LIMIT ?;
            """
            var dStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, dictationsSQL, -1, &dStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(dStmt) }
                sqlite3_bind_text(dStmt, 1, ftsQuery, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(dStmt, 2, perTableLimit)
                while sqlite3_step(dStmt) == SQLITE_ROW {
                    let dictId = sqlite3_column_int64(dStmt, 0)
                    let rawTitle = columnString(dStmt, 1).trimmingCharacters(in: .whitespacesAndNewlines)
                    let appName = columnString(dStmt, 2).trimmingCharacters(in: .whitespacesAndNewlines)
                    let rawSnip = columnString(dStmt, 3).trimmingCharacters(in: .whitespacesAndNewlines)
                    let rank = sqlite3_column_double(dStmt, 4)
                    let displayTitle = !rawTitle.isEmpty ? rawTitle : (!appName.isEmpty ? appName : "Dictation")
                    hits.append(FTSSearchHit(
                        kind: .dictation,
                        recordId: dictId,
                        parentMeetingId: nil,
                        title: displayTitle,
                        snippet: rawSnip,
                        rank: rank
                    ))
                }
            }

            hits.sort { lhs, rhs in
                if lhs.rank != rhs.rank {
                    return lhs.rank < rhs.rank
                }
                return lhs.recordId > rhs.recordId
            }
            return Array(hits.prefix(limit))
        }
    }

    private func searchFallbackLikeLocked(db: OpaquePointer, query: String, limit: Int) -> [FTSSearchHit] {
        let pattern = "%\(query)%"
        let perTableLimit = Int32(max(10, limit))
        var hits: [FTSSearchHit] = []

        var mStmt: OpaquePointer?
        let mSQL = "SELECT id, title, COALESCE(NULLIF(summary_md, ''), context_hint, title) FROM meetings WHERE title LIKE ? OR context_hint LIKE ? OR summary_md LIKE ? ORDER BY started_at DESC LIMIT ?;"
        if sqlite3_prepare_v2(db, mSQL, -1, &mStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(mStmt) }
            for i in 1...3 { sqlite3_bind_text(mStmt, Int32(i), pattern, -1, SQLITE_TRANSIENT) }
            sqlite3_bind_int(mStmt, 4, perTableLimit)
            while sqlite3_step(mStmt) == SQLITE_ROW {
                let id = sqlite3_column_int64(mStmt, 0)
                hits.append(FTSSearchHit(
                    kind: .meeting,
                    recordId: id,
                    parentMeetingId: id,
                    title: columnString(mStmt, 1),
                    snippet: String(columnString(mStmt, 2).prefix(140)),
                    rank: -1.0
                ))
            }
        }

        var sStmt: OpaquePointer?
        let sSQL = """
        SELECT s.id, s.meeting_id, m.title, s.speaker_label, COALESCE(NULLIF(TRIM(s.edited_text), ''), s.raw_text)
        FROM meeting_segments s
        JOIN meetings m ON m.id = s.meeting_id
        WHERE s.speaker_label LIKE ? OR s.raw_text LIKE ? OR s.edited_text LIKE ?
        ORDER BY s.created_at DESC
        LIMIT ?;
        """
        if sqlite3_prepare_v2(db, sSQL, -1, &sStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(sStmt) }
            for i in 1...3 { sqlite3_bind_text(sStmt, Int32(i), pattern, -1, SQLITE_TRANSIENT) }
            sqlite3_bind_int(sStmt, 4, perTableLimit)
            while sqlite3_step(sStmt) == SQLITE_ROW {
                let speaker = columnString(sStmt, 3)
                let content = String(columnString(sStmt, 4).prefix(140))
                hits.append(FTSSearchHit(
                    kind: .segment,
                    recordId: sqlite3_column_int64(sStmt, 0),
                    parentMeetingId: sqlite3_column_int64(sStmt, 1),
                    title: columnString(sStmt, 2),
                    snippet: speaker.isEmpty ? content : "\(speaker): \(content)",
                    rank: -0.5
                ))
            }
        }

        var dStmt: OpaquePointer?
        let dSQL = """
        SELECT id, title, COALESCE(NULLIF(TRIM(edited_text), ''), final_text, raw_text)
        FROM dictations
        WHERE title LIKE ? OR raw_text LIKE ? OR final_text LIKE ? OR edited_text LIKE ? OR app_name LIKE ?
        ORDER BY created_at DESC
        LIMIT ?;
        """
        if sqlite3_prepare_v2(db, dSQL, -1, &dStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(dStmt) }
            for i in 1...5 { sqlite3_bind_text(dStmt, Int32(i), pattern, -1, SQLITE_TRANSIENT) }
            sqlite3_bind_int(dStmt, 6, perTableLimit)
            while sqlite3_step(dStmt) == SQLITE_ROW {
                hits.append(FTSSearchHit(
                    kind: .dictation,
                    recordId: sqlite3_column_int64(dStmt, 0),
                    parentMeetingId: nil,
                    title: columnString(dStmt, 1),
                    snippet: String(columnString(dStmt, 2).prefix(140)),
                    rank: -0.25
                ))
            }
        }

        return Array(hits.prefix(limit))
    }

    // MARK: - Global Meetings Chat

    @discardableResult
    public func createGlobalChatThread(title: String = "New Question") -> GlobalChatThread {
        queue.sync {
            let now = Date()
            let ts = now.timeIntervalSince1970
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "New Question" : title
            guard let db else {
                return GlobalChatThread(id: 0, title: cleanTitle, createdAt: now, updatedAt: now)
            }
            let sql = "INSERT INTO global_chat_threads (title, created_at, updated_at) VALUES (?, ?, ?);"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                return GlobalChatThread(id: 0, title: cleanTitle, createdAt: now, updatedAt: now)
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, cleanTitle, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 2, ts)
            sqlite3_bind_double(stmt, 3, ts)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                return GlobalChatThread(id: 0, title: cleanTitle, createdAt: now, updatedAt: now)
            }
            return GlobalChatThread(
                id: sqlite3_last_insert_rowid(db),
                title: cleanTitle,
                createdAt: now,
                updatedAt: now
            )
        }
    }

    public func fetchGlobalChatThreads(limit: Int = 50) -> [GlobalChatThread] {
        queue.sync {
            guard let db else { return [] }
            let sql = """
            SELECT id, title, created_at, updated_at
            FROM global_chat_threads
            ORDER BY updated_at DESC, id DESC
            LIMIT ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
            var out: [GlobalChatThread] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(GlobalChatThread(
                    id: sqlite3_column_int64(stmt, 0),
                    title: columnString(stmt, 1),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
                ))
            }
            return out
        }
    }

    public func updateGlobalChatThreadTitle(id: Int64, title: String) {
        queue.sync {
            guard let db else { return }
            let sql = "UPDATE global_chat_threads SET title = ?, updated_at = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, title, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
            sqlite3_bind_int64(stmt, 3, id)
            _ = sqlite3_step(stmt)
        }
    }

    public func deleteGlobalChatThread(id: Int64) {
        queue.sync {
            guard let db else { return }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM global_chat_threads WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            _ = sqlite3_step(stmt)
        }
    }

    @discardableResult
    public func insertGlobalChatMessage(
        threadId: Int64,
        role: MeetingChatRole,
        text: String,
        citations: [GlobalChatCitation] = []
    ) -> GlobalChatMessage {
        queue.sync {
            let now = Date()
            let ts = now.timeIntervalSince1970
            let citationsJSON: String
            if citations.isEmpty {
                citationsJSON = "[]"
            } else if let data = try? JSONEncoder().encode(citations),
                      let str = String(data: data, encoding: .utf8) {
                citationsJSON = str
            } else {
                citationsJSON = "[]"
            }

            guard let db else {
                return GlobalChatMessage(id: 0, threadId: threadId, role: role, text: text, citations: citations, createdAt: now)
            }
            let sql = """
            INSERT INTO global_chat_messages (thread_id, role, text, citations_json, created_at)
            VALUES (?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                return GlobalChatMessage(id: 0, threadId: threadId, role: role, text: text, citations: citations, createdAt: now)
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, threadId)
            sqlite3_bind_text(stmt, 2, role.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, text, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, citationsJSON, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 5, ts)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                return GlobalChatMessage(id: 0, threadId: threadId, role: role, text: text, citations: citations, createdAt: now)
            }
            let insertedId = sqlite3_last_insert_rowid(db)

            var touchStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "UPDATE global_chat_threads SET updated_at = ? WHERE id = ?;", -1, &touchStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(touchStmt) }
                sqlite3_bind_double(touchStmt, 1, ts)
                sqlite3_bind_int64(touchStmt, 2, threadId)
                _ = sqlite3_step(touchStmt)
            }

            return GlobalChatMessage(
                id: insertedId,
                threadId: threadId,
                role: role,
                text: text,
                citations: citations,
                createdAt: now
            )
        }
    }

    public func fetchGlobalChatMessages(threadId: Int64) -> [GlobalChatMessage] {
        queue.sync {
            guard let db else { return [] }
            let sql = """
            SELECT id, thread_id, role, text, citations_json, created_at
            FROM global_chat_messages
            WHERE thread_id = ?
            ORDER BY id ASC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, threadId)
            let decoder = JSONDecoder()
            var out: [GlobalChatMessage] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let rawCitations = columnString(stmt, 4)
                let citations: [GlobalChatCitation]
                if let data = rawCitations.data(using: .utf8),
                   let decoded = try? decoder.decode([GlobalChatCitation].self, from: data) {
                    citations = decoded
                } else {
                    citations = []
                }
                out.append(GlobalChatMessage(
                    id: sqlite3_column_int64(stmt, 0),
                    threadId: sqlite3_column_int64(stmt, 1),
                    role: MeetingChatRole(rawValue: columnString(stmt, 2)) ?? .user,
                    text: columnString(stmt, 3),
                    citations: citations,
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
                ))
            }
            return out
        }
    }

    // MARK: - Learning Analytics

    public func fetchLearningAnalytics() -> LearningAnalyticsSnapshot {
        queue.sync {
            guard let db else { return LearningAnalyticsSnapshot() }

            let totalDictations = scalarIntLocked(db: db, sql: "SELECT COUNT(*) FROM dictations;")
            let manuallyEditedDictations = scalarIntLocked(
                db: db,
                sql: "SELECT COUNT(*) FROM dictations WHERE edited_text IS NOT NULL AND TRIM(edited_text) != '' AND TRIM(edited_text) != TRIM(final_text);"
            )
            let totalAutoCorrectionsApplied = scalarIntLocked(
                db: db,
                sql: "SELECT COALESCE(SUM(applied_corrections_count), 0) FROM dictations;"
            )
            let dictionaryTermsCount = scalarIntLocked(db: db, sql: "SELECT COUNT(*) FROM dictionary_terms;")
            let autoLearnedTermsCount = scalarIntLocked(
                db: db,
                sql: "SELECT COUNT(*) FROM dictionary_terms WHERE source != 'manual';"
            )
            let correctionRulesCount = scalarIntLocked(db: db, sql: "SELECT COUNT(*) FROM correction_pairs;")
            let totalRuleConfirmations = scalarIntLocked(
                db: db,
                sql: "SELECT COALESCE(SUM(confirm_count), 0) FROM correction_pairs;"
            )
            let learnedAliasesCount = scalarIntLocked(db: db, sql: "SELECT COUNT(*) FROM learned_action_aliases;")
            let speakerProfilesCount = scalarIntLocked(db: db, sql: "SELECT COUNT(*) FROM speaker_profiles;")

            var topReplacements: [CorrectionPair] = []
            let topSQL = """
            SELECT id, wrong_text, right_text, app_bundle_id, confirm_count, auto_apply, created_at, updated_at
            FROM correction_pairs
            ORDER BY confirm_count DESC, updated_at DESC
            LIMIT 10;
            """
            var topStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, topSQL, -1, &topStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(topStmt) }
                while sqlite3_step(topStmt) == SQLITE_ROW {
                    topReplacements.append(CorrectionPair(
                        id: sqlite3_column_int64(topStmt, 0),
                        wrongText: columnString(topStmt, 1),
                        rightText: columnString(topStmt, 2),
                        appBundleId: columnOptionalString(topStmt, 3),
                        confirmCount: Int(sqlite3_column_int(topStmt, 4)),
                        autoApply: sqlite3_column_int(topStmt, 5) != 0,
                        createdAt: Date(timeIntervalSince1970: sqlite3_column_double(topStmt, 6)),
                        updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(topStmt, 7))
                    ))
                }
            }

            var appBreakdown: [LearningAppBreakdown] = []
            let appSQL = """
            SELECT COALESCE(NULLIF(TRIM(app_name), ''), NULLIF(TRIM(app_bundle_id), ''), 'Unknown') AS app_label,
                   COUNT(*) AS dict_count,
                   COALESCE(SUM(applied_corrections_count), 0) AS corr_applied
            FROM dictations
            GROUP BY app_label
            ORDER BY dict_count DESC, corr_applied DESC, app_label ASC
            LIMIT 20;
            """
            var appStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, appSQL, -1, &appStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(appStmt) }
                while sqlite3_step(appStmt) == SQLITE_ROW {
                    appBreakdown.append(LearningAppBreakdown(
                        appName: columnString(appStmt, 0),
                        dictationsCount: Int(sqlite3_column_int(appStmt, 1)),
                        correctionsApplied: Int(sqlite3_column_int(appStmt, 2))
                    ))
                }
            }

            return LearningAnalyticsSnapshot(
                totalDictations: totalDictations,
                manuallyEditedDictations: manuallyEditedDictations,
                totalAutoCorrectionsApplied: totalAutoCorrectionsApplied,
                dictionaryTermsCount: dictionaryTermsCount,
                autoLearnedTermsCount: autoLearnedTermsCount,
                correctionRulesCount: correctionRulesCount,
                totalRuleConfirmations: totalRuleConfirmations,
                learnedAliasesCount: learnedAliasesCount,
                speakerProfilesCount: speakerProfilesCount,
                topReplacements: topReplacements,
                appBreakdown: appBreakdown
            )
        }
    }

    // MARK: - Knowledge Backup & Restore

    public func replaceAllKnowledge(
        terms: [DictionaryTerm],
        pairs: [CorrectionPair],
        aliases: [LearnedActionAlias],
        profiles: [SpeakerProfile]
    ) {
        queue.sync {
            guard let db else { return }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return }
            _ = sqlite3_exec(db, """
                DELETE FROM dictionary_terms;
                DELETE FROM correction_pairs;
                DELETE FROM learned_action_aliases;
                DELETE FROM speaker_profiles;
                """, nil, nil, nil)

            for term in terms {
                _ = upsertImportedTermLocked(db: db, term: term)
            }
            for pair in pairs {
                _ = upsertImportedCorrectionLocked(db: db, pair: pair)
            }
            for alias in aliases {
                _ = upsertImportedAliasLocked(db: db, alias: alias)
            }
            for profile in profiles {
                _ = upsertImportedSpeakerProfileLocked(db: db, profile: profile, blendExisting: false)
            }

            if sqlite3_exec(db, "COMMIT;", nil, nil, nil) != SQLITE_OK {
                _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            }
        }
    }

    @discardableResult
    public func mergeKnowledge(
        terms: [DictionaryTerm],
        pairs: [CorrectionPair],
        aliases: [LearnedActionAlias],
        profiles: [SpeakerProfile]
    ) -> (terms: Int, pairs: Int, aliases: Int, profiles: Int) {
        queue.sync {
            guard let db else { return (0, 0, 0, 0) }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return (0, 0, 0, 0) }

            var termsCount = 0
            for term in terms {
                if upsertImportedTermLocked(db: db, term: term) { termsCount += 1 }
            }
            var pairsCount = 0
            for pair in pairs {
                if upsertImportedCorrectionLocked(db: db, pair: pair) { pairsCount += 1 }
            }
            var aliasesCount = 0
            for alias in aliases {
                if upsertImportedAliasLocked(db: db, alias: alias) { aliasesCount += 1 }
            }
            var profilesCount = 0
            for profile in profiles {
                if upsertImportedSpeakerProfileLocked(db: db, profile: profile, blendExisting: true) { profilesCount += 1 }
            }

            if sqlite3_exec(db, "COMMIT;", nil, nil, nil) != SQLITE_OK {
                _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                return (0, 0, 0, 0)
            }
            return (termsCount, pairsCount, aliasesCount, profilesCount)
        }
    }

    private func upsertImportedTermLocked(db: OpaquePointer, term: DictionaryTerm) -> Bool {
        let trimmed = term.phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let norm = trimmed.lowercased()
        let cleanedBundle = term.appBundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundle: String? = (cleanedBundle?.isEmpty == false) ? cleanedBundle : nil
        let usage = max(1, term.usageCount)
        let createdTs = term.createdAt.timeIntervalSince1970
        let updatedTs = term.updatedAt.timeIntervalSince1970

        let selectSQL = bundle == nil
            ? "SELECT id, boost_score, usage_count, updated_at FROM dictionary_terms WHERE phrase_norm = ? AND app_bundle_id IS NULL LIMIT 1;"
            : "SELECT id, boost_score, usage_count, updated_at FROM dictionary_terms WHERE phrase_norm = ? AND app_bundle_id = ? LIMIT 1;"
        var selStmt: OpaquePointer?
        var existing: (id: Int64, boost: Double, usage: Int, updated: Double)?
        if sqlite3_prepare_v2(db, selectSQL, -1, &selStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(selStmt) }
            sqlite3_bind_text(selStmt, 1, norm, -1, SQLITE_TRANSIENT)
            if let bundle { sqlite3_bind_text(selStmt, 2, bundle, -1, SQLITE_TRANSIENT) }
            if sqlite3_step(selStmt) == SQLITE_ROW {
                existing = (
                    sqlite3_column_int64(selStmt, 0),
                    sqlite3_column_double(selStmt, 1),
                    Int(sqlite3_column_int(selStmt, 2)),
                    sqlite3_column_double(selStmt, 3)
                )
            }
        }

        if let existing {
            let upd = "UPDATE dictionary_terms SET phrase = ?, boost_score = ?, usage_count = ?, source = ?, updated_at = ? WHERE id = ?;"
            var uStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, upd, -1, &uStmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(uStmt) }
            sqlite3_bind_text(uStmt, 1, trimmed, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(uStmt, 2, max(existing.boost, term.boostScore))
            sqlite3_bind_int(uStmt, 3, Int32(max(existing.usage, usage)))
            sqlite3_bind_text(uStmt, 4, term.source.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(uStmt, 5, max(existing.updated, updatedTs))
            sqlite3_bind_int64(uStmt, 6, existing.id)
            return sqlite3_step(uStmt) == SQLITE_DONE
        } else {
            let ins = """
            INSERT INTO dictionary_terms (phrase, phrase_norm, app_bundle_id, boost_score, usage_count, source, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """
            var iStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, ins, -1, &iStmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(iStmt) }
            sqlite3_bind_text(iStmt, 1, trimmed, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(iStmt, 2, norm, -1, SQLITE_TRANSIENT)
            bindOptionalText(iStmt, 3, bundle)
            sqlite3_bind_double(iStmt, 4, term.boostScore)
            sqlite3_bind_int(iStmt, 5, Int32(usage))
            sqlite3_bind_text(iStmt, 6, term.source.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(iStmt, 7, createdTs)
            sqlite3_bind_double(iStmt, 8, updatedTs)
            return sqlite3_step(iStmt) == SQLITE_DONE
        }
    }

    private func upsertImportedCorrectionLocked(db: OpaquePointer, pair: CorrectionPair) -> Bool {
        let wrong = pair.wrongText.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = pair.rightText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wrong.isEmpty, !right.isEmpty else { return false }
        let norm = wrong.lowercased()
        let cleanedBundle = pair.appBundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundle: String? = (cleanedBundle?.isEmpty == false) ? cleanedBundle : nil
        let confirms = max(1, pair.confirmCount)
        let createdTs = pair.createdAt.timeIntervalSince1970
        let updatedTs = pair.updatedAt.timeIntervalSince1970

        let selectSQL = bundle == nil
            ? "SELECT id, confirm_count, updated_at FROM correction_pairs WHERE wrong_norm = ? AND app_bundle_id IS NULL LIMIT 1;"
            : "SELECT id, confirm_count, updated_at FROM correction_pairs WHERE wrong_norm = ? AND app_bundle_id = ? LIMIT 1;"
        var selStmt: OpaquePointer?
        var existing: (id: Int64, confirms: Int, updated: Double)?
        if sqlite3_prepare_v2(db, selectSQL, -1, &selStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(selStmt) }
            sqlite3_bind_text(selStmt, 1, norm, -1, SQLITE_TRANSIENT)
            if let bundle { sqlite3_bind_text(selStmt, 2, bundle, -1, SQLITE_TRANSIENT) }
            if sqlite3_step(selStmt) == SQLITE_ROW {
                existing = (
                    sqlite3_column_int64(selStmt, 0),
                    Int(sqlite3_column_int(selStmt, 1)),
                    sqlite3_column_double(selStmt, 2)
                )
            }
        }

        if let existing {
            let upd = "UPDATE correction_pairs SET wrong_text = ?, right_text = ?, confirm_count = ?, auto_apply = ?, updated_at = ? WHERE id = ?;"
            var uStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, upd, -1, &uStmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(uStmt) }
            sqlite3_bind_text(uStmt, 1, wrong, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(uStmt, 2, right, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(uStmt, 3, Int32(max(existing.confirms, confirms)))
            sqlite3_bind_int(uStmt, 4, pair.autoApply ? 1 : 0)
            sqlite3_bind_double(uStmt, 5, max(existing.updated, updatedTs))
            sqlite3_bind_int64(uStmt, 6, existing.id)
            return sqlite3_step(uStmt) == SQLITE_DONE
        } else {
            let ins = """
            INSERT INTO correction_pairs (wrong_text, wrong_norm, right_text, app_bundle_id, confirm_count, auto_apply, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """
            var iStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, ins, -1, &iStmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(iStmt) }
            sqlite3_bind_text(iStmt, 1, wrong, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(iStmt, 2, norm, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(iStmt, 3, right, -1, SQLITE_TRANSIENT)
            bindOptionalText(iStmt, 4, bundle)
            sqlite3_bind_int(iStmt, 5, Int32(confirms))
            sqlite3_bind_int(iStmt, 6, pair.autoApply ? 1 : 0)
            sqlite3_bind_double(iStmt, 7, createdTs)
            sqlite3_bind_double(iStmt, 8, updatedTs)
            return sqlite3_step(iStmt) == SQLITE_DONE
        }
    }

    private func upsertImportedAliasLocked(db: OpaquePointer, alias: LearnedActionAlias) -> Bool {
        let trimmedQuery = alias.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTool = alias.tool.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = alias.targetTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty, !trimmedTool.isEmpty, !trimmedTitle.isEmpty else { return false }

        let fallbackNorm = PartialMatchResolver.normalize(trimmedQuery)
        let queryNorm = !alias.queryNorm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? alias.queryNorm.trimmingCharacters(in: .whitespacesAndNewlines)
            : (fallbackNorm.isEmpty ? trimmedQuery.lowercased() : fallbackNorm)
        let cleanedPath = alias.targetPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String? = (cleanedPath?.isEmpty == false) ? cleanedPath : nil
        let cleanedBundle = alias.appBundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundle: String? = (cleanedBundle?.isEmpty == false) ? cleanedBundle : nil
        let confirms = max(1, alias.confirmCount)
        let createdTs = alias.createdAt.timeIntervalSince1970
        let updatedTs = alias.updatedAt.timeIntervalSince1970

        let selectSQL = """
        SELECT id, confirm_count, updated_at
        FROM learned_action_aliases
        WHERE query_norm = ? AND tool = ? AND ((? IS NULL AND app_bundle_id IS NULL) OR app_bundle_id = ?)
        LIMIT 1;
        """
        var selStmt: OpaquePointer?
        var existing: (id: Int64, confirms: Int, updated: Double)?
        if sqlite3_prepare_v2(db, selectSQL, -1, &selStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(selStmt) }
            sqlite3_bind_text(selStmt, 1, queryNorm, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(selStmt, 2, trimmedTool, -1, SQLITE_TRANSIENT)
            bindOptionalText(selStmt, 3, bundle)
            bindOptionalText(selStmt, 4, bundle)
            if sqlite3_step(selStmt) == SQLITE_ROW {
                existing = (
                    sqlite3_column_int64(selStmt, 0),
                    Int(sqlite3_column_int(selStmt, 1)),
                    sqlite3_column_double(selStmt, 2)
                )
            }
        }

        if let existing {
            let upd = "UPDATE learned_action_aliases SET query = ?, target_title = ?, target_path = ?, confirm_count = ?, updated_at = ? WHERE id = ?;"
            var uStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, upd, -1, &uStmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(uStmt) }
            sqlite3_bind_text(uStmt, 1, trimmedQuery, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(uStmt, 2, trimmedTitle, -1, SQLITE_TRANSIENT)
            bindOptionalText(uStmt, 3, path)
            sqlite3_bind_int(uStmt, 4, Int32(max(existing.confirms, confirms)))
            sqlite3_bind_double(uStmt, 5, max(existing.updated, updatedTs))
            sqlite3_bind_int64(uStmt, 6, existing.id)
            return sqlite3_step(uStmt) == SQLITE_DONE
        } else {
            let ins = """
            INSERT INTO learned_action_aliases (
                query, query_norm, tool, target_title, target_path, app_bundle_id, confirm_count, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            var iStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, ins, -1, &iStmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(iStmt) }
            sqlite3_bind_text(iStmt, 1, trimmedQuery, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(iStmt, 2, queryNorm, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(iStmt, 3, trimmedTool, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(iStmt, 4, trimmedTitle, -1, SQLITE_TRANSIENT)
            bindOptionalText(iStmt, 5, path)
            bindOptionalText(iStmt, 6, bundle)
            sqlite3_bind_int(iStmt, 7, Int32(confirms))
            sqlite3_bind_double(iStmt, 8, createdTs)
            sqlite3_bind_double(iStmt, 9, updatedTs)
            return sqlite3_step(iStmt) == SQLITE_DONE
        }
    }

    private func upsertImportedSpeakerProfileLocked(db: OpaquePointer, profile: SpeakerProfile, blendExisting: Bool) -> Bool {
        let trimmed = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !profile.centroid.isEmpty else { return false }
        let norm = trimmed.lowercased()
        let samples = max(1, profile.sampleCount)
        let createdTs = profile.createdAt.timeIntervalSince1970
        let updatedTs = profile.updatedAt.timeIntervalSince1970

        var existing: (id: Int64, centroid: [Float], count: Int, notes: String, updated: Double)?
        var selStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT id, centroid_blob, sample_count, notes, updated_at FROM speaker_profiles WHERE name_norm = ? LIMIT 1;", -1, &selStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(selStmt) }
            sqlite3_bind_text(selStmt, 1, norm, -1, SQLITE_TRANSIENT)
            if sqlite3_step(selStmt) == SQLITE_ROW {
                existing = (
                    sqlite3_column_int64(selStmt, 0),
                    SpeakerProfile.decodeEmbedding(columnOptionalBlob(selStmt, 1)) ?? [],
                    Int(sqlite3_column_int(selStmt, 2)),
                    columnString(selStmt, 3),
                    sqlite3_column_double(selStmt, 4)
                )
            }
        }

        if let existing {
            let finalCentroid: [Float]
            let finalCount: Int
            if blendExisting, !existing.centroid.isEmpty, existing.centroid.count == profile.centroid.count {
                // Weighted centroid merge by sample counts
                let w1 = Float(max(1, existing.count))
                let w2 = Float(samples)
                var sum = [Float](repeating: 0, count: existing.centroid.count)
                for i in 0..<sum.count {
                    sum[i] = existing.centroid[i] * w1 + profile.centroid[i] * w2
                }
                let normVal = sqrt(sum.reduce(0) { $0 + $1 * $1 })
                finalCentroid = normVal > 1e-6 ? sum.map { $0 / normVal } : profile.centroid
                finalCount = existing.count + samples
            } else {
                finalCentroid = profile.centroid
                finalCount = max(existing.count, samples)
            }
            let mergedNotes = profile.notes.isEmpty ? existing.notes : profile.notes
            let upd = "UPDATE speaker_profiles SET name = ?, centroid_blob = ?, sample_count = ?, notes = ?, updated_at = ? WHERE id = ?;"
            var uStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, upd, -1, &uStmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(uStmt) }
            sqlite3_bind_text(uStmt, 1, trimmed, -1, SQLITE_TRANSIENT)
            bindOptionalBlob(uStmt, 2, SpeakerProfile.encodeEmbedding(finalCentroid))
            sqlite3_bind_int(uStmt, 3, Int32(finalCount))
            sqlite3_bind_text(uStmt, 4, mergedNotes, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(uStmt, 5, max(existing.updated, updatedTs))
            sqlite3_bind_int64(uStmt, 6, existing.id)
            return sqlite3_step(uStmt) == SQLITE_DONE
        } else {
            let ins = """
            INSERT INTO speaker_profiles (name, name_norm, centroid_blob, sample_count, notes, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?);
            """
            var iStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, ins, -1, &iStmt, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(iStmt) }
            sqlite3_bind_text(iStmt, 1, trimmed, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(iStmt, 2, norm, -1, SQLITE_TRANSIENT)
            bindOptionalBlob(iStmt, 3, SpeakerProfile.encodeEmbedding(profile.centroid))
            sqlite3_bind_int(iStmt, 4, Int32(samples))
            sqlite3_bind_text(iStmt, 5, profile.notes, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(iStmt, 6, createdTs)
            sqlite3_bind_double(iStmt, 7, updatedTs)
            return sqlite3_step(iStmt) == SQLITE_DONE
        }
    }

    private func scalarIntLocked(db: OpaquePointer, sql: String) -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    // MARK: - Helpers

    private func bindOptionalText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalBlob(_ stmt: OpaquePointer?, _ index: Int32, _ data: Data?) {
        if let data, !data.isEmpty {
            _ = data.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(data.count), SQLITE_TRANSIENT)
            }
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnOptionalBlob(_ stmt: OpaquePointer?, _ index: Int32) -> Data? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_blob(stmt, index) else {
            return nil
        }
        let len = Int(sqlite3_column_bytes(stmt, index))
        guard len > 0 else { return nil }
        return Data(bytes: ptr, count: len)
    }

    private func columnString(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: c)
    }

    private func columnOptionalString(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let c = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: c)
    }
}
