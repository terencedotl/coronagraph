import Foundation

struct QueryError: LocalizedError {
    let message: String
    var serviceUnavailable = false
    var errorDescription: String? { message }
}

enum QueryEndpoint: String, CaseIterable {
    case summary = "traffic/summary"
    case applications = "traffic/applications"
    case destinations = "traffic/destinations"
    case trend = "traffic/trend"
    case cpu = "resources/cpu"
    case memory = "resources/memory"
    case gpu = "resources/gpu"
    case energy = "resources/energy"
    case battery = "resources/battery"
    case utilization = "resources/utilization"
    case latest = "metrics/latest"
}

struct QueryRequest {
    let endpoint: QueryEndpoint
    let period: HistoryPeriod
    let source: TrafficSource
    let appID: String?
    let onlyBattery: Bool

    init(endpoint: QueryEndpoint, options: [String: String], dates: HistoryCalendar, now: Date) throws {
        self.endpoint = endpoint
        var allowed: Set<String> = ["range", "from", "to"]
        if endpoint == .applications || endpoint == .trend { allowed.insert("source") }
        if endpoint == .destinations { allowed.insert("app-id") }
        if endpoint == .energy { allowed.insert("only-battery") }
        if let unknown = options.keys.sorted().first(where: { !allowed.contains($0) }) {
            throw QueryError(message: "Unsupported option: \(unknown)")
        }
        let range: DateInterval
        if options["from"] != nil || options["to"] != nil {
            let parser = ISO8601DateFormatter()
            guard options["range"] == nil, let from = options["from"], let to = options["to"],
                  let start = parser.date(from: from), let end = parser.date(from: to), start < end,
                  HistoryCalendar.minuteStart(start) == start, HistoryCalendar.minuteStart(end) == end else {
                throw QueryError(message: "Use both --from and --to with ordered, minute-aligned ISO 8601 timestamps, without --range.")
            }
            range = DateInterval(start: start, end: end)
        } else {
            let preset: HistoryRangeSelection.Preset
            switch options["range"] ?? (endpoint == .latest ? "last-24h" : "today") {
            case "today": preset = .today
            case "yesterday": preset = .yesterday
            case "month": preset = .month
            case "last-24h": preset = .lastDay
            default: throw QueryError(message: "Range must be today, yesterday, month, or last-24h.")
            }
            range = HistoryRangeSelection.preset(preset).range(at: now, dates: dates)
        }
        period = HistoryPeriod(range: range)
        let fallback: TrafficSource = endpoint == .summary || endpoint == .trend ? .interfaces : .applications
        if let value = options["source"] {
            guard let selected = TrafficSource(rawValue: value), endpoint != .applications || selected != .interfaces else {
                throw QueryError(message: "Invalid traffic source for this endpoint.")
            }
            source = selected
        } else {
            source = fallback
        }
        if options["app-id"] == "" { throw QueryError(message: "An application ID cannot be empty.") }
        appID = options["app-id"]
        switch options["only-battery"] {
        case nil, "false": onlyBattery = false
        case "true": onlyBattery = true
        default: throw QueryError(message: "only-battery must be true or false.")
        }
    }
}

struct QueryService: Sendable {
    let path: String
    let dates: HistoryCalendar

