import Foundation
import SQLite3

struct HistoryCalendar: Sendable {
    var calendar: Calendar

    init(timeZone: TimeZone) {
        calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
    }

    func dayKey(_ date: Date) -> String {
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
    }

    func period(containing date: Date, unit: Calendar.Component) -> HistoryPeriod {
        let range = calendar.dateInterval(of: unit, for: date) ?? DateInterval(start: date, duration: 0)
        return HistoryPeriod(range: range)
    }

    func fullDays(in range: DateInterval) -> DateInterval {
        let first = period(containing: range.start, unit: .day).range
        let start = first.start == range.start ? first.start : first.end
        return DateInterval(start: start, end: max(start, calendar.startOfDay(for: range.end)))
    }

    static let minute: TimeInterval = 60

    static func minuteStart(_ date: Date) -> Date {
        Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / minute) * minute)
    }

    static func currentMinuteEnd(at now: Date) -> Date {
        minuteStart(now).addingTimeInterval(minute)
    }

    static func recentTimelineRange(at now: Date, duration: TimeInterval) -> DateInterval {
        let end = currentMinuteEnd(at: now)
        return DateInterval(start: end.addingTimeInterval(-duration), end: end)
    }

    static func coveringMinutes(_ range: DateInterval) -> DateInterval {
        let start = minuteStart(range.start)
        let end = minuteStart(range.end)
        return DateInterval(start: start, end: max(start.addingTimeInterval(minute),
            end == range.end ? end : end.addingTimeInterval(minute)))
    }

    static func inspectionMinute(at fraction: Double, visible: ClosedRange<Date>, in range: DateInterval) -> Date? {
        let end = min(visible.upperBound, range.end)
        guard fraction.isFinite, max(visible.lowerBound, range.start) < end else { return nil }
        let offset = visible.upperBound.timeIntervalSince(visible.lowerBound) * min(max(fraction, 0), 1)
        let date = visible.lowerBound.addingTimeInterval(offset)
        let selected = minuteStart(min(max(date, range.start), end))
        return selected == end ? selected.addingTimeInterval(-minute) : selected
    }

    static func minutes(from start: Date, to end: Date) -> [(key: Date, duration: TimeInterval)] {
        var result: [(Date, TimeInterval)] = []
        var cursor = start
        while cursor < end {
            let key = minuteStart(cursor)
            let next = min(end, key.addingTimeInterval(minute))
            result.append((key, next.timeIntervalSince(cursor)))
            cursor = next
        }
        return result
    }
}

enum HistoryRangeSelection: Hashable {
    enum Preset: String, CaseIterable {
        case lastHalfHour = "最近 30 分钟"
        case lastDay = "最近 24 小时"
        case today = "今天"
        case yesterday = "昨天"
        case month = "本月"
    }

    case preset(Preset)
    case custom(DateInterval)

    static let defaultTimeline = Self.preset(.lastDay)

    static func liveTimeline(preferred preset: Preset) -> Self {
        preset == .yesterday ? .defaultTimeline : .preset(preset)
    }

    var includesTime: Bool {
        switch self {
        case .preset(.yesterday): false
        default: true
        }
    }

    func range(at now: Date, dates: HistoryCalendar) -> DateInterval {
        switch self {
        case .preset(.today): dates.period(containing: now, unit: .day).range
        case .preset(.yesterday):
            dates.period(containing: dates.calendar.startOfDay(for: now)
                .addingTimeInterval(-1), unit: .day).range
        case .preset(.month): dates.period(containing: now, unit: .month).range
        case .preset(.lastHalfHour): HistoryCalendar.recentTimelineRange(at: now, duration: 30 * 60)
        case .preset(.lastDay): HistoryCalendar.recentTimelineRange(at: now, duration: BatterySample.window)
        case let .custom(range): range
        }
    }

    // Calendar-period API queries keep their full bounds; live charts stop at the current minute.
    func timelineRange(at now: Date, dates: HistoryCalendar) -> DateInterval {
        switch self {
        case .preset(.today), .preset(.month):
            let period = range(at: now, dates: dates)
            return DateInterval(start: period.start, end: min(period.end, HistoryCalendar.currentMinuteEnd(at: now)))
        default:
            return range(at: now, dates: dates)
        }
    }
}

@Observable @MainActor
final class HistoryWriter {
    static let sampleLimit = 180
    static let rowLimit = 16_384

    struct Batch {
        var traffic: [(TrafficSource, TrafficInterval)] = []
        var resources: [ResourceReading] = []
        var memory: [ResourceReading] = []
        var battery: [BatterySample] = []
        var utilization: [UtilizationSample] = []
        var rows = 0

        var count: Int { traffic.count + resources.count + memory.count + battery.count + utilization.count }

        mutating func removeSaved(_ saved: Self) {
            traffic.removeFirst(saved.traffic.count)
            resources.removeFirst(saved.resources.count)
            memory.removeFirst(saved.memory.count)
            battery.removeFirst(saved.battery.count)
            utilization.removeFirst(saved.utilization.count)
            rows -= saved.rows
        }
    }

    let database: HistoryDatabase?
    private(set) var warning: String?
    private(set) var lastSavedBatteryDate: Date?
    private(set) var lastSavedUtilizationDate: Date?
    private(set) var lastSavedInterfaceDate: Date?
    @ObservationIgnored private var pending = Batch()
    @ObservationIgnored private var isSaving = false
    @ObservationIgnored private var droppedSamples = false

    init(database: HistoryDatabase?) {
        self.database = database
        if database == nil {
            warning = L10n.text("无法打开本地历史。实时监控仍可使用。")
        }
    }

    @discardableResult
    func enqueue<Sample>(_ sample: Sample, to queue: WritableKeyPath<Batch, [Sample]>, rows: Int = 0) -> Bool {
        guard database != nil else { return false }
        guard pending.count < Self.sampleLimit, rows <= Self.rowLimit - pending.rows else {
            if !droppedSamples {
                droppedSamples = true
                warning = L10n.text("本地历史缓冲区达到上限，部分样本未保存。")
            }
            return false
        }
        pending[keyPath: queue].append(sample)
        pending.rows += rows
        return true
    }

    func flush() async {
        guard let database, !isSaving, pending.count > 0 else { return }
        isSaving = true
        defer { isSaving = false }
        // Keep the in-flight samples in the queue so they count against both limits.
        let batch = pending
        do {
            try await database.save(batch.traffic, resources: batch.resources, memory: batch.memory,
                                    battery: batch.battery, utilization: batch.utilization)
            pending.removeSaved(batch)
            if let latest = batch.battery.last { lastSavedBatteryDate = latest.date }
            if let latest = batch.utilization.last { lastSavedUtilizationDate = latest.date }
            if let latest = batch.traffic.last(where: { $0.0 == .interfaces }) {
                lastSavedInterfaceDate = latest.1.end
            }
            if !droppedSamples { warning = nil }
        } catch {
            if !droppedSamples { warning = L10n.text("无法保存这段时间的本地历史。") }
        }
    }
}

