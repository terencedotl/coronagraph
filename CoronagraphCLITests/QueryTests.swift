import Darwin
import Foundation
import SQLite3
import Testing
@testable import CoronagraphCLI

@Suite struct QueryTests {
    private let dates = HistoryCalendar(timeZone: .gmt)
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func rollingDayMatchesTheStatisticsTimelineIncludingTheCurrentMinute() throws {
        for now in [start, start.addingTimeInterval(59)] {
            let request = try QueryRequest(endpoint: .applications, options: ["range": "last-24h"], dates: dates, now: now)
            #expect(request.period.range == HistoryRangeSelection.defaultTimeline.timelineRange(at: now, dates: dates))
            #expect(request.period.range.duration == 24 * 3600)
            #expect(request.period.range.end == start.addingTimeInterval(60))
        }
    }

    @Test func crossUserProcessIdentityHasVerifiedStartTime() throws {
        let rootStart = try #require(ProcessTraffic.processStart(pid: 1))
        #expect(rootStart < Date.now)
        #expect(ProcessTraffic.processStart(pid: 1) == rootStart)
        #expect(ProcessTraffic.processStart(pid: 0) == nil)
        #expect(ProcessTraffic.processStart(pid: Int32.max) == nil)
        let report = NettopReport(csv: ",bytes_in,bytes_out,\nlaunchd.1,10,20,\n",
                                  wallTime: .now, uptime: ProcessInfo.processInfo.systemUptime)
        let snapshot = try ProcessTraffic.deltaSnapshot(report)
        let daemon = try #require(snapshot.counters["launchd.1"])
        #expect(daemon.start == rootStart)
        #expect(daemon.app.hasKnownIdentity)
        #expect(daemon.app.name == "launchd")
    }

    @Test func unknownNativeForwardingDoesNotInflateMergedHistory() async throws {
        let database = try HistoryDatabase(path: ":memory:", dates: dates)
        let daemon = Application(id: "executable:nsurlsessiond", name: "nsurlsessiond")
        let end = start.addingTimeInterval(60)
        let unknown = TrafficRow(app: .unknown, bytes: .init(down: 1_103_280_000, up: 552_000_000))
        let proxyRows = [
            TrafficRow(app: daemon, bytes: .init(down: 554_740_000, up: 100_000)),
            TrafficRow(app: .unattributed, bytes: .init(down: 370_000, up: 10_000))
        ]
        try await database.save([
            (.interfaces, .init(start: start, end: end, elapsed: 60,
                                rows: [.init(app: .all, bytes: .init(down: 572_330_000, up: 200_000))])),
            (.processes, .init(start: start, end: end, elapsed: 60, rows: [unknown])),
            (.mihomo, .init(start: start, end: end, elapsed: 60, rows: proxyRows))
        ])
        let period = HistoryPeriod(range: .init(start: start, end: end))
        let merged = try await database.applicationTraffic(period: period, now: end)
        #expect(merged.history.total == Bytes(down: 572_330_000, up: 200_000))
        #expect(merged.points.first?.bytes == merged.history.total)
        #expect(merged.history.rows.first { $0.app == daemon }?.bytes == proxyRows[0].bytes)
        #expect(merged.history.rows.first { $0.app == .unattributed }?.bytes == proxyRows[1].bytes)
        #expect(merged.history.rows.first { $0.app == .unexplainedLink }?.bytes == Bytes(down: 17_220_000, up: 90_000))
        let raw = try await database.history(source: .processes, period: period, now: end)
        #expect(raw.rows == [unknown])
        #expect(ApplicationTraffic.merge(native: [unknown], proxy: nil) == [unknown])
    }