    static func local() throws -> Self {
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: false)
        let zone = UserDefaults(suiteName: "com.yoonshi.PulseAtlas")?.string(forKey: "historyTimeZone")
            .flatMap(TimeZone.init(identifier:)) ?? .current
        return Self(path: support.appending(path: "PulseAtlas/traffic.sqlite3").path,
                    dates: HistoryCalendar(timeZone: zone))
    }

    struct Range: Encodable {
        let start: Date
        let end: Date

        init(_ range: DateInterval) {
            start = range.start
            end = range.end
        }
    }

    private struct Response<Payload: Encodable>: Encodable {
        let schemaVersion = 1
        let endpoint: String
        let range: Range
        let timeZone: String
        let asOf: Date
        let data: Payload
    }

    private struct TrafficData: Encodable {
        let source: String
        let total: Bytes?
        let observedSeconds: TimeInterval
        let missing: [Range]
        let rows: [TrafficRow]
        let reconciliation: TrafficReconciliation?

        init(_ history: TrafficHistory, source: TrafficSource) {
            self.source = source.rawValue
            total = history.recordedTotal
            observedSeconds = history.observedSeconds
            missing = history.missing.map(Range.init)
            rows = history.rows
            reconciliation = history.reconciliation
        }
    }

    private struct DestinationRow: Encodable {
        let app: Application
        let bytes: Bytes
        let executors: [TrafficRow]?
        let destinations: [DestinationTraffic]
        let unattributed: Bytes

        init(_ row: TrafficRow) {
            app = row.app
            bytes = row.bytes
            executors = row.executors
            let breakdown = row.destinationBreakdown(row.destinations)
            destinations = breakdown.known.sorted {
                $0.bytes.total == $1.bytes.total ? $0.endpoint < $1.endpoint : $0.bytes.total > $1.bytes.total
            }
            unattributed = breakdown.unattributed
        }
    }

    private struct DestinationData: Encodable {
        let observedSeconds: TimeInterval
        let missing: [Range]
        let rows: [DestinationRow]
    }

    private struct TrafficPoint: Encodable {
        let date: Date
        let bytes: Bytes
    }

    private struct TrendData: Encodable {
        let source: String
        let points: [TrafficPoint]
        let missing: [Range]
        let observedSeconds: TimeInterval
        let reconciliation: TrafficReconciliation?
    }

    private struct LatestData: Encodable {
        let utilization: UtilizationSample?
        let battery: BatterySample?
        let trafficMinute: TrafficPoint?
    }

    func query(endpoint: QueryEndpoint, options: [String: String], now: Date = .now) async throws -> Data {
        let request = try QueryRequest(endpoint: endpoint, options: options, dates: dates, now: now)
        let database: HistoryDatabase
        do {
            database = try HistoryDatabase(path: path, dates: dates, readOnly: true)
        } catch {
            throw QueryError(message: "Cannot open Coronagraph history. Start Coronagraph to create or update its database.",
                             serviceUnavailable: true)
        }
        let period = request.period
        let range = period.range
        func encode<T: Encodable>(_ data: T) throws -> Data {
            try Self.encode(Response(endpoint: endpoint.rawValue, range: Range(range),
                timeZone: dates.calendar.timeZone.identifier, asOf: now, data: data))
        }
        switch endpoint {
        case .summary, .applications:
            let history = try await database.history(source: request.source, period: period, now: now)
            return try encode(TrafficData(history, source: request.source))
        case .destinations:
            let report = try await database.applicationTraffic(period: period, now: now, includeTrend: false,
                includeTargets: true, targetApp: request.appID)
            let history = report.history
            let rows = history.rows.filter { request.appID == nil || $0.id == request.appID }
            return try encode(DestinationData(observedSeconds: history.observedSeconds,
                missing: history.missing.map(Range.init), rows: rows.map(DestinationRow.init)))
        case .trend:
            let history: TrafficHistory
            let points: [(date: Date, bytes: Bytes)]
            if request.source == .applications {
                let report = try await database.applicationTraffic(period: period, now: now)
                history = report.history
                points = report.points
            } else {
                history = try await database.history(source: request.source, period: period, now: now)
                points = try await database.trafficDirectionTrend(source: request.source, in: range)
            }
            return try encode(TrendData(source: request.source.rawValue,
                points: points.map { TrafficPoint(date: $0.date, bytes: $0.bytes) },
                missing: history.missing.map(Range.init), observedSeconds: history.observedSeconds,
                reconciliation: history.reconciliation))
        case .cpu:
            return try encode(try await database.cpuHistory(period: period).sorted {
                ($0.cpuSeconds ?? 0, $0.id) > ($1.cpuSeconds ?? 0, $1.id)
            })
        case .memory:
            var history = try await database.memoryAverageHistory(period: period)
            history.minuteRows.sort { ($0.memoryBytes ?? 0, $0.id) > ($1.memoryBytes ?? 0, $1.id) }
            history.dailyRows.sort { ($0.memoryBytes ?? 0, $0.id) > ($1.memoryBytes ?? 0, $1.id) }
            return try encode(history)
        case .gpu:
            return try encode(try await database.gpuHistory(period: period).sorted {
                ($0.gpuActivity ?? 0, $0.id) > ($1.gpuActivity ?? 0, $1.id)
            })
        case .energy:
            return try encode(try await database.energyHistory(period: period, onlyBattery: request.onlyBattery).sorted {
                ($0.cpuJoules ?? 0, $0.id) > ($1.cpuJoules ?? 0, $1.id)
            })
        case .battery:
            return try encode(try await database.batteryHistory(in: range))
        case .utilization:
            return try encode(try await database.utilizationHistory(in: range))
        case .latest:
            let utilization = try await database.utilizationHistory(in: range).last
            let battery = try await database.batteryHistory(in: range).last
            let traffic = try await database.trafficDirectionTrend(source: .interfaces, in: range).last
            return try encode(LatestData(utilization: utilization, battery: battery,
                trafficMinute: traffic.map { TrafficPoint(date: $0.date, bytes: $0.bytes) }))
        }
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
