import Darwin
import Foundation
import SQLite3

enum ResourceHistoryStorage {
    static let version = 2
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    enum Failure: LocalizedError, Equatable {
        case monitorRunning, missingFile, insufficientSpace, alreadyPacked, invalidSchema
        case sourceChanged, busy, integrity, interrupted, databaseOperation, publication, notSmaller
        var errorDescription: String? {
            switch self {
            case .monitorRunning: "Coronagraph is running. Quit it normally before optimizing history. No migration was started."
            case .missingFile: "A regular local history file is required."
            case .insufficientSpace: "There is not enough verified free space for the shadow database and SQLite working files."
            case .alreadyPacked: "The resource history already uses the compact format."
            case .invalidSchema: "This history database does not have a supported resource schema."
            case .sourceChanged: "The history database changed during the operation. No replacement was made."
            case .busy: "Another process still has the history database open. No replacement was made."
            case .integrity: "The shadow database failed a data integrity check. No replacement was made."
            case .interrupted: "History optimization was interrupted. No replacement was made."
            case .databaseOperation: "A SQLite storage operation failed. No replacement was made."
            case .publication: "The volume did not support swapping the verified database atomically."
            case .notSmaller: "The compact file is not smaller than the original. No replacement was made."
            }
        }
    }

    struct Plan: Encodable, Sendable {
        var databaseBytes: Int64
        var walBytes: Int64
        var requiredTemporaryBytes: Int64
        var availableBytes: Int64?
        var hasSpace: Bool
    }

    struct Result: Encodable, Sendable {
        var beforeBytes: Int64
        var afterBytes: Int64
        var backupPath: String
    }

    private final class Database {
        let handle: OpaquePointer
        init(_ url: URL, flags: Int32) throws {
            var connection: OpaquePointer?
            let status = sqlite3_open_v2(url.path, &connection, flags | SQLITE_OPEN_FULLMUTEX, nil)
            guard status == SQLITE_OK, let connection else {
                if let connection { sqlite3_close_v2(connection) }
                throw Failure.databaseOperation
            }
            handle = connection
            sqlite3_busy_timeout(handle, 700)
        }
        deinit { sqlite3_close_v2(handle) }
    }

    static func historyVersion(_ db: OpaquePointer) throws -> Int64 { try int(db, "PRAGMA main.user_version") }