actor HistoryDatabase {
    private final class Connection: @unchecked Sendable {
        let handle: OpaquePointer

        init(_ path: String, readOnly: Bool) throws {
            var database: OpaquePointer?
            let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
            let status = sqlite3_open_v2(path, &database, flags | SQLITE_OPEN_FULLMUTEX, nil)
            guard status == SQLITE_OK, let database else {
                if let database { sqlite3_close(database) }
                throw DatabaseError.open
            }
            handle = database
            sqlite3_busy_timeout(database, 1500)
        }

        deinit { sqlite3_close(handle) }

        func execute(_ sql: String) throws {
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
                throw DatabaseError.operation
            }
        }
    }

    enum DatabaseError: Error {
        case open
        case operation
    }

    private enum ResourceRollup: String {
        case cpu = "cpu_day_cache"
        case memory = "memory_day_cache"

        var populate: String {
            switch self {
            case .cpu:
                """
                INSERT INTO cpu_day_cache
                SELECT ?1, app_id, max(name), sum(cpu_seconds), sum(cpu_duration), sum(energy_joules), sum(energy_samples)
                FROM cpu_minutes WHERE minute >= ?1 AND minute < ?2 GROUP BY app_id
                """
            case .memory:
                """
                INSERT INTO memory_day_cache
                SELECT ?1, app_id, max(name), total(bytes), count(*), max(bytes)
                FROM memory_minutes WHERE minute >= ?1 AND minute < ?2 GROUP BY app_id
                """
            }
        }
    }

    private struct TrafficAccumulation {
        var totals: [String: TrafficRow] = [:]
        var targets: [String: [String: Bytes]] = [:]
        var executors: [String: [Application: TrafficBreakdown]] = [:]
        var points: [Date: Bytes] = [:]
        var reconciliation = TrafficReconciliation()

        mutating func accumulate(_ rows: [TrafficRow], minute: Date?, physical: Bytes? = nil,
                                 includeTrend: Bool, includeRows: Bool, includeTargets: Bool) {
            if let physical {
                let accounted = rows.filter { $0.app != .unexplainedLink }.reduce(Bytes()) { $0 + $1.bytes }
                reconciliation.include(physical: physical, accounted: accounted)
            }
            if includeTrend, let minute {
                points[minute] = rows.reduce(Bytes()) { $0 + $1.bytes }
            }
            guard includeRows else { return }
            for row in rows {
                var total = totals[row.id] ?? TrafficRow(app: row.app, bytes: Bytes())
                total.bytes = total.bytes + row.bytes
                totals[row.id] = total
                for child in row.executors ?? [] {
                    executors[row.id, default: [:]][child.app, default: .init()].add(child.traffic)
                }
                if includeTargets {
                    for target in row.destinations {
                        targets[row.id, default: [:]][target.endpoint] =
                            (targets[row.id]?[target.endpoint] ?? Bytes()) + target.bytes
                    }
                }
            }
        }
    }

    private struct MergedTrafficMinute {
        let date: Date
        let rows: [TrafficRow]
        let physical: Bytes?
    }

    private struct CoverageCursor {
        private var ranges: [DateInterval] = []
        private var index = 0

        init(_ intervals: [DateInterval]) {
            for interval in intervals.sorted(by: { $0.start < $1.start }) {
                if let last = ranges.last, last.end >= interval.start {
                    ranges[ranges.count - 1] = .init(start: last.start, end: max(last.end, interval.end))
                } else {
                    ranges.append(interval)
                }
            }
        }

        mutating func at(_ date: Date) -> (observed: Bool, complete: Bool, start: Date) {
            while index < ranges.count && ranges[index].end <= date { index += 1 }
            guard index < ranges.count else { return (false, false, .distantFuture) }
            let end = date.addingTimeInterval(HistoryCalendar.minute)
            let range = ranges[index]
            return (range.start < end, range.start <= date && range.end >= end, range.start)
        }
    }

    private struct TrafficHour {
        let minutes: [MergedTrafficMinute]
        let rowCount: Int
    }

    private static let trafficHour: TimeInterval = 3_600
    private static let maximumTrafficHours = 72
    private static let maximumTrafficRows = 80_000
    private var trafficHours: [Date: TrafficHour] = [:]
    private var trafficHourOrder: [Date] = []
    private var cachedTrafficRows = 0

    private static let maximumCachedDays = 32
    private var cachedDays: [ResourceRollup: Set<Date>] = [:]

    nonisolated let dates: HistoryCalendar
    private let connection: Connection
    private let hasDirectHistory: Bool
    private let hasInitiatorHistory: Bool
    private let compactResourceHistory: Bool
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(path: String, dates: HistoryCalendar, readOnly: Bool = false) throws {
        self.dates = dates
        let isNewDiskHistory = !readOnly && path != ":memory:" && !FileManager.default.fileExists(atPath: path)
        connection = try Connection(path, readOnly: readOnly)
        let diskVersion = try ResourceHistoryStorage.historyVersion(connection.handle)
        guard diskVersion == 0 || diskVersion == Int64(ResourceHistoryStorage.version) else {
            throw ResourceHistoryStorage.Failure.invalidSchema
        }
        if !readOnly {
            try connection.execute("""
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        CREATE TABLE IF NOT EXISTS usage (
            source TEXT NOT NULL, day TEXT NOT NULL, app_id TEXT NOT NULL, name TEXT NOT NULL,
            down INTEGER NOT NULL, up INTEGER NOT NULL, PRIMARY KEY (source, day, app_id)
        );
        CREATE TABLE IF NOT EXISTS coverage (
            source TEXT NOT NULL, started REAL NOT NULL, ended REAL NOT NULL,
            PRIMARY KEY (source, started)
        );
        CREATE INDEX IF NOT EXISTS coverage_by_end ON coverage(source, ended);
        CREATE TABLE IF NOT EXISTS resource_usage (
            day TEXT NOT NULL, app_id TEXT NOT NULL, name TEXT NOT NULL,
            cpu_seconds REAL NOT NULL, cpu_duration REAL NOT NULL,
            memory_total REAL NOT NULL, memory_samples INTEGER NOT NULL,
            energy_joules REAL NOT NULL, energy_samples INTEGER NOT NULL,
            PRIMARY KEY (day, app_id)
        );
        CREATE TABLE IF NOT EXISTS battery_samples (
            sampled_at REAL PRIMARY KEY NOT NULL, percent INTEGER NOT NULL,
            power_source TEXT NOT NULL, charge_state TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS traffic_minutes (
            source TEXT NOT NULL, minute INTEGER NOT NULL, app_id TEXT NOT NULL, name TEXT NOT NULL,
            down INTEGER NOT NULL, up INTEGER NOT NULL, PRIMARY KEY (source, minute, app_id)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS destination_minutes (
            app_id TEXT NOT NULL, minute INTEGER NOT NULL, endpoint TEXT NOT NULL,
            down INTEGER NOT NULL, up INTEGER NOT NULL, PRIMARY KEY (app_id, minute, endpoint)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS destination_by_minute ON destination_minutes(minute);
        CREATE TABLE IF NOT EXISTS proxy_destination_minutes (
            app_id TEXT NOT NULL, minute INTEGER NOT NULL, endpoint TEXT NOT NULL,
            down INTEGER NOT NULL, up INTEGER NOT NULL, PRIMARY KEY (app_id, minute, endpoint)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS proxy_destination_by_minute ON proxy_destination_minutes(minute);
        CREATE TABLE IF NOT EXISTS direct_traffic_minutes (
            minute INTEGER NOT NULL, app_id TEXT NOT NULL, down INTEGER NOT NULL, up INTEGER NOT NULL,
            PRIMARY KEY (minute, app_id)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS direct_destination_minutes (
            app_id TEXT NOT NULL, minute INTEGER NOT NULL, endpoint TEXT NOT NULL,
            down INTEGER NOT NULL, up INTEGER NOT NULL, PRIMARY KEY (app_id, minute, endpoint)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS direct_destination_by_minute ON direct_destination_minutes(minute);
        CREATE TABLE IF NOT EXISTS initiator_minutes (
            minute INTEGER NOT NULL, source TEXT NOT NULL, executor_id TEXT NOT NULL,
            app_id TEXT NOT NULL, name TEXT NOT NULL, endpoint TEXT NOT NULL,
            down INTEGER NOT NULL, up INTEGER NOT NULL,
            PRIMARY KEY (minute, source, executor_id, app_id, endpoint)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS gpu_minutes (
            minute INTEGER NOT NULL, app_id TEXT NOT NULL, name TEXT NOT NULL, activity REAL NOT NULL,
            PRIMARY KEY (minute, app_id)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS cpu_minutes (
            minute INTEGER NOT NULL, app_id TEXT NOT NULL, name TEXT NOT NULL,
            cpu_seconds REAL NOT NULL, cpu_duration REAL NOT NULL,
            energy_joules REAL NOT NULL, energy_samples INTEGER NOT NULL, PRIMARY KEY (minute, app_id)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS utilization_samples (
            sampled_at REAL PRIMARY KEY NOT NULL, memory INTEGER, gpu INTEGER, cpu INTEGER
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS memory_minutes (
            minute INTEGER NOT NULL, app_id TEXT NOT NULL, name TEXT NOT NULL, bytes INTEGER NOT NULL,
            PRIMARY KEY (minute, app_id)
        ) WITHOUT ROWID;
        """)
        }
        // Only a brand-new disk history starts packed. Existing unversioned files
        // keep their format until an explicitly authorized shadow upgrade.
        if isNewDiskHistory { try ResourceHistoryStorage.packResourceTables(connection.handle) }
        compactResourceHistory = isNewDiskHistory || diskVersion == Int64(ResourceHistoryStorage.version)
        if !readOnly && compactResourceHistory { try connection.execute("PRAGMA foreign_keys=ON") }
        // New tables leave the existing raw schema and older read-only databases intact.
        func hasTable(_ name: String, in database: Connection) throws -> Bool {
            var schema: OpaquePointer?
            guard sqlite3_prepare_v2(database.handle,
                "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?", -1, &schema, nil) == SQLITE_OK
            else { throw DatabaseError.operation }
            defer { sqlite3_finalize(schema) }
            sqlite3_bind_text(schema, 1, name, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            let status = sqlite3_step(schema)
            guard status == SQLITE_ROW || status == SQLITE_DONE else { throw DatabaseError.operation }
            return status == SQLITE_ROW
        }
        hasDirectHistory = try hasTable("direct_traffic_minutes", in: connection)
        hasInitiatorHistory = try hasTable("initiator_minutes", in: connection)
        try connection.execute("""
        CREATE TEMP TABLE cpu_day_cache (
            day INTEGER NOT NULL, app_id TEXT NOT NULL, name TEXT NOT NULL,
            cpu_seconds REAL NOT NULL, cpu_duration REAL NOT NULL, energy_joules REAL NOT NULL, energy_samples INTEGER NOT NULL,
            PRIMARY KEY (day, app_id)
        ) WITHOUT ROWID;
        CREATE TEMP TABLE memory_day_cache (
            day INTEGER NOT NULL, app_id TEXT NOT NULL, name TEXT NOT NULL,
            total_bytes REAL NOT NULL, samples INTEGER NOT NULL, peak INTEGER NOT NULL,
            PRIMARY KEY (day, app_id)
        ) WITHOUT ROWID;
        """)
        // A separate query connection must not migrate or write the monitor's database.
        if readOnly {
            try connection.execute("BEGIN")
            return
        }
        var columns: OpaquePointer?
        guard sqlite3_prepare_v2(connection.handle, "PRAGMA table_info(utilization_samples)", -1, &columns, nil) == SQLITE_OK else {
            throw DatabaseError.operation
        }
        var hasCPU = false
        do {
            defer { sqlite3_finalize(columns) }
            var status = sqlite3_step(columns)
            while status == SQLITE_ROW {
                if let name = sqlite3_column_text(columns, 1), String(cString: name) == "cpu" { hasCPU = true }
                status = sqlite3_step(columns)
            }
            guard status == SQLITE_DONE else { throw DatabaseError.operation }
        }
        if !hasCPU { try connection.execute("ALTER TABLE utilization_samples ADD COLUMN cpu INTEGER") }
    }

    func save(_ intervals: [(TrafficSource, TrafficInterval)], resources: [ResourceReading] = [],
              memory: [ResourceReading] = [],
              battery: [BatterySample] = [], utilization: [UtilizationSample] = []) throws {
        guard !intervals.isEmpty || !resources.isEmpty || !memory.isEmpty || !battery.isEmpty || !utilization.isEmpty else { return }
        try connection.execute("BEGIN IMMEDIATE")
        do {
            let usage = try prepare("""
                INSERT INTO traffic_minutes VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(source, minute, app_id) DO UPDATE SET
                    name = excluded.name, down = down + excluded.down, up = up + excluded.up
                """)
            defer { sqlite3_finalize(usage) }
            let destination = try prepare("""
                INSERT INTO destination_minutes VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(app_id, minute, endpoint) DO UPDATE SET
                    down = down + excluded.down, up = up + excluded.up
                """)
            defer { sqlite3_finalize(destination) }
            let proxyDestination = try prepare("""
                INSERT INTO proxy_destination_minutes VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(app_id, minute, endpoint) DO UPDATE SET
                    down = down + excluded.down, up = up + excluded.up
                """)
            defer { sqlite3_finalize(proxyDestination) }
            let directUsage = try prepare("""
                INSERT INTO direct_traffic_minutes VALUES (?, ?, ?, ?)
                ON CONFLICT(minute, app_id) DO UPDATE SET
                    down = down + excluded.down, up = up + excluded.up
                """)
            defer { sqlite3_finalize(directUsage) }
            let directDestination = try prepare("""
                INSERT INTO direct_destination_minutes VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(app_id, minute, endpoint) DO UPDATE SET
                    down = down + excluded.down, up = up + excluded.up
                """)
            defer { sqlite3_finalize(directDestination) }
            let initiator = try prepare("""
                INSERT INTO initiator_minutes VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(minute, source, executor_id, app_id, endpoint) DO UPDATE SET
                    name = excluded.name, down = down + excluded.down, up = up + excluded.up
                """)
            defer { sqlite3_finalize(initiator) }
            let extend = try prepare("UPDATE coverage SET ended = ? WHERE source = ? AND ended = ?")
            defer { sqlite3_finalize(extend) }
            let first = try prepare("""
                INSERT INTO coverage VALUES (?, ?, ?)
                ON CONFLICT(source, started) DO UPDATE SET ended = max(ended, excluded.ended)
                """)
            defer { sqlite3_finalize(first) }

            for (source, interval) in intervals {
                guard source != .applications else { throw DatabaseError.operation }
                let key = minuteSource(source)
                let start = interval.start.timeIntervalSince1970
                let end = interval.end.timeIntervalSince1970
                guard end > start else { continue }
                sqlite3_bind_double(extend, 1, end)
                bind(key, to: extend, at: 2)
                sqlite3_bind_double(extend, 3, start)
                try finish(extend)
                if sqlite3_changes(connection.handle) == 0 {
                    bind(key, to: first, at: 1)
                    sqlite3_bind_double(first, 2, start)
                    sqlite3_bind_double(first, 3, end)
                    try finish(first)
                }

                let parts = HistoryCalendar.minutes(from: interval.start, to: interval.end)
                for row in interval.rows where row.bytes != Bytes() {
                    let details = source == .interfaces ? [] : row.destinations
                    let destination = source == .mihomo ? proxyDestination : destination
                    let minuteTotals = try saveTrafficDetails(row.bytes, details: details, appID: row.id,
                        to: destination, parts: parts, span: end - start)
                    let directTotals = try (source == .processes ? row.direct : nil).map { direct in
                        try saveTrafficDetails(direct.bytes, details: direct.destinations, appID: row.id,
                            to: directDestination, parts: parts, span: end - start)
                    }
                    if !row.initiators.isEmpty, source == .mihomo || directTotals != nil {
                        try saveInitiators(row, source: source, to: initiator, parts: parts, span: end - start)
                    }
                    for (index, part) in parts.enumerated() {
                        let bytes = minuteTotals[index]
                        guard bytes != Bytes() else { continue }
                        bind(source.rawValue, to: usage, at: 1)
                        sqlite3_bind_int64(usage, 2, Int64(part.key.timeIntervalSince1970))
                        bind(row.app.id, to: usage, at: 3)
                        bind(row.app.name, to: usage, at: 4)
                        sqlite3_bind_int64(usage, 5, Int64(clamping: bytes.down))
                        sqlite3_bind_int64(usage, 6, Int64(clamping: bytes.up))
                        try finish(usage)
                        if let direct = directTotals?[index] {
                            // Preserve zero as evidence of classification, not missing legacy data.
                            sqlite3_bind_int64(directUsage, 1, Int64(part.key.timeIntervalSince1970))
                            bind(row.id, to: directUsage, at: 2)
                            sqlite3_bind_int64(directUsage, 3, Int64(clamping: direct.down))
                            sqlite3_bind_int64(directUsage, 4, Int64(clamping: direct.up))
                            try finish(directUsage)
                        }
                    }
                }
            }
            let dictionary = compactResourceHistory && (!resources.isEmpty || !memory.isEmpty)
                ? try ResourceHistoryStorage.DictionaryWriter(connection.handle) : nil
            if !resources.isEmpty {
                try saveResources(resources, dictionary: dictionary)
                try invalidateRollup(.cpu, readings: resources, snapshots: false)
            }
            if !memory.isEmpty {
                try saveMemory(memory, dictionary: dictionary)
                try invalidateRollup(.memory, readings: memory, snapshots: true)
            }
            if !battery.isEmpty { try saveBattery(battery) }
            if !utilization.isEmpty { try saveUtilization(utilization) }
            try connection.execute("COMMIT")
            for (_, interval) in intervals {
                let affected = trafficHours.keys.filter { $0 < interval.end && $0.addingTimeInterval(Self.trafficHour) > interval.start }
                for hour in affected { removeTrafficHour(hour) }
            }
        } catch {
            try? connection.execute("ROLLBACK")
            throw error
        }
    }

    private func saveInitiators(_ row: TrafficRow, source: TrafficSource, to statement: OpaquePointer,
                                parts: [(key: Date, duration: TimeInterval)], span: TimeInterval) throws {
        let observed = row.direct ?? row.traffic
        var budget = observed.targets
        guard let residual = budget.values.reduce(Optional(observed.bytes), { $0?.difference(from: $1) }) else { return }
        budget[""] = residual
        for (owner, portion) in row.initiators.sorted(by: { $0.key.id < $1.key.id }) {
            var targets = portion.targets
            guard let unassigned = targets.values.reduce(Optional(portion.bytes), { $0?.difference(from: $1) }) else { continue }
            targets[""] = unassigned
            for (endpoint, amount) in targets where amount != Bytes() {
                guard let available = budget[endpoint], let rest = available.difference(from: amount) else { continue }
                // Split the remaining endpoint budget so rounding at minute boundaries cannot duplicate a byte.
                let before = split(available, across: parts, span: span)
                let after = split(rest, across: parts, span: span)
                budget[endpoint] = rest
                for index in parts.indices {
                    guard let bytes = before[index].difference(from: after[index]), bytes != Bytes() else { continue }
                    sqlite3_bind_int64(statement, 1, Int64(parts[index].key.timeIntervalSince1970))
                    bind(source.rawValue, to: statement, at: 2)
                    bind(row.id, to: statement, at: 3)
                    bind(owner.id, to: statement, at: 4)
                    bind(owner.name, to: statement, at: 5)
                    bind(endpoint, to: statement, at: 6)
                    sqlite3_bind_int64(statement, 7, Int64(clamping: bytes.down))
                    sqlite3_bind_int64(statement, 8, Int64(clamping: bytes.up))
                    try finish(statement)
                }
            }
        }
    }

    private func saveTrafficDetails(_ total: Bytes, details: [DestinationTraffic], appID: String,
                                    to statement: OpaquePointer, parts: [(key: Date, duration: TimeInterval)],
                                    span: TimeInterval) throws -> [Bytes] {
        let residual = details.reduce(Optional(total)) { $0?.difference(from: $1.bytes) }
        var minuteTotals = split(residual ?? total, across: parts, span: span)
        if residual != nil {
            for detail in details {
                let allocations = split(detail.bytes, across: parts, span: span)
                for (index, bytes) in allocations.enumerated() where bytes != Bytes() {
                    minuteTotals[index] = minuteTotals[index] + bytes
                    bind(appID, to: statement, at: 1)
                    sqlite3_bind_int64(statement, 2, Int64(parts[index].key.timeIntervalSince1970))
                    bind(detail.endpoint, to: statement, at: 3)
                    sqlite3_bind_int64(statement, 4, Int64(clamping: bytes.down))
                    sqlite3_bind_int64(statement, 5, Int64(clamping: bytes.up))
                    try finish(statement)
                }
            }
        }
        return minuteTotals
    }

    private func split(_ bytes: Bytes, across parts: [(key: Date, duration: TimeInterval)],
                       span: TimeInterval) -> [Bytes] {
        var remaining = bytes
        return parts.enumerated().map { index, part in
            let fraction = part.duration / span
            let amount = index == parts.count - 1 ? remaining : Bytes(
                down: min(remaining.down, UInt64(exactly: (Double(bytes.down) * fraction).rounded(.down)) ?? remaining.down),
                up: min(remaining.up, UInt64(exactly: (Double(bytes.up) * fraction).rounded(.down)) ?? remaining.up)
            )
            remaining = Bytes(down: remaining.down - amount.down, up: remaining.up - amount.up)
            return amount
        }
    }

    func destinationHistory(appID: String, period: HistoryPeriod, source: TrafficSource = .processes) throws
        -> (total: Bytes, rows: [DestinationTraffic], executors: [TrafficRow]?) {
        if source == .applications {
            let report = try applicationTraffic(period: period, includeTrend: false, includeTargets: true, targetApp: appID)
            let row = report.history.rows.first { $0.id == appID }
            return (row?.bytes ?? Bytes(), row?.destinations ?? [], row?.executors)
        }
        let totals = try prepare("""
            SELECT sum(down), sum(up) FROM (
                SELECT down, up FROM traffic_minutes
                WHERE source = ?1 AND app_id = ?2 AND minute >= ?3 AND minute < ?4
                UNION ALL
                SELECT down, up FROM usage
                WHERE source = ?1 AND app_id = ?2 AND day >= ?5 AND day < ?6
            )
            """)
        defer { sqlite3_finalize(totals) }
        bind(source.rawValue, to: totals, at: 1)
        bind(appID, to: totals, at: 2)
        bind(period.range, to: totals, at: 3)
        bindDays(dates.fullDays(in: period.range), to: totals, at: 5)
        let total = try next(totals) ? Bytes(down: UInt64(clamping: sqlite3_column_int64(totals, 0)),
                                             up: UInt64(clamping: sqlite3_column_int64(totals, 1))) : Bytes()
        let table = source == .mihomo ? "proxy_destination_minutes" : "destination_minutes"
        let statement = try prepare("""
            SELECT endpoint, sum(down), sum(up) FROM \(table)
            WHERE app_id = ? AND minute >= ? AND minute < ? GROUP BY endpoint
            """)
        defer { sqlite3_finalize(statement) }
        bind(appID, to: statement, at: 1)
        bind(period.range, to: statement, at: 2)
        var rows: [DestinationTraffic] = []
        while try next(statement) {
            guard let endpoint = sqlite3_column_text(statement, 0) else { continue }
            rows.append(DestinationTraffic(endpoint: String(cString: endpoint),
                bytes: Bytes(down: UInt64(clamping: sqlite3_column_int64(statement, 1)),
                             up: UInt64(clamping: sqlite3_column_int64(statement, 2)))))
        }
        return (total, rows, nil)
    }

    func trafficTargets(source: TrafficSource, period: HistoryPeriod) throws -> [String: [DestinationTraffic]] {
        guard source != .interfaces else { return [:] }
        if source == .applications {
            let report = try applicationTraffic(period: period, includeTrend: false, includeTargets: true)
            return Dictionary(uniqueKeysWithValues: report.history.rows.map { ($0.id, $0.destinations) })
        }
        let table = source == .mihomo ? "proxy_destination_minutes" : "destination_minutes"
        let statement = try prepare("""
            SELECT app_id, endpoint, sum(down), sum(up) FROM \(table)
            WHERE minute >= ? AND minute < ? GROUP BY app_id, endpoint
            """)
        defer { sqlite3_finalize(statement) }
        bind(period.range, to: statement, at: 1)
        var rows: [String: [DestinationTraffic]] = [:]
        while try next(statement) {
            guard let id = sqlite3_column_text(statement, 0), let endpoint = sqlite3_column_text(statement, 1) else { continue }
            rows[String(cString: id), default: []].append(.init(endpoint: String(cString: endpoint),
                bytes: Bytes(down: UInt64(clamping: sqlite3_column_int64(statement, 2)),
                             up: UInt64(clamping: sqlite3_column_int64(statement, 3)))))
        }
        return rows
    }

    private func saveResources(_ readings: [ResourceReading], dictionary: ResourceHistoryStorage.DictionaryWriter?) throws {
        let destination = dictionary == nil ? "cpu_minutes" : "cpu_resource_v2"
        let appKey = dictionary == nil ? "app_id" : "app_code"
        let nameKey = dictionary == nil ? "name" : "name_code"
        let statement = try prepare("""
            INSERT INTO \(destination) VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(minute, \(appKey)) DO UPDATE SET
                \(nameKey) = excluded.\(nameKey),
                cpu_seconds = cpu_seconds + excluded.cpu_seconds,
                cpu_duration = cpu_duration + excluded.cpu_duration,
                energy_joules = energy_joules + excluded.energy_joules,
                energy_samples = energy_samples + excluded.energy_samples
            """)
        defer { sqlite3_finalize(statement) }
        let gpu = try prepare("""
            INSERT INTO gpu_minutes VALUES (?, ?, ?, ?)
            ON CONFLICT(minute, app_id) DO UPDATE SET name = excluded.name, activity = activity + excluded.activity
            """)
        defer { sqlite3_finalize(gpu) }
        for reading in readings where reading.elapsed > 0 {
            let start = reading.timestamp.addingTimeInterval(-reading.elapsed)
            for (key, elapsed) in HistoryCalendar.minutes(from: start, to: reading.timestamp) {
                for row in reading.rows {
                    guard let activity = row.gpuActivity else { continue }
                    sqlite3_bind_int64(gpu, 1, Int64(key.timeIntervalSince1970))
                    bind(row.app.id, to: gpu, at: 2)
                    bind(row.app.name, to: gpu, at: 3)
                    sqlite3_bind_double(gpu, 4, activity * elapsed / reading.elapsed)
                    try finish(gpu)
                }
                for row in reading.rows where row.cpuPercent != nil || row.cpuMilliwatts != nil {
                    sqlite3_bind_int64(statement, 1, Int64(key.timeIntervalSince1970))
                    try bindResource(row.app, to: statement, dictionary: dictionary)
                    sqlite3_bind_double(statement, 4, (row.cpuPercent ?? 0) * elapsed / 100)
                    sqlite3_bind_double(statement, 5, row.cpuPercent == nil ? 0 : elapsed)
                    sqlite3_bind_double(statement, 6, (row.cpuMilliwatts ?? 0) * elapsed / 1_000)
                    sqlite3_bind_int(statement, 7, row.cpuMilliwatts == nil ? 0 : 1)
                    try finish(statement)
                }
            }
        }
    }

    func gpuHistory(period: HistoryPeriod) throws -> [ApplicationResourceUsage] {
        let statement = try prepare("""
            SELECT app_id, max(name), sum(activity) FROM gpu_minutes
            WHERE minute >= ? AND minute < ? GROUP BY app_id
            """)
        defer { sqlite3_finalize(statement) }
        bind(period.range, to: statement, at: 1)
        var rows: [ApplicationResourceUsage] = []
        while try next(statement) {
            guard let id = sqlite3_column_text(statement, 0), let name = sqlite3_column_text(statement, 1) else { continue }
            rows.append(.init(app: Application(id: String(cString: id), name: String(cString: name)),
                              gpuActivity: sqlite3_column_double(statement, 2)))
        }
        return GPUActivityTracker.addShares(rows)
    }

    // Use only whole minutes bracketed by continuous, confirmed battery-mode samples.
    private func batteryRanges(in range: DateInterval) throws -> [DateInterval] {
        let margin = 2.5 * BatterySample.interval
        let samples = try batteryHistory(in: DateInterval(start: range.start.addingTimeInterval(-margin),
                                                          end: range.end.addingTimeInterval(margin)))
        var runs: [DateInterval] = []
        for (first, second) in zip(samples, samples.dropFirst()) {
            guard first.powerSource == .battery, second.powerSource == .battery,
                  first.state == .discharging, second.state == .discharging,
                  second.date.timeIntervalSince(first.date) <= margin else { continue }
            if runs.last?.end == first.date {
                runs[runs.count - 1].end = second.date
            } else {
                runs.append(DateInterval(start: first.date, end: second.date))
            }
        }
        return runs.compactMap { run in
            let start = max(run.start, range.start)
            let end = min(run.end, range.end)
            let wholeStart = Date(timeIntervalSince1970: ceil(start.timeIntervalSince1970 / 60) * 60)
            let wholeEnd = HistoryCalendar.minuteStart(end)
            return wholeEnd > wholeStart ? DateInterval(start: wholeStart, end: wholeEnd) : nil
        }
    }

    func energyHistory(period: HistoryPeriod, onlyBattery: Bool) throws -> [ApplicationResourceUsage] {
        if !onlyBattery { return try cpuHistory(period: period).filter { $0.cpuJoules != nil } }
        let statement = try prepare("""
            SELECT app_id, max(name), sum(energy_joules) FROM cpu_minutes
            WHERE minute >= ? AND minute < ? AND energy_samples > 0 GROUP BY app_id
            """)
        defer { sqlite3_finalize(statement) }
        var rows: [String: ApplicationResourceUsage] = [:]
        for range in try batteryRanges(in: period.range) {
            bind(range, to: statement, at: 1)
            while try next(statement) {
                guard let id = sqlite3_column_text(statement, 0), let name = sqlite3_column_text(statement, 1) else { continue }
                let key = String(cString: id)
                let app = Application(id: key, name: String(cString: name))
                var row = rows[key] ?? .init(app: app)
                row.cpuJoules = (row.cpuJoules ?? 0) + sqlite3_column_double(statement, 2)
                rows[key] = row
            }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        return Array(rows.values)
    }

    func energyTrend(in range: DateInterval, onlyBattery: Bool) throws -> [HistoryTrendPoint] {
        let statement = try prepare("""
            SELECT minute, sum(energy_joules ORDER BY app_id COLLATE BINARY) FROM cpu_minutes
            WHERE minute >= ? AND minute < ? AND energy_samples > 0 GROUP BY minute ORDER BY minute
            """)
        defer { sqlite3_finalize(statement) }
        var points: [HistoryTrendPoint] = []
        for part in try onlyBattery ? batteryRanges(in: range) : [range] {
            bind(part, to: statement, at: 1)
            while try next(statement) {
                points.append(.init(date: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                                    value: sqlite3_column_double(statement, 1)))
            }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        return points
    }

    private func cachedFullDays(_ kind: ResourceRollup, in range: DateInterval) throws -> DateInterval {
        let full = dates.fullDays(in: range)
        let end = min(full.end, dates.calendar.startOfDay(for: .now))
        let empty = DateInterval(start: range.start, duration: 0)
        guard full.start < end, end.timeIntervalSince(full.start) <= Double(Self.maximumCachedDays) * 25 * 3600 else { return empty }
        var days: [DateInterval] = []
        var cursor = full.start
        while cursor < end {
            let day = dates.period(containing: cursor, unit: .day).range
            guard day.end > cursor, days.count < Self.maximumCachedDays else { return empty }
            days.append(day)
            cursor = day.end
        }

        let required = Set(days.map(\.start))
        var available = cachedDays[kind] ?? []
        if available.isEmpty || available.union(required).count > Self.maximumCachedDays {
            try connection.execute("DELETE FROM \(kind.rawValue)")
            available.removeAll()
            cachedDays[kind] = available
        }
        let statement = try prepare(kind.populate)
        defer { sqlite3_finalize(statement) }
        for day in days where !available.contains(day.start) {
            try Task.checkCancellation()
            bind(day, to: statement, at: 1)
            try finish(statement)
            available.insert(day.start)
            cachedDays[kind] = available
        }
        return DateInterval(start: full.start, end: end)
    }

    private func invalidateRollup(_ kind: ResourceRollup, readings: [ResourceReading], snapshots: Bool) throws {
        guard let cached = cachedDays[kind], !cached.isEmpty,
              let start = readings.map({ snapshots ? HistoryCalendar.minuteStart($0.timestamp)
                  : $0.timestamp.addingTimeInterval(-max(0, $0.elapsed)) }).min(),
              let last = readings.map(\.timestamp).max() else { return }
        let end = snapshots ? HistoryCalendar.minuteStart(last).addingTimeInterval(HistoryCalendar.minute) : last
        guard cached.contains(where: { date in
            date < end && dates.period(containing: date, unit: .day).range.end > start
        }) else { return }
        try connection.execute("DELETE FROM \(kind.rawValue)")
        cachedDays[kind] = []
    }

    func cpuHistory(period: HistoryPeriod) throws -> [ApplicationResourceUsage] {
        let cached = try cachedFullDays(.cpu, in: period.range)
        let statement = try prepare("""
            SELECT app_id, max(name), sum(cpu_seconds), sum(cpu_duration), sum(energy_joules), sum(energy_samples)
            FROM (
                SELECT app_id, name, cpu_seconds, cpu_duration, energy_joules, energy_samples
                FROM cpu_minutes WHERE minute >= ?1 AND minute < ?2
                UNION ALL
                SELECT app_id, name, cpu_seconds, cpu_duration, energy_joules, energy_samples
                FROM cpu_minutes WHERE minute >= ?3 AND minute < ?4
                UNION ALL
                SELECT app_id, name, cpu_seconds, cpu_duration, energy_joules, energy_samples
                FROM cpu_day_cache WHERE day >= ?2 AND day < ?3
                UNION ALL
                SELECT app_id, name, cpu_seconds, cpu_duration, energy_joules, energy_samples
                FROM resource_usage WHERE day >= ?5 AND day < ?6 AND (cpu_duration > 0 OR energy_samples > 0)
            )
            GROUP BY app_id
            """)
        defer { sqlite3_finalize(statement) }
        bind(DateInterval(start: period.range.start, end: cached.start), to: statement, at: 1)
        bind(DateInterval(start: cached.end, end: period.range.end), to: statement, at: 3)
        bindDays(dates.fullDays(in: period.range), to: statement, at: 5)

        var result: [ApplicationResourceUsage] = []
        while try next(statement) {
            guard let id = sqlite3_column_text(statement, 0), let name = sqlite3_column_text(statement, 1) else { continue }
            let seconds = sqlite3_column_double(statement, 3)
            let cpuTime = sqlite3_column_double(statement, 2)
            result.append(ApplicationResourceUsage(
                app: Application(id: String(cString: id), name: String(cString: name)),
                cpuPercent: seconds > 0 ? 100 * cpuTime / seconds : nil,
                cpuSeconds: seconds > 0 ? cpuTime : nil,
                cpuJoules: sqlite3_column_int64(statement, 5) > 0 ? sqlite3_column_double(statement, 4) : nil
            ))
        }
        return result
    }

    func cpuTrend(in range: DateInterval) throws -> [HistoryTrendPoint] {
        let statement = try prepare("""
            SELECT minute, sum(cpu_seconds ORDER BY app_id COLLATE BINARY) FROM cpu_minutes
            WHERE minute >= ? AND minute < ? AND cpu_duration > 0 GROUP BY minute ORDER BY minute
            """)
        defer { sqlite3_finalize(statement) }
        bind(range, to: statement, at: 1)
        var points: [HistoryTrendPoint] = []
        while try next(statement) {
            points.append(.init(date: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                                value: sqlite3_column_double(statement, 1)))
        }
        return points
    }

    func trafficTrend(source: TrafficSource, in range: DateInterval) throws -> [HistoryTrendPoint] {
        try trafficDirectionTrend(source: source, in: range).map {
            HistoryTrendPoint(date: $0.date, value: Double($0.bytes.total))
        }
    }

    func trafficDirectionTrend(source: TrafficSource, in range: DateInterval) throws -> [(date: Date, bytes: Bytes)] {
        if source == .applications { return try applicationTraffic(period: .init(range: range), includeRows: false).points }
        let statement = try prepare("""
            SELECT minute, sum(down), sum(up) FROM traffic_minutes
            WHERE source = ? AND minute >= ? AND minute < ? GROUP BY minute ORDER BY minute
            """)
        defer { sqlite3_finalize(statement) }
        bind(source.rawValue, to: statement, at: 1)
        bind(range, to: statement, at: 2)
        var values: [Date: Bytes] = [:]
        while try next(statement) {
            values[Date(timeIntervalSince1970: sqlite3_column_double(statement, 0))] =
                Bytes(down: UInt64(clamping: sqlite3_column_int64(statement, 1)),
                      up: UInt64(clamping: sqlite3_column_int64(statement, 2)))
        }

        let coverage = try prepare("SELECT started, ended FROM coverage WHERE source = ? AND ended > ? AND started < ?")
        defer { sqlite3_finalize(coverage) }
        bind(minuteSource(source), to: coverage, at: 1)
        bind(range, to: coverage, at: 2)
        while try next(coverage) {
            let start = max(range.start, Date(timeIntervalSince1970: sqlite3_column_double(coverage, 0)))
            let end = min(range.end, Date(timeIntervalSince1970: sqlite3_column_double(coverage, 1)))
            var minute = HistoryCalendar.minuteStart(start)
            while minute < end {
                if values[minute] == nil { values[minute] = Bytes() }
                minute = minute.addingTimeInterval(HistoryCalendar.minute)
            }
        }
        return values.map { (date: $0.key, bytes: $0.value) }.sorted { $0.date < $1.date }
    }

    private func bindResource(_ app: Application, to statement: OpaquePointer,
                              dictionary: ResourceHistoryStorage.DictionaryWriter?) throws {
        if let dictionary {
            sqlite3_bind_int64(statement, 2, try dictionary.code(app.id))
            sqlite3_bind_int64(statement, 3, try dictionary.code(app.name))
        } else {
            bind(app.id, to: statement, at: 2)
            bind(app.name, to: statement, at: 3)
        }
    }

    private func saveMemory(_ readings: [ResourceReading], dictionary: ResourceHistoryStorage.DictionaryWriter?) throws {
        let destination = dictionary == nil ? "memory_minutes" : "memory_resource_v2"
        let clear = try prepare("DELETE FROM \(destination) WHERE minute = ?")
        defer { sqlite3_finalize(clear) }
        let insert = try prepare("INSERT INTO \(destination) VALUES (?, ?, ?, ?)")
        defer { sqlite3_finalize(insert) }
        for reading in readings {
            let minute = HistoryCalendar.minuteStart(reading.timestamp).timeIntervalSince1970
            sqlite3_bind_int64(clear, 1, Int64(minute))
            try finish(clear)
            for row in reading.rows {
                guard let bytes = row.memoryBytes, bytes > 0 else { continue }
                sqlite3_bind_int64(insert, 1, Int64(minute))
                try bindResource(row.app, to: insert, dictionary: dictionary)
                sqlite3_bind_int64(insert, 4, Int64(clamping: bytes))
                try finish(insert)
            }
        }
    }

    func memoryHistory(at minute: Date) throws -> [ApplicationResourceUsage] {
        let statement = try prepare("SELECT app_id, name, bytes FROM memory_minutes WHERE minute = ? ORDER BY app_id COLLATE BINARY")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(minute.timeIntervalSince1970))
        var rows: [ApplicationResourceUsage] = []
        while try next(statement) {
            guard let id = sqlite3_column_text(statement, 0), let name = sqlite3_column_text(statement, 1) else { continue }
            rows.append(ApplicationResourceUsage(
                app: Application(id: String(cString: id), name: String(cString: name)),
                memoryBytes: UInt64(clamping: sqlite3_column_int64(statement, 2))
            ))
        }
        return rows
    }

    func memoryAverageHistory(period: HistoryPeriod) throws -> MemoryAverageHistory {
        let cached = try cachedFullDays(.memory, in: period.range)
        let statement = try prepare("""
            SELECT app_id, max(name), total(total_bytes) / sum(samples), 0, max(peak)
            FROM (
                SELECT app_id, name, bytes AS total_bytes, 1 AS samples, bytes AS peak
                FROM memory_minutes WHERE minute >= ?1 AND minute < ?2
                UNION ALL
                SELECT app_id, name, bytes, 1, bytes FROM memory_minutes WHERE minute >= ?3 AND minute < ?4
                UNION ALL
                SELECT app_id, name, total_bytes, samples, peak FROM memory_day_cache WHERE day >= ?2 AND day < ?3
            ) GROUP BY app_id
            UNION ALL
            SELECT app_id, max(name), sum(memory_total) / sum(memory_samples), 1, NULL FROM resource_usage
            WHERE day >= ?5 AND day < ?6 AND memory_samples > 0 GROUP BY app_id
            """)
        defer { sqlite3_finalize(statement) }
        bind(DateInterval(start: period.range.start, end: cached.start), to: statement, at: 1)
        bind(DateInterval(start: cached.end, end: period.range.end), to: statement, at: 3)
        bindDays(dates.fullDays(in: period.range), to: statement, at: 5)
        var history = MemoryAverageHistory()
        while try next(statement) {
            guard let id = sqlite3_column_text(statement, 0),
                  let name = sqlite3_column_text(statement, 1) else { continue }
            let row = ApplicationResourceUsage(
                app: Application(id: String(cString: id), name: String(cString: name)),
                memoryBytes: UInt64(clamping: sqlite3_column_int64(statement, 2)),
                memoryPeakBytes: sqlite3_column_type(statement, 4) == SQLITE_NULL ? nil : UInt64(clamping: sqlite3_column_int64(statement, 4)))
            if sqlite3_column_int(statement, 3) == 0 {
                history.minuteRows.append(row)
            } else {
                history.dailyRows.append(row)
            }
        }
        history.excludedDailyRecords = try hasExcludedDailyRecords(
            sql: "SELECT 1 FROM resource_usage WHERE day IN (?, ?) AND memory_samples > 0 LIMIT 1",
            source: nil, period: period)
        return history
    }

    private func saveBattery(_ samples: [BatterySample]) throws {
        let statement = try prepare("""
            INSERT OR REPLACE INTO battery_samples (sampled_at, percent, power_source, charge_state)
            VALUES (?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(statement) }
        for sample in samples {
            sqlite3_bind_double(statement, 1, sample.date.timeIntervalSince1970)
            sqlite3_bind_int(statement, 2, Int32(sample.percent))
            bind(sample.powerSource.rawValue, to: statement, at: 3)
            bind(sample.state.rawValue, to: statement, at: 4)
            try finish(statement)
        }
    }

    func batteryHistory(in range: DateInterval) throws -> [BatterySample] {
        let statement = try prepare("""
            SELECT sampled_at, percent, power_source, charge_state FROM battery_samples
            WHERE sampled_at >= ? AND sampled_at < ? ORDER BY sampled_at
            """)
        defer { sqlite3_finalize(statement) }
        bind(range, to: statement, at: 1)
        var result: [BatterySample] = []
        while try next(statement) {
            let percent = Int(sqlite3_column_int(statement, 1))
            guard (0...100).contains(percent),
                  let power = sqlite3_column_text(statement, 2),
                  let state = sqlite3_column_text(statement, 3),
                  let source = Battery.PowerSource(rawValue: String(cString: power)),
                  let charge = Battery.ChargeState(rawValue: String(cString: state)) else { continue }
            result.append(BatterySample(date: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                                        percent: percent, powerSource: source, state: charge))
        }
        return result
    }

    private func saveUtilization(_ samples: [UtilizationSample]) throws {
        let statement = try prepare("INSERT OR REPLACE INTO utilization_samples (sampled_at, memory, gpu, cpu) VALUES (?, ?, ?, ?)")
        defer { sqlite3_finalize(statement) }
        for sample in samples {
            sqlite3_bind_double(statement, 1, sample.date.timeIntervalSince1970)
            if let memory = sample.memory { sqlite3_bind_int(statement, 2, Int32(memory)) }
            if let gpu = sample.gpu { sqlite3_bind_int(statement, 3, Int32(gpu)) }
            if let cpu = sample.cpu { sqlite3_bind_int(statement, 4, Int32(cpu)) }
            try finish(statement)
        }
    }

    func utilizationHistory(in range: DateInterval) throws -> [UtilizationSample] {
        let statement = try prepare("""
            SELECT sampled_at, memory, gpu, cpu FROM utilization_samples
            WHERE sampled_at >= ? AND sampled_at < ? ORDER BY sampled_at
            """)
        defer { sqlite3_finalize(statement) }
        bind(range, to: statement, at: 1)
        var result: [UtilizationSample] = []
        while try next(statement) {
            result.append(UtilizationSample(
                date: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                memory: sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil : Int(sqlite3_column_int(statement, 1)),
                gpu: sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : Int(sqlite3_column_int(statement, 2)),
                cpu: sqlite3_column_type(statement, 3) == SQLITE_NULL ? nil : Int(sqlite3_column_int(statement, 3))
            ))
        }
        return result
    }

    func hasExcludedDailyRecords(source: TrafficSource?, period: HistoryPeriod) throws -> Bool {
        if source == .applications {
            return try hasExcludedDailyRecords(source: .processes, period: period) ||
                hasExcludedDailyRecords(source: .mihomo, period: period)
        }
        return try hasExcludedDailyRecords(
            sql: source == nil
                ? "SELECT 1 FROM resource_usage WHERE day IN (?, ?) AND (cpu_duration > 0 OR energy_samples > 0) LIMIT 1"
                : "SELECT 1 FROM usage WHERE day IN (?, ?) AND source = ? LIMIT 1",
            source: source, period: period)
    }

    private func hasExcludedDailyRecords(sql: String, source: TrafficSource?, period: HistoryPeriod) throws -> Bool {
        let start = period.range.start
        let end = period.range.end
        let startsMidday = start != dates.calendar.startOfDay(for: start)
        let endsMidday = end != dates.calendar.startOfDay(for: end)
        guard startsMidday || endsMidday else { return false }
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        if startsMidday { bind(dates.dayKey(start), to: statement, at: 1) }
        if endsMidday { bind(dates.dayKey(end), to: statement, at: 2) }
        if let source { bind(source.rawValue, to: statement, at: 3) }
        return try next(statement)
    }

    func history(source: TrafficSource, period: HistoryPeriod, now: Date = .now) throws -> TrafficHistory {
        if source == .applications {
            return try applicationTraffic(period: period, now: now, includeTrend: false).history
        }
        let totals = try prepare("""
            SELECT app_id, max(name), sum(down), sum(up) FROM (
                SELECT app_id, name, down, up FROM traffic_minutes WHERE source = ?1 AND minute >= ?2 AND minute < ?3
                UNION ALL
                SELECT app_id, name, down, up FROM usage WHERE source = ?1 AND day >= ?4 AND day < ?5
            )
            GROUP BY app_id ORDER BY sum(down) + sum(up) DESC, max(name)
            """)
        defer { sqlite3_finalize(totals) }
        let fullDays = dates.fullDays(in: period.range)
        bind(source.rawValue, to: totals, at: 1)
        bind(period.range, to: totals, at: 2)
        bindDays(fullDays, to: totals, at: 4)
        var result = TrafficHistory()
        while try next(totals) {
            guard let id = sqlite3_column_text(totals, 0), let name = sqlite3_column_text(totals, 1) else { continue }
            result.rows.append(TrafficRow(
                app: Application(id: String(cString: id), name: String(cString: name)),
                bytes: Bytes(down: UInt64(clamping: sqlite3_column_int64(totals, 2)),
                             up: UInt64(clamping: sqlite3_column_int64(totals, 3)))
            ))
        }

        let ranges = try recordedRanges(source: source, range: period.range, now: now)
            + recordedRanges(source: source, range: fullDays, now: now, legacy: true)
        let coverage = summarizeCoverage(ranges, in: period.range, now: now)
        result.missing = coverage.missing
        result.observedSeconds = coverage.observedSeconds
        return result
    }

    private func recordedRanges(source: TrafficSource, range: DateInterval, now: Date, legacy: Bool = false) throws -> [DateInterval] {
        let end = min(range.end, now)
        guard range.start < end else { return [] }
        let statement = try prepare("""
            SELECT started, ended FROM coverage
            WHERE source = ? AND ended > ? AND started < ? ORDER BY started
            """)
        defer { sqlite3_finalize(statement) }
        bind(legacy ? source.rawValue : minuteSource(source), to: statement, at: 1)
        sqlite3_bind_double(statement, 2, range.start.timeIntervalSince1970)
        sqlite3_bind_double(statement, 3, end.timeIntervalSince1970)
        var intervals: [DateInterval] = []
        while try next(statement) {
            let lower = max(range.start, Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)))
            let upper = min(end, Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)))
            if lower < upper { intervals.append(DateInterval(start: lower, end: upper)) }
        }
        return intervals
    }

    private func summarizeCoverage(_ intervals: [DateInterval], in range: DateInterval, now: Date) -> TrafficHistory {
        var result = TrafficHistory()
        let end = min(range.end, now)
        guard range.start < end else { return result }
        var coveredThrough = range.start
        for interval in intervals.sorted(by: { $0.start < $1.start }) {
            if interval.start > coveredThrough {
                result.missing.append(DateInterval(start: coveredThrough, end: interval.start))
            }
            result.observedSeconds += max(0, interval.end.timeIntervalSince(max(coveredThrough, interval.start)))
            coveredThrough = max(coveredThrough, interval.end)
        }
        if coveredThrough < end { result.missing.append(DateInterval(start: coveredThrough, end: end)) }
        return result
    }

    func applicationTraffic(period: HistoryPeriod, now: Date = .now, includeTrend: Bool = true,
                            includeTargets: Bool = false, targetApp: String? = nil, includeRows: Bool = true) throws
        -> (history: TrafficHistory, points: [(date: Date, bytes: Bytes)]) {
        let range = period.range
        let fullDays = dates.fullDays(in: range)
        let nativeCoverage = try recordedRanges(source: .processes, range: range, now: now)
        let proxyCoverage = try recordedRanges(source: .mihomo, range: range, now: now)
        let minuteCoverage = nativeCoverage + proxyCoverage
        let dailyCoverage = includeRows ? try recordedRanges(source: .processes, range: fullDays, now: now, legacy: true)
            + recordedRanges(source: .mihomo, range: fullDays, now: now, legacy: true) : []
        var history = summarizeCoverage(minuteCoverage + dailyCoverage, in: range, now: now)
        var accumulated = TrafficAccumulation()

        try forEachApplicationMinute(in: range, now: now,
                                     includeTargets: includeTargets, targetApp: targetApp) { minute, rows, physical in
            accumulated.accumulate(rows, minute: minute, physical: physical,
                includeTrend: includeTrend, includeRows: includeRows, includeTargets: includeTargets)
        }

        if includeRows {
            // The legacy store has day-level data only. Do not attribute those totals to individual minutes.
            let legacy = try prepare("""
                SELECT day, source, app_id, name, down, up FROM usage
                WHERE source IN (?3, ?4) AND day >= ?1 AND day < ?2 ORDER BY day, source, app_id
                """)
            defer { sqlite3_finalize(legacy) }
            bindDays(fullDays, to: legacy, at: 1)
            bind(TrafficSource.processes.rawValue, to: legacy, at: 3)
            bind(TrafficSource.mihomo.rawValue, to: legacy, at: 4)
            var day: String?
            var native: [TrafficRow] = []
            var proxy: [TrafficRow] = []
            func flushDay() {
                accumulated.accumulate(ApplicationTraffic.merge(native: native, proxy: proxy.isEmpty ? nil : proxy), minute: nil,
                                       includeTrend: includeTrend, includeRows: includeRows, includeTargets: includeTargets)
                native.removeAll(keepingCapacity: true)
                proxy.removeAll(keepingCapacity: true)
            }
            while try next(legacy) {
                guard let key = sqlite3_column_text(legacy, 0), let source = sqlite3_column_text(legacy, 1),
                      let id = sqlite3_column_text(legacy, 2), let name = sqlite3_column_text(legacy, 3) else { continue }
                let current = String(cString: key)
                if let day, day != current { flushDay() }
                day = current
                let row = TrafficRow(app: .init(id: String(cString: id), name: String(cString: name)),
                    bytes: .init(down: UInt64(clamping: sqlite3_column_int64(legacy, 4)),
                                 up: UInt64(clamping: sqlite3_column_int64(legacy, 5))))
                if String(cString: source) == TrafficSource.mihomo.rawValue { proxy.append(row) }
                else { native.append(row) }
            }
            if day != nil { flushDay() }
        }
        if includeTrend {
            for interval in minuteCoverage {
                try Task.checkCancellation()
                var date = HistoryCalendar.minuteStart(interval.start)
                while date < interval.end {
                    if accumulated.points[date] == nil { accumulated.points[date] = Bytes() }
                    date = date.addingTimeInterval(HistoryCalendar.minute)
                }
            }
        }
        history.rows = accumulated.totals.values.map { value in
            var row = value
            row.destinations = (accumulated.targets[row.id] ?? [:]).map { .init(endpoint: $0.key, bytes: $0.value) }
            row.executors = accumulated.executors[row.id]?.map {
                TrafficRow(app: $0.key, bytes: $0.value.bytes, destinations: $0.value.destinations)
            }.sorted { $0.bytes.total == $1.bytes.total ? $0.id < $1.id : $0.bytes.total > $1.bytes.total }
            return row
        }.sorted { $0.bytes.total == $1.bytes.total ? $0.id < $1.id : $0.bytes.total > $1.bytes.total }
        if accumulated.reconciliation.comparedMinutes > 0 {
            history.reconciliation = accumulated.reconciliation
        }
        return (history, accumulated.points.map { (date: $0.key, bytes: $0.value) }.sorted { $0.date < $1.date })
    }

    private func forEachApplicationMinute(in range: DateInterval, now: Date,
                                          includeTargets: Bool, targetApp: String?,
                                          consume: (Date, [TrafficRow], Bytes?) -> Void) throws {
        guard !includeTargets, range.duration <= Double(Self.maximumTrafficHours) * Self.trafficHour,
              range.start == HistoryCalendar.minuteStart(range.start), range.end == HistoryCalendar.minuteStart(range.end) else {
            try readApplicationMinutes(in: range, now: now, includeTargets: includeTargets,
                                       targetApp: targetApp, consume: consume)
            return
        }
        var start = Date(timeIntervalSince1970: floor(range.start.timeIntervalSince1970 / Self.trafficHour) * Self.trafficHour)
        while start < range.end {
            try Task.checkCancellation()
            let hour = DateInterval(start: start, duration: Self.trafficHour)
            if hour.end <= now {
                let minutes = try cachedApplicationHour(hour, now: now)
                for minute in minutes where minute.date >= range.start && minute.date < range.end {
                    consume(minute.date, minute.rows, minute.physical)
                }
            } else if let slice = hour.intersection(with: range), slice.duration > 0 {
                // Live data is mutable; the write-through cache contains completed hours only.
                try readApplicationMinutes(in: slice, now: now, includeTargets: false,
                                           targetApp: nil, consume: consume)
            }
            start = hour.end
        }
    }

    private func cachedApplicationHour(_ hour: DateInterval, now: Date) throws -> [MergedTrafficMinute] {
        if let cached = trafficHours[hour.start] {
            trafficHourOrder.removeAll { $0 == hour.start }
            trafficHourOrder.append(hour.start)
            return cached.minutes
        }
        var minutes: [MergedTrafficMinute] = []
        var rowCount = 0
        try readApplicationMinutes(in: hour, now: now, includeTargets: false, targetApp: nil) { date, rows, physical in
            minutes.append(.init(date: date, rows: rows, physical: physical))
            rowCount += rows.reduce(0) { $0 + 1 + ($1.executors?.count ?? 0) }
        }
        guard rowCount <= Self.maximumTrafficRows else { return minutes }
        while trafficHours.count >= Self.maximumTrafficHours || cachedTrafficRows + rowCount > Self.maximumTrafficRows {
            guard let first = trafficHourOrder.first else { break }
            removeTrafficHour(first)
        }
        trafficHours[hour.start] = TrafficHour(minutes: minutes, rowCount: rowCount)
        trafficHourOrder.append(hour.start)
        cachedTrafficRows += rowCount
        return minutes
    }

    private func removeTrafficHour(_ hour: Date) {
        if let removed = trafficHours.removeValue(forKey: hour) { cachedTrafficRows -= removed.rowCount }
        trafficHourOrder.removeAll { $0 == hour }
    }

    private func readApplicationMinutes(in range: DateInterval, now: Date,
                                        includeTargets: Bool, targetApp: String?,
                                        consume: (Date, [TrafficRow], Bytes?) -> Void) throws {
        let proxyCoverage = try recordedRanges(source: .mihomo, range: range, now: now)
        var proxyCursor = CoverageCursor(proxyCoverage)
        var appCursor = CoverageCursor(try recordedRanges(source: .processes, range: range, now: now) + proxyCoverage)
        var interfaceCursor = CoverageCursor(try recordedRanges(source: .interfaces, range: range, now: now))
        let directColumns = hasDirectHistory ? "d.down, d.up" : "NULL, NULL"
        let directJoin = hasDirectHistory
            ? "LEFT JOIN direct_traffic_minutes d ON t.source = ?3 AND t.minute = d.minute AND t.app_id = d.app_id"
            : ""
        let samples = try prepare("""
            SELECT t.minute, t.source, t.app_id, t.name, t.down, t.up, \(directColumns)
            FROM traffic_minutes t \(directJoin)
            WHERE t.source IN (?3, ?4, ?5) AND t.minute >= ?1 AND t.minute < ?2
            ORDER BY t.minute, t.source, t.app_id
            """)
        defer { sqlite3_finalize(samples) }
        bind(range, to: samples, at: 1)
        bind(TrafficSource.processes.rawValue, to: samples, at: 3)
        bind(TrafficSource.mihomo.rawValue, to: samples, at: 4)
        bind(TrafficSource.interfaces.rawValue, to: samples, at: 5)

        let attribution = try hasInitiatorHistory ? prepare("""
            SELECT minute, source, executor_id, app_id, name, \(includeTargets ? "endpoint" : "NULL"), down, up
            FROM initiator_minutes WHERE minute >= ?1 AND minute < ?2 ORDER BY minute
            """) : nil
        defer { if let attribution { sqlite3_finalize(attribution) } }
        var hasAttribution = false
        if let attribution {
            bind(range, to: attribution, at: 1)
            hasAttribution = try next(attribution)
        }

        let directTargets = hasDirectHistory ? """
            UNION ALL
            SELECT minute, 2, app_id, endpoint, down, up FROM direct_destination_minutes
            WHERE minute >= ?1 AND minute < ?2 AND (?3 IS NULL OR app_id = ?3)
            """ : ""
        let destinationSamples: OpaquePointer? = try includeTargets ? prepare("""
            SELECT minute, 0 AS proxy, app_id, endpoint, down, up FROM destination_minutes
            WHERE minute >= ?1 AND minute < ?2 AND (?3 IS NULL OR app_id = ?3)
            UNION ALL
            SELECT minute, 1, app_id, endpoint, down, up FROM proxy_destination_minutes
            WHERE minute >= ?1 AND minute < ?2 AND (?3 IS NULL OR app_id = ?3)
            \(directTargets)
            ORDER BY 1, 2, 3
            """) : nil
        defer { if let destinationSamples { sqlite3_finalize(destinationSamples) } }
        var hasTarget = false
        if let destinationSamples {
            bind(range, to: destinationSamples, at: 1)
            if let targetApp { bind(targetApp, to: destinationSamples, at: 3) }
            else { sqlite3_bind_null(destinationSamples, 3) }
            hasTarget = try next(destinationSamples)
        }

        var minute: Date?
        var native: [TrafficRow] = []
        var proxy: [TrafficRow] = []
        var physical = Bytes()
        // Idle minutes have coverage but no byte rows. Skip gaps between recorded intervals.
        var idleStart = HistoryCalendar.minuteStart(range.start)
        func includeIdleMinutes(before end: Date) {
            while idleStart < end {
                let app = appCursor.at(idleStart)
                let interface = interfaceCursor.at(idleStart)
                if app.complete && interface.complete { consume(idleStart, [], Bytes()) }
                idleStart = max(idleStart.addingTimeInterval(HistoryCalendar.minute),
                                HistoryCalendar.minuteStart(max(app.start, interface.start)))
            }
        }
        func flushMinute(_ date: Date) throws {
            includeIdleMinutes(before: date)
            idleStart = date.addingTimeInterval(HistoryCalendar.minute)
            if let attribution, hasAttribution {
                var owners: [String: [String: [Application: TrafficBreakdown]]] = [:]
                while hasAttribution, sqlite3_column_double(attribution, 0) <= date.timeIntervalSince1970 {
                    if sqlite3_column_double(attribution, 0) == date.timeIntervalSince1970,
                       let source = sqlite3_column_text(attribution, 1), let executor = sqlite3_column_text(attribution, 2),
                       let id = sqlite3_column_text(attribution, 3), let name = sqlite3_column_text(attribution, 4) {
                        let owner = Application(id: String(cString: id), name: String(cString: name))
                        let bytes = Bytes(down: UInt64(clamping: sqlite3_column_int64(attribution, 6)),
                                          up: UInt64(clamping: sqlite3_column_int64(attribution, 7)))
                        var portion = TrafficBreakdown(bytes: bytes)
                        if let endpoint = sqlite3_column_text(attribution, 5), endpoint.pointee != 0 {
                            portion.targets[String(cString: endpoint)] = bytes
                        }
                        owners[String(cString: source), default: [:]][String(cString: executor), default: [:]][owner, default: .init()].add(portion)
                    }
                    hasAttribution = try next(attribution)
                }
                for i in native.indices { native[i].initiators = owners[TrafficSource.processes.rawValue]?[native[i].id] ?? [:] }
                for i in proxy.indices { proxy[i].initiators = owners[TrafficSource.mihomo.rawValue]?[proxy[i].id] ?? [:] }
            }
            if let destinationSamples {
                var nativeTargets: [String: [DestinationTraffic]] = [:]
                var proxyTargets: [String: [DestinationTraffic]] = [:]
                var directTargets: [String: [String: Bytes]] = [:]
                while hasTarget, sqlite3_column_double(destinationSamples, 0) <= date.timeIntervalSince1970 {
                    if sqlite3_column_double(destinationSamples, 0) == date.timeIntervalSince1970,
                       let app = sqlite3_column_text(destinationSamples, 2),
                       let endpoint = sqlite3_column_text(destinationSamples, 3) {
                        let entry = DestinationTraffic(endpoint: String(cString: endpoint),
                            bytes: Bytes(down: UInt64(clamping: sqlite3_column_int64(destinationSamples, 4)),
                                         up: UInt64(clamping: sqlite3_column_int64(destinationSamples, 5))))
                        switch sqlite3_column_int(destinationSamples, 1) {
                        case 1:
                            proxyTargets[String(cString: app), default: []].append(entry)
                        case 2:
                            directTargets[String(cString: app), default: [:]][entry.endpoint] = entry.bytes
                        default:
                            nativeTargets[String(cString: app), default: []].append(entry)
                        }
                    }
                    hasTarget = try next(destinationSamples)
                }
                for index in native.indices {
                    let id = native[index].id
                    native[index].destinations = nativeTargets[id] ?? []
                    native[index].direct?.targets = directTargets[id] ?? [:]
                }
                for index in proxy.indices { proxy[index].destinations = proxyTargets[proxy[index].id] ?? [] }
            }
            let proxyObserved = !proxy.isEmpty || proxyCursor.at(date).observed
            let app = appCursor.at(date)
            let interface = interfaceCursor.at(date)
            let comparable = app.complete && interface.complete ? physical : nil
            if app.observed || !native.isEmpty || !proxy.isEmpty {
                consume(date, ApplicationTraffic.merge(native: native, proxy: proxyObserved ? proxy : nil,
                                                       physical: comparable), comparable)
            }
            native.removeAll(keepingCapacity: true)
            proxy.removeAll(keepingCapacity: true)
            physical = Bytes()
        }

        while try next(samples) {
            let date = Date(timeIntervalSince1970: sqlite3_column_double(samples, 0))
            if let previous = minute, previous != date { try flushMinute(previous) }
            minute = date
            guard let source = sqlite3_column_text(samples, 1), let id = sqlite3_column_text(samples, 2),
                  let name = sqlite3_column_text(samples, 3) else { continue }
            var row = TrafficRow(app: .init(id: String(cString: id), name: String(cString: name)),
                bytes: .init(down: UInt64(clamping: sqlite3_column_int64(samples, 4)),
                             up: UInt64(clamping: sqlite3_column_int64(samples, 5))))
            switch String(cString: source) {
            case TrafficSource.mihomo.rawValue:
                proxy.append(row)
            case TrafficSource.interfaces.rawValue:
                physical = physical + row.bytes
            default:
                if sqlite3_column_type(samples, 6) != SQLITE_NULL {
                    row.direct = TrafficBreakdown(bytes: .init(
                        down: UInt64(clamping: sqlite3_column_int64(samples, 6)),
                        up: UInt64(clamping: sqlite3_column_int64(samples, 7))))
                }
                native.append(row)
            }
        }
        if let minute { try flushMinute(minute) }
        includeIdleMinutes(before: range.end)
    }

    // Daily records can only contribute coverage for complete dates.
    private func minuteSource(_ source: TrafficSource) -> String { "minute:\(source.rawValue)" }

    private func bind(_ range: DateInterval, to statement: OpaquePointer, at index: Int32) {
        sqlite3_bind_double(statement, index, range.start.timeIntervalSince1970)
        sqlite3_bind_double(statement, index + 1, range.end.timeIntervalSince1970)
    }

    private func bindDays(_ range: DateInterval, to statement: OpaquePointer, at index: Int32) {
        bind(dates.dayKey(range.start), to: statement, at: index)
        bind(dates.dayKey(range.end), to: statement, at: index + 1)
    }

    private func prepare(_ statement: String) throws -> OpaquePointer {
        var pointer: OpaquePointer?
        guard sqlite3_prepare_v2(connection.handle, statement, -1, &pointer, nil) == SQLITE_OK,
              let pointer else { throw DatabaseError.operation }
        return pointer
    }

    private func bind(_ value: String, to statement: OpaquePointer, at index: Int32) {
        sqlite3_bind_text(statement, index, value, -1, transient)
    }

    private func finish(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else { throw DatabaseError.operation }
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
    }

    private func next(_ statement: OpaquePointer) throws -> Bool {
        try Task.checkCancellation()
        sqlite3_progress_handler(connection.handle, 16_384, { _ in Task.isCancelled ? 1 : 0 }, nil)
        defer { sqlite3_progress_handler(connection.handle, 0, nil, nil) }
        return switch sqlite3_step(statement) {
        case SQLITE_ROW: true
        case SQLITE_DONE: false
        default: throw DatabaseError.operation
        }
    }
}

extension HistoryDatabase {
    struct Space: Sendable {
        let location: URL?
        let databaseBytes: Int64
        let reclaimableBytes: Int64
    }
    /// SQLite free pages, not an estimate based on the number of rows. No history is deleted.
    func storageSpace() throws -> Space {
        func value(_ sql: String) throws -> Int64 {
            let s = try prepare(sql)
            defer { sqlite3_finalize(s) }
            guard sqlite3_step(s) == SQLITE_ROW else { throw DatabaseError.operation }
            return sqlite3_column_int64(s, 0)
        }
        let page = try value("PRAGMA main.page_size")
        let path = sqlite3_db_filename(connection.handle, "main").map { String(cString: $0) }
        let location = path.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        return try .init(location: location, databaseBytes: page * value("PRAGMA main.page_count"),
                         reclaimableBytes: page * value("PRAGMA main.freelist_count"))
    }

    enum MaintenanceError: LocalizedError {
        case notEnoughSpace
        var errorDescription: String? { L10n.text("临时空间不足或不可确认，未压缩数据库。") }
    }
    func reclaimUnusedPages() throws -> Int64 {
        let before = try storageSpace()
        guard before.reclaimableBytes > 0 else { return 0 }
        guard let path = sqlite3_db_filename(connection.handle, "main") else { throw DatabaseError.operation }
        let url = URL(fileURLWithPath: String(cString: path))
        guard let available = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
              available > before.databaseBytes * 2 + 16 * 1024 * 1024 else { throw MaintenanceError.notEnoughSpace }
        // Actor serialization and SQLite locking protect sampling and other readers; never unlink WAL files.
        try connection.execute("VACUUM main")
        return try max(0, before.databaseBytes - storageSpace().databaseBytes)
    }
}
