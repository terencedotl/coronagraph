import Foundation
import SQLite3
import Testing
@testable import CoronagraphCLI

private struct FixtureSQLiteError: Error, CustomStringConvertible {
    let sql: String
    let message: String
    var description: String { "\(sql): \(message)" }
}

private struct ResourceFixture {
    let root: URL
    let file: URL
    let dates = HistoryCalendar(timeZone: .gmt)
    let first = Date(timeIntervalSince1970: 1_797_000_000)

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        file = root.appending(path: "history.sqlite3")
    }
    func dispose() { try? FileManager.default.removeItem(at: root) }
    func legacy() throws {
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        // An existing, unversioned database follows the existing format; no silent conversion.
        _ = try HistoryDatabase(path: file.path, dates: dates)
        try sql("""
            WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<6000)
            INSERT INTO cpu_minutes SELECT 1797000000+x*60,
                'process:/Users/fixture/very-long-common/rewrites/application/' || (x%12),
                CASE WHEN x < 3000 THEN 'Original name' ELSE 'Renamed app' END,
                x/10032.0, 60.0, x/57003.0, x%4 FROM n;
            WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<6000)
            INSERT INTO memory_minutes SELECT 1797000000+x*60,
                'process:/Users/fixture/very-long-common/rewrites/application/' || (x%12),
                CASE WHEN x < 3000 THEN 'Original name' ELSE 'Renamed app' END,x*1048577 FROM n;
            INSERT INTO traffic_minutes VALUES('interfaces',1797000060,'bundle:synthetic','Smoke',5,7);
            INSERT INTO usage VALUES('interfaces','2026-12-01','bundle:old','Old',23,29);
            """)
    }
    func scalar(_ sql: String, at url: URL? = nil) throws -> String {
        try withSQLite(url ?? file, flags: SQLITE_OPEN_READONLY) { db in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
                  let statement else { throw FixtureSQLiteError(sql: "\((url ?? file).lastPathComponent) \(sql)", message: String(cString: sqlite3_errmsg(db))) }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW,
                  let rc = sqlite3_column_text(statement, 0) else { throw FixtureSQLiteError(sql: "\((url ?? file).lastPathComponent) \(sql)", message: String(cString: sqlite3_errmsg(db))) }
            return String(cString: rc)
        }
    }
    func sql(_ query: String) throws {
        try withSQLite(file, flags: SQLITE_OPEN_READWRITE) { db in
            guard sqlite3_exec(db, query, nil, nil, nil) == SQLITE_OK else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }
    private func withSQLite<T>(_ url: URL, flags: Int32, work: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(handle) }
        return try work(handle)
    }
}

@Test func upgradeAtomicallyKeepsOldDatabaseAndWholeHistory() async throws {
    let f = try ResourceFixture()
    defer { f.dispose() }
    try f.legacy()
    let cpu = "SELECT count(*)||':'||printf('%.16f',sum(cpu_seconds)) FROM cpu_minutes"
    let memory = "SELECT count(*)||':'||sum(bytes)||':'||max(name) FROM memory_minutes"
    let oldCPU = try f.scalar(cpu)
    let oldMemory = try f.scalar(memory)
    let trendPeriod = DateInterval(start: f.first, duration: 100 * 60)
    func trend(at path: String) async throws -> [Double] {
        let read = try HistoryDatabase(path: path, dates: f.dates, readOnly: true)
        return try await read.cpuTrend(in: trendPeriod).map(\.value)
    }
    let oldTrend = try await trend(at: f.file.path)
    let report = try ResourceHistoryStorage.optimizeExisting(f.file, requireMonitorStopped: false,
        availableOverride: 1_000_000_000)
    let backup = URL(fileURLWithPath: report.backupPath)
    #expect(FileManager.default.fileExists(atPath: backup.path))
    #expect(report.afterBytes < report.beforeBytes)
    #expect(try f.scalar("PRAGMA user_version") == "2")
    #expect(try f.scalar("PRAGMA user_version", at: backup) == "0")
    #expect(try f.scalar("PRAGMA integrity_check") == "ok")
    #expect(try f.scalar(cpu) == oldCPU)
    #expect(try f.scalar(memory) == oldMemory)
    #expect(try await trend(at: f.file.path) == oldTrend)
    #expect(try f.scalar(memory, at: backup) == oldMemory)
    #expect(try f.scalar("SELECT down||':'||up FROM traffic_minutes") == "5:7")
    #expect(try f.scalar("SELECT down||':'||up FROM usage") == "23:29")
    #expect(throws: ResourceHistoryStorage.Failure.alreadyPacked) {
        try ResourceHistoryStorage.optimizeExisting(f.file, requireMonitorStopped: false,
            availableOverride: 1_000_000_000)
    }
}