    private static func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else {
            if let statement { sqlite3_finalize(statement) }
            throw sqliteFailure(result)
        }
        return statement
    }

    private static func sqliteFailure(_ status: Int32) -> Failure {
        switch status & 0xff {
        case SQLITE_BUSY, SQLITE_LOCKED: .busy
        case SQLITE_INTERRUPT: .interrupted
        case SQLITE_FULL: .insufficientSpace
        default: .databaseOperation
        }
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        let result = sqlite3_exec(db, sql, nil, nil, nil)
        guard result == SQLITE_OK else { throw sqliteFailure(result) }
    }

    private static func int(_ db: OpaquePointer, _ sql: String) throws -> Int64 {
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW else { throw sqliteFailure(rc) }
        return sqlite3_column_int64(stmt, 0)
    }

    private static func noRow(_ db: OpaquePointer, _ sql: String) throws -> Bool {
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        switch sqlite3_step(stmt) {
        case SQLITE_DONE: return true
        case SQLITE_ROW: return false
        case let rc: throw sqliteFailure(rc)
        }
    }

    // SQL BINARY collation compares original UTF-8 bytes; Swift's String equality
    // is canonical-equivalence based, so cache using Data rather than String.
    final class DictionaryWriter {
        private let lookup: OpaquePointer
        private let insert: OpaquePointer
        private var cache: [Data: Int64] = [:]

        init(_ db: OpaquePointer) throws {
            lookup = try ResourceHistoryStorage.prepare(db, "SELECT id FROM resource_text WHERE value = ?1 COLLATE BINARY")
            do { insert = try ResourceHistoryStorage.prepare(db, "INSERT INTO resource_text(value) VALUES (?1) RETURNING id") }
            catch { sqlite3_finalize(lookup); throw error }
        }
        deinit { sqlite3_finalize(lookup); sqlite3_finalize(insert) }

        func code(_ text: String) throws -> Int64 {
            let key = Data(text.utf8)
            if let hit = cache[key] { return hit }
            func bind(_ statement: OpaquePointer) throws {
                let rc = text.utf8CString.withUnsafeBufferPointer { buffer in
                    sqlite3_bind_text(statement, 1, buffer.baseAddress, Int32(clamping: buffer.count - 1),
                                      ResourceHistoryStorage.transient)
                }
                guard rc == SQLITE_OK else { throw ResourceHistoryStorage.sqliteFailure(rc) }
            }
            defer {
                sqlite3_reset(lookup); sqlite3_clear_bindings(lookup)
                sqlite3_reset(insert); sqlite3_clear_bindings(insert)
            }
            try bind(lookup)
            let value: Int64
            switch sqlite3_step(lookup) {
            case SQLITE_ROW: value = sqlite3_column_int64(lookup, 0)
            case SQLITE_DONE:
                try bind(insert)
                let result = sqlite3_step(insert)
                guard result == SQLITE_ROW else { throw ResourceHistoryStorage.sqliteFailure(result) }
                value = sqlite3_column_int64(insert, 0)
                let completed = sqlite3_step(insert)
                guard completed == SQLITE_DONE else { throw ResourceHistoryStorage.sqliteFailure(completed) }
            case let rc: throw ResourceHistoryStorage.sqliteFailure(rc)
            }
            cache[key] = value
            return value
        }
    }

    private struct FormatTable {
        let prefix: String
        let values: [String]
        let types: String

        var legacy: String { prefix + "_minutes" }
        var packed: String { prefix + "_resource_v2" }
    }

    private static let tables = [
        FormatTable(prefix: "cpu", values: ["cpu_seconds", "cpu_duration", "energy_joules", "energy_samples"],
                    types: "cpu_seconds REAL NOT NULL, cpu_duration REAL NOT NULL, energy_joules REAL NOT NULL, energy_samples INTEGER NOT NULL"),
        FormatTable(prefix: "memory", values: ["bytes"], types: "bytes INTEGER NOT NULL")
    ]

    private static func verify(_ db: OpaquePointer) throws {
        let statement = try prepare(db, "PRAGMA main.integrity_check")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let rc = sqlite3_column_text(statement, 0),
              String(cString: rc) == "ok", sqlite3_step(statement) == SQLITE_DONE,
              try noRow(db, "PRAGMA main.foreign_key_check") else { throw Failure.integrity }
    }

    // Only called against a shadow copy, or a new/empty history initialized by this process.
    static func packResourceTables(_ db: OpaquePointer) throws {
        guard try historyVersion(db) == 0 else { throw Failure.invalidSchema }
        try exec(db, "BEGIN IMMEDIATE")
        do {
            try exec(db, "CREATE TABLE resource_text (id INTEGER PRIMARY KEY, value TEXT NOT NULL COLLATE BINARY UNIQUE)")
            let values = tables.flatMap { t in
                ["SELECT app_id COLLATE BINARY FROM \(t.legacy)", "SELECT name COLLATE BINARY FROM \(t.legacy)"]
            }.joined(separator: " UNION ")
            try exec(db, "INSERT INTO resource_text(value) \(values) ORDER BY 1")
            for t in tables {
                let columns = t.values.map { "s." + $0 }.joined(separator: ", ")
                let decoded = t.values.map { "e." + $0 }.joined(separator: ", ")
                let differences = t.values.map { "e.\($0) IS NOT s.\($0)" }.joined(separator: " OR ")
                try exec(db, """
                    CREATE TABLE \(t.packed) (
                        minute INTEGER NOT NULL, app_code INTEGER NOT NULL REFERENCES resource_text(id),
                        name_code INTEGER NOT NULL REFERENCES resource_text(id), \(t.types),
                        PRIMARY KEY(minute, app_code)
                    ) WITHOUT ROWID;
                    INSERT INTO \(t.packed) SELECT s.minute,a.id,n.id,\(columns)
                        FROM \(t.legacy) s
                        JOIN resource_text a ON a.value=s.app_id COLLATE BINARY
                        JOIN resource_text n ON n.value=s.name COLLATE BINARY
                        ORDER BY s.minute,a.id;
                    """)
                let rows = try int(db, "SELECT count(*) FROM \(t.legacy)")
                guard try int(db, "SELECT count(*) FROM \(t.packed)") == rows,
                      try noRow(db, """
                          SELECT 1 FROM \(t.legacy) s
                          LEFT JOIN resource_text a ON a.value=s.app_id COLLATE BINARY
                          LEFT JOIN resource_text n ON n.value=s.name COLLATE BINARY
                          LEFT JOIN \(t.packed) e ON e.minute=s.minute AND e.app_code=a.id
                          WHERE e.minute IS NULL OR e.name_code IS NOT n.id OR \(differences) LIMIT 1
                          """) else { throw Failure.integrity }
                try exec(db, """
                    DROP TABLE \(t.legacy);
                    CREATE VIEW \(t.legacy) AS SELECT e.minute,a.value AS app_id,n.value AS name,\(decoded)
                        FROM \(t.packed) e JOIN resource_text a ON a.id=e.app_code
                        JOIN resource_text n ON n.id=e.name_code;
                    """)
            }
            try exec(db, "PRAGMA main.user_version=\(version); COMMIT;")
        } catch {
            try? exec(db, "ROLLBACK")
            throw error
        }
    }

    private static func removePersistentWALOnClose(_ db: OpaquePointer) throws {
        // Darwin's SQLite build can preserve empty WAL/SHM files on close.
        // Opt out through SQLite instead of unlinking them out from under it.
        var keep: Int32 = 0
        let result = sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &keep)
        guard result == SQLITE_OK else { throw sqliteFailure(result) }
    }

    private static func copy(_ db: OpaquePointer, to shadow: OpaquePointer) throws {
        guard let backup = sqlite3_backup_init(shadow, "main", db, "main") else { throw Failure.databaseOperation }
        defer { sqlite3_backup_finish(backup) }
        while true {
            guard !Task.isCancelled else { throw Failure.interrupted }
            switch sqlite3_backup_step(backup, 4_096) {
            case SQLITE_OK: continue
            case SQLITE_DONE: return
            case let rc: throw sqliteFailure(rc)
            }
        }
    }

    static func requiredSpace(for bytes: Int64) -> Int64 {
        guard bytes >= 0, bytes <= (Int64.max - 128 * 1_024 * 1_024) / 4 else { return .max }
        return bytes * 4 + 128 * 1_024 * 1_024
    }

    private static func bytes(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    private static func suffix(_ url: URL, _ suffix: String) -> URL { URL(fileURLWithPath: url.path + suffix) }

    static func plan(for source: URL) throws -> Plan {
        let file = source.standardizedFileURL
        let parent = file.deletingLastPathComponent()
        let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values?.isRegularFile == true, values?.isSymbolicLink == false,
              parent.resolvingSymlinksInPath().path == parent.path,
              let before = bytes(file) else { throw Failure.missingFile }
        let wal = bytes(suffix(file, "-wal")) ?? 0
        let (total, overflow) = before.addingReportingOverflow(wal)
        let required = overflow ? .max : requiredSpace(for: total)
        let available = (try? parent.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey])).flatMap(\.volumeAvailableCapacityForImportantUsage)
        return .init(databaseBytes: before, walBytes: wal, requiredTemporaryBytes: required,
                     availableBytes: available, hasSpace: available.map { $0 >= required } ?? false)
    }

    // The app holds this exact lock for its entire lifetime, including when it
    // flushes data on quit. Never force-exit it or start an online migration.
    private static func acquireMonitorLock() throws -> Int32 {
        let url = FileManager.default.temporaryDirectory.appending(path: "com.yoonshi.PulseAtlas.monitor.lock")
        let handle = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        }
        guard handle >= 0 else { throw Failure.monitorRunning }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else { close(handle); throw Failure.monitorRunning }
        return handle
    }

    // Existing history never automatically converts. A failure before atomic
    // exchange leaves the old filename and contents intact. After exchange,
    // the UUID-named shadow path becomes the exact pre-migration backup.
    static func optimizeExisting(_ file: URL, requireMonitorStopped: Bool = true,
                                 availableOverride: Int64? = nil,
                                 beforePublication: () throws -> Void = {}) throws -> Result {
        let file = file.standardizedFileURL
        let parent = file.deletingLastPathComponent()
        let fd: Int32 = try requireMonitorStopped ? acquireMonitorLock() : -1
        defer { if fd >= 0 { close(fd) } }
        let plan = try Self.plan(for: file)
        let before = plan.databaseBytes
        let wal = suffix(file, "-wal")
        let shm = suffix(file, "-shm")
        guard let available = availableOverride ?? plan.availableBytes,
              available >= plan.requiredTemporaryBytes else { throw Failure.insufficientSpace }

        let stage = parent.appending(path: "\(file.lastPathComponent).resource-upgrade-\(UUID().uuidString).sqlite3")
        let stageFD = stage.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        }
        guard stageFD >= 0 else { throw Failure.publication }
        close(stageFD)
        var preserveStage = false
        defer {
            if !preserveStage {
                for url in [stage, suffix(stage, "-wal"), suffix(stage, "-shm"), suffix(stage, "-journal")] {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }

        // Use the same source connection to detect writes, then hold SQLite's
        // exclusive lock as well as the app lock across publication. The source
        // is opened read/write only for the final journal checkpoint and lock.
        let source = try Database(file, flags: SQLITE_OPEN_READWRITE)
        let oldVersion = try historyVersion(source.handle)
        if oldVersion == Int64(version) { throw Failure.alreadyPacked }
        guard oldVersion == 0 else { throw Failure.invalidSchema }
        let observed = try int(source.handle, "PRAGMA main.data_version")
        try autoreleasepool {
            let shadow = try Database(stage, flags: SQLITE_OPEN_READWRITE)
            try removePersistentWALOnClose(shadow.handle)
            try copy(source.handle, to: shadow.handle)
            try exec(shadow.handle, "PRAGMA journal_mode=DELETE; PRAGMA foreign_keys=ON;")
            sqlite3_progress_handler(shadow.handle, 5_000, { _ in Task.isCancelled ? 1 : 0 }, nil)
            defer { sqlite3_progress_handler(shadow.handle, 0, nil, nil) }
            try packResourceTables(shadow.handle)
            try exec(shadow.handle, "VACUUM")
            try verify(shadow.handle)
        }
        try beforePublication()
        guard !Task.isCancelled else { throw Failure.interrupted }
        guard try int(source.handle, "PRAGMA main.data_version") == observed else { throw Failure.sourceChanged }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: suffix(stage, "-wal").path),
              !fm.fileExists(atPath: suffix(stage, "-shm").path) else { throw Failure.busy }
        guard let after = bytes(stage), after < before else { throw Failure.notSmaller }

        // Make the old backup independent of WAL sidecars and refuse to move
        // it if a separate reader or writer keeps the journal open.
        try removePersistentWALOnClose(source.handle)
        guard try int(source.handle, "PRAGMA wal_checkpoint(TRUNCATE)") == 0 else { throw Failure.busy }
        do {
            let mode = try prepare(source.handle, "PRAGMA main.journal_mode=DELETE")
            defer { sqlite3_finalize(mode) }
            guard sqlite3_step(mode) == SQLITE_ROW, let text = sqlite3_column_text(mode, 0),
                  String(cString: text) == "delete",
                  sqlite3_step(mode) == SQLITE_DONE else { throw Failure.busy }
        }
        try exec(source.handle, "BEGIN EXCLUSIVE")
        defer { try? exec(source.handle, "ROLLBACK") }
        guard try int(source.handle, "PRAGMA main.data_version") == observed else { throw Failure.sourceChanged }
        guard !fm.fileExists(atPath: wal.path), !fm.fileExists(atPath: shm.path) else { throw Failure.busy }

        let swapStatus = file.withUnsafeFileSystemRepresentation { source in
            stage.withUnsafeFileSystemRepresentation { candidate -> Int32 in
                guard let source, let candidate else { return -1 }
                return renamex_np(source, candidate, UInt32(RENAME_SWAP))
            }
        }
        guard swapStatus == 0 else { throw Failure.publication }
        preserveStage = true
        return .init(beforeBytes: before, afterBytes: after, backupPath: stage.path)
    }
}