    @Test func readOnlyQueryReusesMergedHistoryAndDestinationAttribution() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "traffic.sqlite3").path
        let database = try HistoryDatabase(path: path, dates: dates)
        let app = Application(id: "bundle:test.app", name: "Example")
        let end = start.addingTimeInterval(60)
        let native = TrafficInterval(start: start, end: end, elapsed: 60, rows: [
            .init(app: app, bytes: .init(down: 70, up: 20),
                  destinations: [.init(endpoint: "127.0.0.1:7897", bytes: .init(down: 70, up: 20))])
        ])
        let proxy = TrafficInterval(start: start, end: end, elapsed: 60, rows: [
            .init(app: app, bytes: .init(down: 90, up: 10),
                  destinations: [.init(endpoint: "example.com", bytes: .init(down: 60, up: 10))])
        ])
        let physical = TrafficInterval(start: start, end: end, elapsed: 60, rows: [
            .init(app: .all, bytes: .init(down: 100, up: 25))
        ])
        try await database.save([(.processes, native), (.mihomo, proxy), (.interfaces, physical)])
        let readonly = try HistoryDatabase(path: path, dates: dates, readOnly: true)
        await #expect(throws: HistoryDatabase.DatabaseError.self) {
            try await readonly.save([(.interfaces, physical)])
        }
        let formatter = ISO8601DateFormatter()
        let options = ["from": formatter.string(from: start), "to": formatter.string(from: end)]
        let service = QueryService(path: path, dates: dates)
        func result(_ endpoint: QueryEndpoint, options: [String: String]) async throws -> [String: Any] {
            let json = try await service.query(endpoint: endpoint, options: options, now: end)
            let envelope = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
            #expect(envelope["schema_version"] as? Int == 1)
            return try #require(envelope["data"] as? [String: Any])
        }
        let summary = try await result(.summary, options: options)
        #expect(summary["total"] as? [String: Int] == ["down": 100, "up": 25])
        let apps = try await result(.applications, options: options)
        #expect(apps["total"] as? [String: Int] == ["down": 100, "up": 25])
        let reconciliation = try #require(apps["reconciliation"] as? [String: Any])
        #expect(reconciliation["unexplained"] as? [String: Int] == ["down": 10, "up": 5])
        let destinations = try await result(.destinations, options: options.merging(["app-id": app.id]) { $1 })
        let rows = try #require(destinations["rows"] as? [[String: Any]])
        #expect(rows.count == 1)
        let targets = try #require(rows.first?["destinations"] as? [[String: Any]])
        #expect(targets.first?["endpoint"] as? String == "example.com")
        #expect(rows.first?["unattributed"] as? [String: Int] == ["down": 30, "up": 10])
        let empty = try await result(.summary, options: ["from": formatter.string(from: end),
            "to": formatter.string(from: end.addingTimeInterval(60))])
        #expect(empty["total"] == nil)
    }

    @Test func readOnlyQueriesExposeInitiatorAndPreserveRawExecutor() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "traffic.sqlite3").path
        let database = try HistoryDatabase(path: path, dates: dates)
        let initiator = Application(id: "bundle:test.agent", name: "ChatGPT")
        let executor = Application(id: "tool", name: "curl")
        let bytes = Bytes(down: 42, up: 12)
        let traffic = TrafficBreakdown(bytes: bytes, targets: ["example.com": bytes])
        let end = start.addingTimeInterval(60)
        let interval = TrafficInterval(start: start, end: end, elapsed: 60, rows: [
            .init(app: executor, bytes: bytes, destinations: traffic.destinations, initiators: [initiator: traffic])
        ])
        try await database.save([(.mihomo, interval)])
        let service = QueryService(path: path, dates: dates)
        func firstRow(_ endpoint: QueryEndpoint, _ options: [String: String]) async throws -> [String: Any] {
            let data = try await service.query(endpoint: endpoint, options: options, now: end)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let result = try #require(json["data"] as? [String: Any])
            return try #require((result["rows"] as? [[String: Any]])?.first)
        }
        for endpoint in [QueryEndpoint.applications, .destinations] {
            let row = try await firstRow(endpoint, endpoint == .destinations ? ["app-id": initiator.id] : [:])
            #expect((row["app"] as? [String: String])?["name"] == "ChatGPT")
            let tool = try #require((row["executors"] as? [[String: Any]])?.first)
            #expect((tool["app"] as? [String: String])?["name"] == "curl")
            #expect((tool["bytes"] as? [String: Int]) == ["down": 42, "up": 12])
            if endpoint == .destinations {
                #expect((tool["destinations"] as? [[String: Any]])?.first?["endpoint"] as? String == "example.com")
            }
        }
        let raw = try await firstRow(.applications, ["source": "mihomo"])
        #expect((raw["app"] as? [String: String])?["name"] == "curl")
        #expect(raw["executors"] == nil)
    }

    @Test func interfaceClassificationAndCoverageReconcileWithoutRewritingRawHistory() async throws {
        let database = try HistoryDatabase(path: ":memory:", dates: dates)
        let directApp = Application(id: "direct", name: "Direct")
        let proxyApp = Application(id: "proxied", name: "Proxied")
        let legacyApp = Application(id: "legacy", name: "Legacy")
        let target = "192.0.2.1:443"
        let direct = TrafficRow(app: directApp, bytes: .init(down: 1_000, up: 2_000),
            destinations: [.init(endpoint: target, bytes: .init(down: 120, up: 30)),
                           .init(endpoint: "127.0.0.1:7897", bytes: .init(down: 880, up: 1_970))],
            direct: .init(bytes: .init(down: 120, up: 30), targets: [target: .init(down: 120, up: 30)]))
        let proxied = TrafficRow(app: proxyApp, bytes: .init(down: 2_000, up: 3_000), direct: .init())
        func interval(_ minute: Int, _ rows: [TrafficRow], duration: TimeInterval = 60) -> TrafficInterval {
            let date = start.addingTimeInterval(Double(minute) * 60)
            return .init(start: date, end: date.addingTimeInterval(duration), elapsed: duration, rows: rows)
        }
        func physical(_ minute: Int, _ bytes: Bytes, duration: TimeInterval = 60) -> (TrafficSource, TrafficInterval) {
            (.interfaces, interval(minute, [.init(app: .all, bytes: bytes)], duration: duration))
        }
        try await database.save([
            (.processes, interval(0, [direct, proxied])),
            (.mihomo, interval(0, [.init(app: proxyApp, bytes: .init(down: 80, up: 20),
                                       destinations: [.init(endpoint: "example.com", bytes: .init(down: 80, up: 20))])])),
            physical(0, .init(down: 230, up: 40)),
            (.processes, interval(1, [])), physical(1, .init(down: 7, up: 8)),
            (.processes, interval(2, [direct])), physical(2, .init(down: 500, up: 500), duration: 30),
            (.processes, interval(3, [direct], duration: 30)), physical(3, .init(down: 500, up: 500)),
            (.processes, interval(4, [.init(app: legacyApp, bytes: .init(down: 25, up: 5))])),
            physical(4, .init(down: 50, up: 8)),
            physical(5, .init(down: 1_000, up: 1_000))
        ])
        let period = HistoryPeriod(range: .init(start: start, duration: 360))
        let now = start.addingTimeInterval(7_200)
        let report = try await database.applicationTraffic(period: period, now: now, includeTargets: true)
        let cached = try await database.applicationTraffic(period: period, now: now)
        let rows = Dictionary(uniqueKeysWithValues: report.history.rows.map { ($0.id, $0) })
        #expect(rows[directApp.id]?.bytes == Bytes(down: 360, up: 90))
        #expect(rows[directApp.id]?.destinations == [.init(endpoint: target, bytes: .init(down: 360, up: 90))])
        #expect(rows[proxyApp.id]?.bytes == Bytes(down: 80, up: 20))
        #expect(rows[legacyApp.id]?.bytes == Bytes(down: 25, up: 5))
        #expect(rows[Application.unexplainedLink.id]?.bytes == Bytes(down: 62, up: 11))
        #expect(report.history.reconciliation?.comparedMinutes == 3)
        #expect(report.history.reconciliation?.excess == Bytes(up: 10))
        #expect(report.history.reconciliation?.unexplained == Bytes(down: 62, up: 11))
        #expect(report.history.missing == [.init(start: start.addingTimeInterval(210), duration: 30),
                                           .init(start: start.addingTimeInterval(300), duration: 60)])
        #expect(report.points.map(\.bytes) == cached.points.map(\.bytes))
        #expect(report.history.total == cached.history.total)
        #expect(report.history.total == report.points.reduce(Bytes()) { $0 + $1.bytes })
        let raw = try await database.history(source: .processes, period: period, now: now)
        #expect(raw.rows.first { $0.id == directApp.id }?.bytes == Bytes(down: 3_000, up: 6_000))
        let rawTargets = try await database.destinationHistory(appID: directApp.id, period: period, source: .processes)
        #expect(rawTargets.rows.contains { $0.endpoint == "127.0.0.1:7897" })
        // A delayed physical write invalidates the completed-hour reconciliation cache.
        try await database.save([physical(0, .init(down: 10, up: 1))])
        let refreshed = try await database.applicationTraffic(period: period, now: now)
        #expect(refreshed.history.reconciliation?.unexplained.down == 72)
        #expect(refreshed.history.reconciliation?.excess.up == 9)
    }

    @Test func legacyReadOnlyDatabaseDoesNotRequireNewInterfaceTables() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "legacy.sqlite3").path
        let database = try HistoryDatabase(path: path, dates: dates)
        let app = Application(id: "legacy", name: "Legacy")
        let end = start.addingTimeInterval(60)
        try await database.save([(.processes, .init(start: start, end: end, elapsed: 60,
            rows: [.init(app: app, bytes: .init(down: 20))]))])
        var handle: OpaquePointer?
        #expect(sqlite3_open(path, &handle) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        #expect(sqlite3_exec(handle, "DROP TABLE direct_traffic_minutes; DROP TABLE direct_destination_minutes;",
                            nil, nil, nil) == SQLITE_OK)
        let readonly = try HistoryDatabase(path: path, dates: dates, readOnly: true)
        let period = HistoryPeriod(range: .init(start: start, end: end))
        let report = try await readonly.applicationTraffic(period: period, now: end, includeTargets: true)
        #expect(report.history.rows == [.init(app: app, bytes: .init(down: 20))])
        #expect(report.history.reconciliation == nil)
    }

    @Test func classifiedTrafficAcrossMinuteBoundaryPreservesRawAndDirectTotals() async throws {
        let database = try HistoryDatabase(path: ":memory:", dates: dates)
        let app = Application(id: "cross-minute", name: "Cross Minute")
        let directTarget = "192.0.2.1:443"
        let row = TrafficRow(app: app, bytes: .init(down: 101, up: 81),
            destinations: [.init(endpoint: directTarget, bytes: .init(down: 61, up: 21)),
                           .init(endpoint: "127.0.0.1:7897", bytes: .init(down: 40, up: 60))],
            direct: .init(bytes: .init(down: 61, up: 21), targets: [directTarget: .init(down: 61, up: 21)]))
        try await database.save([(.processes, .init(start: start.addingTimeInterval(59),
            end: start.addingTimeInterval(61), elapsed: 2, rows: [row]))])
        let period = HistoryPeriod(range: .init(start: start, duration: 120))
        let report = try await database.applicationTraffic(period: period,
            now: start.addingTimeInterval(120), includeTargets: true)
        #expect(report.points.map(\.bytes) == [Bytes(down: 30, up: 10), Bytes(down: 31, up: 11)])
        #expect(report.history.total == row.direct?.bytes)
        #expect(report.history.rows.first?.destinations == row.direct?.destinations)
        #expect(report.history.reconciliation == nil)
        let raw = try await database.history(source: .processes, period: period)
        #expect(raw.total == row.bytes)
    }

    @Test func unixAPIAndCLIUseTheSameValidatedOptions() throws {
        let request = try LocalAPI.parse("GET /v1/traffic/applications?range=yesterday&source=mihomo HTTP/1.1\r\nHost: localhost")
        #expect(request.endpoint == .applications)
        #expect(request.options == (try CoronagraphCommand.options(["--range", "yesterday", "--source", "mihomo"][...])))
        #expect(throws: (any Error).self) {
            try LocalAPI.parse("POST /v1/traffic/summary HTTP/1.1")
        }
        #expect(throws: (any Error).self) {
            try LocalAPI.parse("GET /v1/traffic/summary?range=today&range=month HTTP/1.1")
        }
        #expect(throws: QueryError.self) {
            try QueryRequest(endpoint: .summary, options: ["source": "mihomo"], dates: dates, now: start)
        }
        #expect(throws: QueryError.self) {
            try QueryRequest(endpoint: .summary, options: ["from": "2026-11-29T00:00:00Z"], dates: dates, now: start)
        }
    }

    @Test func readOnlyOpenDoesNotCreateMissingDatabase() {
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).path
        #expect(throws: HistoryDatabase.DatabaseError.self) {
            try HistoryDatabase(path: path, dates: dates, readOnly: true)
        }
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func hostedServerRecoversStaleSocketAndProtectsActiveListener() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "pa-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "api.sock").path
        let database = directory.appending(path: "history.sqlite3").path
        _ = try HistoryDatabase(path: database, dates: dates)
        let service = QueryService(path: database, dates: dates)

        // Simulate a process that bound a socket but exited without unlinking it.
        var address = sockaddr_un()
        let bytes = Array(path.utf8CString)
        #expect(bytes.count <= MemoryLayout.size(ofValue: address.sun_path))
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            bytes.withUnsafeBytes { target.copyBytes(from: $0) }
        }
        let stale = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(stale >= 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(stale, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        close(stale)
        try #require(bound == 0)

        let server = try LocalAPI.Server(path: path, service: service)
        defer { server.stop() }
        #expect(throws: LocalAPI.InUse.self) {
            try LocalAPI.Server(path: path, service: service)
        }
        var info = stat()
        #expect(lstat(path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        let response = try await Task.detached {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(filePath: "/usr/bin/curl")
            process.arguments = ["--noproxy", "*", "--fail", "--silent", "--max-time", "5",
                                 "--unix-socket", path, "http://localhost/v1/traffic/summary"]
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, data)
        }.value
        #expect(response.0 == 0)
        let json = try #require(JSONSerialization.jsonObject(with: response.1) as? [String: Any])
        #expect(json["endpoint"] as? String == "traffic/summary")
        server.stop()
        #expect(lstat(path, &info) != 0)

        let ordinaryFile = directory.appending(path: "regular.sock")
        try Data("keep".utf8).write(to: ordinaryFile)
        #expect(throws: QueryError.self) {
            try LocalAPI.Server(path: ordinaryFile.path, service: service)
        }
        #expect(try Data(contentsOf: ordinaryFile) == Data("keep".utf8))
    }
}