@Test func newPackedHistoryPreservesExactUnicodeKeysAndMinuteUpdateRules() async throws {
    let f = try ResourceFixture()
    defer { f.dispose() }
    let db = try HistoryDatabase(path: f.file.path, dates: f.dates)
    let time = f.first.addingTimeInterval(10)
    let original = Application(id: "fixture:Café", name: "At First")
    let equivalent = Application(id: "fixture:Cafe\u{301}", name: "Decomposed")
    let differentCase = Application(id: "fixture:café", name: "Lowercase")
    let renamed = Application(id: original.id, name: "Renamed")
    let oldRows = [ApplicationResourceUsage(app: original, cpuPercent: 10, memoryBytes: 100),
                   ApplicationResourceUsage(app: equivalent, cpuPercent: 40, memoryBytes: 200),
                   ApplicationResourceUsage(app: differentCase, cpuPercent: 20, memoryBytes: 300)]
    let first = ResourceReading(rows: oldRows, timestamp: time, elapsed: 2)
    try await db.save([], resources: [first], memory: [first])
    let updated = ResourceReading(rows: [.init(app: renamed, cpuPercent: 20, memoryBytes: 400),
                                    .init(app: equivalent, memoryBytes: 250)], timestamp: time, elapsed: 2)
    try await db.save([], resources: [updated], memory: [updated])
    try await db.save([], memory: [.init(rows: [.init(app: renamed, memoryBytes: 777)],
                                       timestamp: time.addingTimeInterval(60), elapsed: 2)])
    #expect(try f.scalar("PRAGMA user_version") == "2")
    #expect(try f.scalar("SELECT count(*) FROM cpu_minutes") == "3")
    #expect(try f.scalar("SELECT count(DISTINCT hex(app_id)) FROM memory_minutes WHERE minute=1797000000") == "2")
    #expect(try f.scalar("SELECT printf('%.2f',cpu_seconds)||':'||name FROM cpu_minutes WHERE hex(app_id)='666978747572653A436166C3A9'") == "0.60:Renamed")
    let readOnly = try HistoryDatabase(path: f.file.path, dates: f.dates, readOnly: true)
    let rows = try await readOnly.memoryHistory(at: f.first)
    #expect(rows.map(\.memoryBytes) == [250, 400]) // original BINARY app_id order
    let period = HistoryPeriod(range: DateInterval(start: f.first, duration: 120))
    let history = try await readOnly.memoryAverageHistory(period: period)
    #expect(history.minuteRows.map(\.memoryPeakBytes).sorted { ($0 ?? 0) < ($1 ?? 0) } == [250, 777])
}

@Test func refusalAndInterruptionDoNotChangeOriginal() throws {
    let f = try ResourceFixture()
    defer { f.dispose() }
    try f.legacy()
    let original = try Data(contentsOf: f.file)
    #expect(throws: ResourceHistoryStorage.Failure.insufficientSpace) {
        try ResourceHistoryStorage.optimizeExisting(f.file, requireMonitorStopped: false, availableOverride: 0)
    }
    #expect(try Data(contentsOf: f.file) == original)
    #expect(throws: ResourceHistoryStorage.Failure.interrupted) {
        try ResourceHistoryStorage.optimizeExisting(f.file, requireMonitorStopped: false, availableOverride: 1_000_000_000) {
            throw ResourceHistoryStorage.Failure.interrupted
        }
    }
    #expect(try Data(contentsOf: f.file) == original)
    #expect(try f.scalar("PRAGMA user_version") == "0")
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.root.path).filter { $0.contains("resource-upgrade") }.isEmpty)
}

@Test func legacyReadOnlyStoreDoesNotUpgrade() async throws {
    let f = try ResourceFixture()
    defer { f.dispose() }
    try f.legacy()
    let reader = try HistoryDatabase(path: f.file.path, dates: f.dates, readOnly: true)
    #expect(try await reader.memoryHistory(at: f.first.addingTimeInterval(60)).count == 1)
    #expect(try f.scalar("PRAGMA user_version") == "0")
}

@Test func dryRunIsReadOnlyAndAConcurrentWriteBlocksPublication() throws {
    let f = try ResourceFixture()
    defer { f.dispose() }
    try f.legacy()
    let initialFiles = Set(try FileManager.default.contentsOfDirectory(atPath: f.root.path))
    let original = try Data(contentsOf: f.file)
    let plan = try ResourceHistoryStorage.plan(for: f.file)
    #expect(plan.databaseBytes == Int64(original.count))
    #expect(plan.requiredTemporaryBytes > plan.databaseBytes)
    #expect(try Data(contentsOf: f.file) == original)
    #expect(Set(try FileManager.default.contentsOfDirectory(atPath: f.root.path)) == initialFiles)
    #expect(throws: ResourceHistoryStorage.Failure.sourceChanged) {
        try ResourceHistoryStorage.optimizeExisting(f.file, requireMonitorStopped: false, availableOverride: 1_000_000_000) {
            try f.sql("UPDATE usage SET down=37;")
        }
    }
    #expect(try f.scalar("SELECT down FROM usage") == "37")
    #expect(try f.scalar("PRAGMA user_version") == "0")
}
