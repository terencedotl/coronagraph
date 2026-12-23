import Darwin
import Foundation
import SQLite3
import XCTest

final class TrafficTests: XCTestCase {
    private let origin = Date(timeIntervalSince1970: 1_800_000_000)
    private let app = Application(id: "bundle:test.browser", name: "Browser")

    func testUnidentifiedTrafficDisplayGroupsReconciledRowsWithoutChangingTotals() throws {
        let raw = ApplicationTraffic.merge(native: [], proxy: [
            .init(app: app, bytes: .init(down: 100, up: 40)),
            .init(app: .unattributed, bytes: .init(down: 40, up: 5))
        ], physical: .init(down: 180, up: 60))
        let displayed = TrafficDisplayRow.grouped(raw, source: .applications)
        XCTAssertEqual(displayed.count, 2)
        let unknown = try XCTUnwrap(displayed.first { !$0.components.isEmpty })
        XCTAssertEqual(unknown.row.bytes, .init(down: 80, up: 20))
        XCTAssertEqual(Set(unknown.components.map(\.id)), [Application.unattributed.id, Application.unexplainedLink.id])
        XCTAssertEqual(unknown.components.reduce(Bytes()) { $0 + $1.bytes }, unknown.row.bytes)
        XCTAssertEqual(displayed.reduce(Bytes()) { $0 + $1.row.bytes }, raw.reduce(Bytes()) { $0 + $1.bytes })
        let known = try XCTUnwrap(displayed.first { $0.id == app.id })
        XCTAssertEqual(known.row, raw.first { $0.id == app.id })
        XCTAssertTrue(known.components.isEmpty)
    }

    func testUnidentifiedTrafficDisplayPreservesAllCategoriesAndRawSources() throws {
        let unidentified = [
            TrafficRow(app: .unknown, bytes: .init(down: 11, up: 9),
                       destinations: [.init(endpoint: "192.0.2.1:443", bytes: .init(down: 5, up: 4))]),
            TrafficRow(app: .unattributed, bytes: .init(down: 13)),
            TrafficRow(app: .unattributedProxy, bytes: .init(down: 7, up: 6)),
            TrafficRow(app: .unexplainedLink, bytes: .init(down: 3, up: 5))
        ]
        let displayed = TrafficDisplayRow.grouped(unidentified, source: .applications)
        XCTAssertEqual(displayed.count, 1)
        let unknown = try XCTUnwrap(displayed.first)
        XCTAssertEqual(unknown.row.bytes, .init(down: 34, up: 20))
        XCTAssertEqual(Set(unknown.components.map(\.id)), Set(unidentified.map(\.id)))
        XCTAssertEqual(unknown.components.first { $0.id == Application.unknown.id }, unidentified.first)
        for source in [TrafficSource.processes, .mihomo, .interfaces] {
            let raw = TrafficDisplayRow.grouped(unidentified, source: source)
            XCTAssertEqual(raw.map(\.row), unidentified)
            XCTAssertTrue(raw.allSatisfy { $0.components.isEmpty })
        }
        XCTAssertTrue(TrafficDisplayRow.grouped([], source: .applications).isEmpty)
        let known = TrafficRow(app: app, bytes: .init(down: 1))
        let total = TrafficRow(app: .all, bytes: .init(down: 2))
        XCTAssertEqual(TrafficDisplayRow.grouped([known, total], source: .applications).map(\.row), [known, total])
    }

    func testSharedDownloadServiceRanksTargetsWithoutDoubleCountingTraffic() throws {
        let service = Application(id: "executable:service", name: "nsurlsessiond")
        let targets: [DestinationTraffic] = [
            .init(endpoint: "updates.cdn-apple.com", bytes: .init(down: 90, up: 5)),
            .init(endpoint: "example.com", bytes: .init(down: 20, up: 3))
        ]
        let row = TrafficRow(app: service, bytes: .init(down: 120, up: 10), destinations: targets)
        let browser = TrafficRow(app: app, bytes: .init(down: 120, up: 10), destinations: targets)
        let displayed = TrafficDisplayRow.grouped([row, browser], source: .applications)
        XCTAssertEqual(displayed.count, 4)
        XCTAssertEqual(displayed.reduce(Bytes()) { $0 + $1.row.bytes }, row.bytes + browser.bytes)
        XCTAssertEqual(Set(displayed.map(\.id)).count, 4)
        XCTAssertFalse(displayed.contains { $0.id == service.id })
        XCTAssertEqual(displayed.first { $0.row.app.name == "updates.cdn-apple.com · nsurlsessiond" }?.row.bytes, targets[0].bytes)
        XCTAssertEqual(displayed.first { $0.row.app.name == "example.com · nsurlsessiond" }?.row.bytes, targets[1].bytes)
        XCTAssertEqual(displayed.filter(\.isServiceTarget).map(\.row.bytes).last, Bytes(down: 10, up: 2))
        XCTAssertEqual(displayed.first { $0.id == browser.id }?.row, browser)

        var historical = row
        historical.destinations = []
        let fromHistory = TrafficDisplayRow.grouped([historical], source: .applications, targets: [service.id: targets])
        XCTAssertEqual(fromHistory.map(\.row), displayed.filter(\.isServiceTarget).map(\.row))
        historical.bytes = .init(down: 110, up: 8)
        XCTAssertEqual(TrafficDisplayRow.grouped([historical], source: .applications, targets: [service.id: targets]).count, 2)
        XCTAssertEqual(TrafficDisplayRow.grouped([historical], source: .applications).map(\.row), [historical])
        historical.bytes = .init(down: 100, up: 8)
        XCTAssertEqual(TrafficDisplayRow.grouped([historical], source: .applications, targets: [service.id: targets]).map(\.row), [historical])
        XCTAssertEqual(TrafficDisplayRow.grouped([row], source: .processes).map(\.row), [row])
    }

    func testTrafficBurstAggregatesDirectionsPerAppWithoutDoubleCountingDestinations() {
        var tracker = TrafficBurstTracker()
        let other = Application(id: "editor", name: "Editor")
        let first = burstInterval(0, 2, rows: [
            .init(app: app, bytes: .init(down: 30, up: 10), destinations: [
                .init(endpoint: "203.0.113.1:443", bytes: .init(down: 30, up: 10))
            ]),
            .init(app: other, bytes: .init(down: 60)),
            .init(app: .all, bytes: .init(down: 500)),
            .init(app: .unknown, bytes: .init(down: 500)),
            .init(app: .unattributed, bytes: .init(down: 500))
        ])
        XCTAssertTrue(tracker.accept(first, threshold: 100, uptime: 2).isEmpty)
        XCTAssertTrue(tracker.accept(first, threshold: 100, uptime: 2).isEmpty)
        let second = burstInterval(2, 4, rows: [.init(app: app, bytes: .init(down: 40, up: 20))])
        XCTAssertEqual(tracker.accept(second, threshold: 100, uptime: 4),
                       [TrafficBurst(app: app, bytes: .init(down: 70, up: 30))])
        XCTAssertTrue(tracker.accept(burstInterval(4, 6, rows: []), threshold: 100, uptime: 6).isEmpty)
    }

    func testTrafficBurstWindowExcludesExpiredAndPartlyOverlappingSamples() {
        var tracker = TrafficBurstTracker()
        XCTAssertTrue(tracker.accept(burstInterval(0, 2, down: 60), threshold: 100, uptime: 2).isEmpty)
        for start in 2..<60 where start.isMultiple(of: 2) {
            let amount: UInt64 = start == 58 ? 39 : 0
            XCTAssertTrue(tracker.accept(burstInterval(Double(start), Double(start + 2), down: amount),
                                         threshold: 100, uptime: Double(start + 2)).isEmpty)
        }
        XCTAssertTrue(tracker.accept(burstInterval(60, 61, down: 41), threshold: 100, uptime: 61).isEmpty)
        XCTAssertEqual(tracker.accept(burstInterval(61, 63, down: 20), threshold: 100, uptime: 63),
                       [TrafficBurst(app: app, bytes: .init(down: 100))])
    }

    func testTrafficBurstDoesNotCarryBytesAcrossGapsOrOverlappingIntervals() {
        var tracker = TrafficBurstTracker()
        XCTAssertTrue(tracker.accept(burstInterval(0, 2, down: 70), threshold: 100, uptime: 2).isEmpty)
        XCTAssertTrue(tracker.accept(burstInterval(3, 5, down: 70), threshold: 100, uptime: 5).isEmpty)
        XCTAssertTrue(tracker.accept(burstInterval(4, 6, down: 70), threshold: 100, uptime: 6).isEmpty)
        XCTAssertTrue(tracker.accept(burstInterval(6, 8, down: 70), threshold: 100, uptime: 8).isEmpty)
        tracker.interrupt()
        XCTAssertTrue(tracker.accept(burstInterval(8, 10, down: 70), threshold: 100, uptime: 10).isEmpty)
        XCTAssertEqual(tracker.accept(burstInterval(10, 12, down: 30), threshold: 100, uptime: 12).count, 1)
    }

    func testTrafficBurstCooldownIsIndependentForEachAppAndSurvivesInterruptions() {
        var tracker = TrafficBurstTracker()
        let other = Application(id: "editor", name: "Editor")
        XCTAssertEqual(tracker.accept(burstInterval(0, 2, down: 100), threshold: 100, uptime: 2).map(\.app), [app])
        XCTAssertEqual(tracker.accept(burstInterval(2, 4, rows: [
            .init(app: app, bytes: .init(up: 100)), .init(app: other, bytes: .init(down: 100))
        ]), threshold: 100, uptime: 4).map(\.app), [other])
        tracker.interrupt()
        XCTAssertTrue(tracker.accept(burstInterval(299, 301, down: 100), threshold: 100, uptime: 301).isEmpty)
        XCTAssertEqual(tracker.accept(burstInterval(301, 302, down: 100), threshold: 100, uptime: 302).map(\.app), [app])
    }

    @MainActor
    func testTrafficAlertsDefaultToOffAndPersistThresholdAndDisable() throws {
        let suite = "CoronagraphTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let alerts = TrafficAlerts(defaults: defaults)
        XCTAssertFalse(alerts.enabled)
        XCTAssertEqual(alerts.threshold, .standard)
        alerts.threshold = .mb500
        XCTAssertEqual(TrafficAlerts(defaults: defaults).threshold, .mb500)
        defaults.set(true, forKey: "trafficAlertsEnabled")
        let enabled = TrafficAlerts(defaults: defaults)
        XCTAssertTrue(enabled.enabled)
        enabled.enabled = false
        enabled.accept(burstInterval(0, 2, down: 1_000_000_000))
        XCTAssertFalse(TrafficAlerts(defaults: defaults).enabled)
    }

    @MainActor
    func testTrafficAlertNotificationIdentifiesAppsAndTheirMeasuredBytes() {
        let content = TrafficAlerts.content(for: [
            .init(app: app, bytes: .init(down: 100_000_000, up: 50_000_000))
        ])
        XCTAssertTrue(content.body.contains(app.name))
        XCTAssertTrue(content.body.contains(MetricText.size(150_000_000)))
        XCTAssertTrue(content.body.contains(MetricText.size(100_000_000)))
        XCTAssertTrue(content.body.contains(MetricText.size(50_000_000)))
    }

    private func burstInterval(_ start: TimeInterval, _ end: TimeInterval, down: UInt64) -> TrafficInterval {
        burstInterval(start, end, rows: [.init(app: app, bytes: .init(down: down))])
    }

    private func burstInterval(_ start: TimeInterval, _ end: TimeInterval, rows: [TrafficRow]) -> TrafficInterval {
        TrafficInterval(start: origin.addingTimeInterval(start), end: origin.addingTimeInterval(end),
                        elapsed: end - start, rows: rows)
    }

    func testInitiatorFollowsShellToNearestAgentAndRejectsChangedParents() {
        let curl = ApplicationIdentity().resolve(path: "/usr/bin/curl", processName: nil)
        var tree: [Int32: ProcessAncestry.Process] = [
            20: .init(parent: 19, start: origin, path: "/usr/bin/curl"),
            19: .init(parent: 18, start: origin.addingTimeInterval(-1), path: "/bin/zsh"),
            18: .init(parent: 17, start: origin.addingTimeInterval(-2), path: "/opt/bin/codex"),
            17: .init(parent: 1, start: origin.addingTimeInterval(-3), path: "/opt/bin/claude")
        ]
        func resolve() -> Application? {
            ProcessAncestry.initiator(pid: 20, executor: curl, start: origin) { tree[$0] }
        }
        XCTAssertEqual(resolve()?.name, "codex")
        var reads = 0
        XCTAssertNil(ProcessAncestry.initiator(pid: 20, executor: curl, start: origin) { pid in
            if pid == 19 {
                reads += 1
                if reads == 2 { return nil }
            }
            return tree[pid]
        })
        tree[18] = .init(parent: 1, start: origin, path: "/opt/bin/codex")
        XCTAssertNil(resolve())
        tree[18] = nil
        XCTAssertNil(resolve())
        tree[19] = .init(parent: 20, start: origin, path: "/bin/sh")
        XCTAssertNil(resolve())
        XCTAssertFalse(ProcessAncestry.isTool(.bundled("example.test", name: "curl")))
        XCTAssertFalse(ProcessAncestry.isTool(.init(id: "test", name: "nsurlsessiond")))
    }

    func testInitiatorOnlyReceivesVerifiedPhysicalSocketDeltas() async throws {
        let curl = Application(id: "tool", name: "curl")
        var tracker = NettopDeltaTracker()
        var baseline = snapshot(seconds: 0, [:])
        baseline.physicalInterfaces = ["en0"]
        XCTAssertNil(try tracker.accept(baseline))
        let direct = Bytes(down: 71, up: 5)
        let counter = Counter(app: curl, bytes: .init(down: 101, up: 10), start: origin.addingTimeInterval(-1),
            connections: ["direct": .init(endpoint: "192.0.2.1:443", bytes: direct, interface: "en0"),
                          "local": .init(endpoint: "127.0.0.1:80", bytes: .init(down: 30, up: 5), interface: "lo0")],
            initiator: app)
        var current = snapshot(seconds: 2, ["curl.123": counter])
        current.physicalInterfaces = ["en0"]
        let interval = try XCTUnwrap(tracker.accept(current))
        XCTAssertEqual(interval.rows.first?.app, curl)
        XCTAssertEqual(interval.rows.first?.bytes, counter.bytes)
        let rows = ApplicationTraffic.merge(native: interval.rows, proxy: nil)
        XCTAssertEqual(rows.map(\.app), [app])
        XCTAssertEqual(rows.first?.bytes, direct)
        XCTAssertEqual(rows.first?.executors?.first?.destinations, [.init(endpoint: "192.0.2.1:443", bytes: direct)])
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        try await db.save([(.processes, interval)])
        let period = HistoryPeriod(range: .init(start: origin, duration: 60))
        let result = try await db.applicationTraffic(period: period, now: period.range.end, includeTargets: true)
        XCTAssertEqual(result.history.rows, rows)
        current.wallTime.addTimeInterval(2)
        current.uptime += 2
        current.counters["curl.123"]?.initiator = nil
        let changed = try XCTUnwrap(tracker.accept(current))
        XCTAssertEqual(ApplicationTraffic.merge(native: changed.rows, proxy: nil).first?.app, curl)
    }

    func testConcurrentProxyToolsKeepSeparateInitiatorsAndUnmatchedBytesAcrossMinutes() async throws {
        let curl = Application(id: "tool", name: "curl")
        let codex = Application(id: "codex", name: "codex")
        let terminal = Application.bundled("com.apple.Terminal", name: "Terminal")
        var tracker = CounterTracker(source: .mihomo)
        XCTAssertNil(tracker.accept(snapshot(seconds: 59, [:], proxyTotals: Bytes())))
        let started = origin.addingTimeInterval(60)
        let counters = [
            "one": Counter(app: curl, bytes: .init(down: 51, up: 1), start: started, target: "shared.test", initiator: codex),
            "two": Counter(app: curl, bytes: .init(down: 31, up: 3), start: started, target: "shared.test", initiator: terminal),
            "three": Counter(app: curl, bytes: .init(down: 10, up: 4), start: started, target: "other.test"),
            "four": Counter(app: codex, bytes: .init(down: 20, up: 2), start: started, target: "own.test")
        ]
        let total = Bytes(down: 112, up: 10)
        let interval = try XCTUnwrap(tracker.accept(snapshot(seconds: 61, counters, proxyTotals: total)))
        let live = ApplicationTraffic.merge(native: [], proxy: interval.rows)
        XCTAssertEqual(live.reduce(Bytes()) { $0 + $1.bytes }, total)
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        try await db.save([(.mihomo, interval)])
        let period = HistoryPeriod(range: .init(start: origin, duration: 120))
        let now = origin.addingTimeInterval(7200)
        let raw = try await db.history(source: .mihomo, period: period, now: now)
        XCTAssertEqual(raw.rows.first { $0.app == curl }?.bytes, .init(down: 92, up: 8))
        let merged = try await db.applicationTraffic(period: period, now: now)
        XCTAssertEqual(merged.history.total, total)
        XCTAssertEqual(merged.points.map(\.bytes), [.init(down: 56, up: 5), .init(down: 56, up: 5)])
        XCTAssertEqual(merged.history.rows.first { $0.app == curl }?.bytes, .init(down: 10, up: 4))
        XCTAssertEqual(merged.history.rows.first { $0.app == terminal }?.bytes, counters["two"]?.bytes)
        let filtered = try await db.applicationTraffic(period: period, now: now, includeTargets: true, targetApp: codex.id)
        let owner = try XCTUnwrap(filtered.history.rows.first { $0.app == codex })
        XCTAssertEqual(owner.bytes, .init(down: 71, up: 3))
        XCTAssertEqual(owner.executionBreakdown.map(\.app), [codex, curl])
        XCTAssertEqual(owner.executionBreakdown.first?.destinations, [.init(endpoint: "own.test", bytes: .init(down: 20, up: 2))])
        XCTAssertEqual(owner.executors?.first?.destinations, [.init(endpoint: "shared.test", bytes: .init(down: 51, up: 1))])
        let remainder = try await db.destinationHistory(appID: curl.id, period: period, source: .applications)
        XCTAssertEqual(remainder.rows, [.init(endpoint: "other.test", bytes: .init(down: 10, up: 4))])
    }

    func testOverlapIsFusedBeforeMovingToolBytesToInitiators() {
        let tool = Application(id: "tool", name: "curl")
        let native = TrafficRow(app: tool, bytes: .init(down: 100, up: 3),
            initiators: [app: .init(bytes: .init(down: 100, up: 3))])
        let proxy = TrafficRow(app: tool, bytes: .init(down: 80, up: 5),
            initiators: [app: .init(bytes: .init(down: 80, up: 5))])
        let merged = ApplicationTraffic.merge(native: [native], proxy: [proxy], physical: .init(down: 110, up: 5))
        XCTAssertEqual(merged.first { $0.app == app }?.bytes, proxy.bytes)
        XCTAssertEqual(merged.first { $0.app == tool }?.bytes, .init(down: 20))
        XCTAssertEqual(merged.first { $0.app == .unexplainedLink }?.bytes, .init(down: 10))
    }

    func testProxyUploadKeepsVerifiedNativeDownloadForTheSameTool() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_040)
        let tool = Application(id: "tool", name: "curl")
        let agent = Application(id: "agent", name: "codex")
        let direct = TrafficBreakdown(bytes: .init(down: 70, up: 5), targets: ["192.0.2.1:443": .init(down: 60, up: 5)])
        let upload = TrafficBreakdown(bytes: .init(up: 12), targets: ["proxy.test": .init(up: 12)])
        let native = TrafficRow(app: tool, bytes: .init(down: 100, up: 40), direct: direct, initiators: [app: direct])
        let proxy = TrafficRow(app: tool, bytes: upload.bytes, destinations: upload.destinations, initiators: [agent: upload])
        let physical = Bytes(down: 80, up: 10)
        let live = ApplicationTraffic.merge(native: [native], proxy: [proxy], physical: physical)
        XCTAssertEqual(live.first { $0.app == app }?.bytes, .init(down: 70))
        XCTAssertEqual(live.first { $0.app == agent }?.bytes, upload.bytes)
        XCTAssertFalse(live.contains { $0.app == tool })

        let database = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let period = HistoryPeriod(range: .init(start: start, duration: 60))
        func sample(_ row: TrafficRow) -> TrafficInterval {
            .init(start: start, end: period.range.end, elapsed: 60, rows: [row])
        }
        try await database.save([(.processes, sample(native)), (.mihomo, sample(proxy)),
                                 (.interfaces, sample(.init(app: .all, bytes: physical)))])
        let report = try await database.applicationTraffic(period: period, now: start.addingTimeInterval(7200))
        XCTAssertEqual(report.history.total, .init(down: 80, up: 12))
        XCTAssertEqual(report.points.map(\.bytes), [report.history.total])
        XCTAssertEqual(report.history.reconciliation?.unexplained, .init(down: 10))
        XCTAssertEqual(report.history.reconciliation?.excess, .init(up: 2))
        XCTAssertEqual(report.history.rows.first { $0.app == app }?.executors?.first?.bytes, .init(down: 70))
        let details = try await database.destinationHistory(appID: app.id, period: period, source: .applications)
        XCTAssertEqual(details.total, .init(down: 70))
        XCTAssertEqual(details.rows, [.init(endpoint: "192.0.2.1:443", bytes: .init(down: 60))])
        XCTAssertEqual(details.executors?.first?.destinations, details.rows)
        let targets = try await database.trafficTargets(source: .applications, period: period)
        XCTAssertEqual(targets[app.id], details.rows)
        XCTAssertEqual(targets[agent.id], upload.destinations)
        let ranked = TrafficTargetGroup.ranked(report.history.rows, targets: targets)
        XCTAssertEqual(ranked.first { $0.endpoint == nil }?.bytes, .init(down: 20))
        XCTAssertEqual(ranked.reduce(Bytes()) { $0 + $1.bytes }, report.history.total)
        let raw = try await database.history(source: .processes, period: period)
        XCTAssertEqual(raw.rows.first?.app, tool)
        XCTAssertEqual(raw.total, native.bytes)
    }

    func testSameInitiatorAndTargetCombineOppositeDirectionsOnlyOnce() throws {
        let tool = Application(id: "tool", name: "curl")
        let endpoint = "192.0.2.1"
        let direct = TrafficBreakdown(bytes: .init(down: 40, up: 3), targets: [endpoint: .init(down: 40, up: 3)])
        let proxied = TrafficBreakdown(bytes: .init(down: 50), targets: [endpoint: .init(down: 50)])
        let native = TrafficRow(app: tool, bytes: direct.bytes, direct: direct, initiators: [app: direct])
        let proxy = TrafficRow(app: tool, bytes: proxied.bytes, destinations: proxied.destinations, initiators: [app: proxied])
        let merged = ApplicationTraffic.merge(native: [native], proxy: [proxy])
        XCTAssertEqual(merged.map(\.app), [app])
        let owner = try XCTUnwrap(merged.first)
        XCTAssertEqual(owner.bytes, .init(down: 50, up: 3))
        XCTAssertEqual(owner.executionBreakdown.map(\.bytes), [owner.bytes])
        XCTAssertEqual(owner.destinations, [.init(endpoint: endpoint, bytes: owner.bytes)])
        let idle = ApplicationTraffic.merge(native: [native], proxy: [.init(app: tool, bytes: Bytes())])
        XCTAssertEqual(idle.first?.executors?.first?.bytes, direct.bytes)
    }

    func testReconciliationIncludesFullyObservedIdleMinutesAndSkipsGaps() async throws {
        let database = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        func idle(_ offset: Double, _ duration: Double) -> TrafficInterval {
            let start = origin.addingTimeInterval(offset)
            return .init(start: start, end: start.addingTimeInterval(duration), elapsed: duration, rows: [])
        }
        try await database.save([(.interfaces, idle(0, 240)), (.processes, idle(0, 60)),
                                 (.mihomo, idle(90, 30)), (.processes, idle(180, 60))])
        let period = HistoryPeriod(range: .init(start: origin, duration: 240))
        for includeTargets in [false, true] {
            let report = try await database.applicationTraffic(period: period, now: origin.addingTimeInterval(7200),
                                                               includeTargets: includeTargets)
            XCTAssertEqual(report.history.recordedTotal, Bytes())
            XCTAssertEqual(report.history.observedSeconds, 150)
            XCTAssertEqual(report.history.reconciliation?.comparedMinutes, 2)
            XCTAssertEqual(report.history.reconciliation?.physical, Bytes())
            XCTAssertEqual(report.points.map(\.date), [0, 60, 180].map { origin.addingTimeInterval($0) })
            XCTAssertTrue(report.history.rows.isEmpty)
        }
        let gap = HistoryPeriod(range: .init(start: origin.addingTimeInterval(120), duration: 60))
        let missing = try await database.history(source: .applications, period: gap, now: period.range.end)
        XCTAssertNil(missing.recordedTotal)
        XCTAssertNil(missing.reconciliation)
        XCTAssertEqual(missing.missing, [gap.range])
    }

    func testClashTrafficStartsWithBaselineAndAggregatesByApp() throws {
        var tracker = CounterTracker(source: .mihomo)
        let old = snapshot(seconds: 0, ["one": counter(90, 80)],
                           proxyTotals: Bytes(down: 10_000, up: 6_000))
        XCTAssertNil(tracker.accept(old))
        let newer = snapshot(seconds: 2, [
            "one": counter(110, 88),
            "two": counter(30, 20, start: origin.addingTimeInterval(1)),
            "old-unknown": counter(4000, 2000, start: origin.addingTimeInterval(-2))
        ], proxyTotals: Bytes(down: 10_050, up: 6_028))
        let interval = try XCTUnwrap(tracker.accept(newer))
        XCTAssertEqual(interval.rows, [TrafficRow(app: app, bytes: Bytes(down: 50, up: 28))])
        XCTAssertEqual(interval.rows.first?.bytes.rate(over: interval.elapsed), Bytes(down: 25, up: 14))
    }

    func testGapSleepClockAdjustmentAndResetDoNotAddBytes() {
        var tracker = CounterTracker(source: .interfaces)
        XCTAssertNil(tracker.accept(snapshot(seconds: 0, ["en0": counter(10, 20)])))
        XCTAssertNil(tracker.accept(snapshot(seconds: 12, ["en0": counter(110, 220)])))

        var interrupted = snapshot(seconds: 13, ["en0": counter(150, 250)])
        interrupted.wallTime.addTimeInterval(120)
        XCTAssertNil(tracker.accept(interrupted))

        interrupted.uptime += 1
        interrupted.wallTime.addTimeInterval(1)
        interrupted.counters["en0"] = counter(3, 5)
        XCTAssertNil(tracker.accept(interrupted))
    }

    func testProxyReportedTargetsAreBoundedByGlobalDeltaAndRemainSourceSpecific() async throws {
        var tracker = CounterTracker(source: .mihomo)
        var first = counter(100, 50)
        first.target = "example.com"
        XCTAssertNil(tracker.accept(snapshot(seconds: 0, ["one": first], proxyTotals: .init(down: 1000, up: 200))))
        var second = counter(160, 80)
        second.target = "example.com"
        let interval = try XCTUnwrap(tracker.accept(snapshot(seconds: 2, ["one": second],
                                                             proxyTotals: .init(down: 1080, up: 240))))
        XCTAssertEqual(interval.rows.first { $0.id == app.id }?.destinations,
                       [.init(endpoint: "example.com", bytes: .init(down: 60, up: 30))])
        XCTAssertEqual(interval.rows.first { $0.id == Application.unattributed.id }?.bytes, .init(down: 20, up: 10))
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let native = TrafficInterval(start: interval.start, end: interval.end, elapsed: interval.elapsed,
            rows: [.init(app: app, bytes: .init(down: 40, up: 10),
                         destinations: [.init(endpoint: "192.0.2.1:443", bytes: .init(down: 40, up: 10))])])
        try await db.save([(.mihomo, interval), (.processes, native)])
        let range = DateInterval(start: HistoryCalendar.minuteStart(interval.start), duration: 120)
        let period = HistoryPeriod(range: range)
        let proxy = try await db.destinationHistory(appID: app.id, period: period, source: .mihomo)
        XCTAssertEqual(proxy.total, .init(down: 60, up: 30))
        XCTAssertEqual(proxy.rows.map(\.endpoint), ["example.com"])
        let nativeRows = try await db.trafficTargets(source: .processes, period: period)
        XCTAssertEqual(nativeRows[app.id]?.map(\.endpoint), ["192.0.2.1:443"])
        let proxyRows = try await db.trafficTargets(source: .mihomo, period: period)
        XCTAssertEqual(proxyRows[app.id]?.map(\.endpoint), ["example.com"])
        let points = try await db.trafficDirectionTrend(source: .mihomo, in: range)
        XCTAssertEqual(points.reduce(Bytes()) { $0 + $1.bytes }, .init(down: 80, up: 40))
        // A new report for the same connection cannot retroactively identify its earlier target.
        second.bytes = .init(down: 180, up: 90)
        second.target = "other.example"
        let changed = try XCTUnwrap(tracker.accept(snapshot(seconds: 4, ["one": second],
            proxyTotals: .init(down: 1100, up: 250))))
        XCTAssertTrue(changed.rows.allSatisfy { $0.destinations.isEmpty })
        second.bytes = .init(down: 280, up: 100)
        let conflict = try XCTUnwrap(tracker.accept(snapshot(seconds: 6, ["one": second],
            proxyTotals: .init(down: 1110, up: 260))))
        XCTAssertEqual(conflict.rows.map(\.id), [Application.unattributed.id])
        XCTAssertTrue(conflict.rows.allSatisfy { $0.destinations.isEmpty })
    }

    func testCombinedApplicationHistoryUsesOneEstimatePerAppAndMinute() async throws {
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let start = HistoryCalendar.minuteStart(origin)
        let core = Application(id: "process:verge-mihomo", name: "verge-mihomo")
        let direct = Application.bundled("test.direct", name: "Direct")
        let proxied = Application.bundled("test.proxy", name: "Proxy only")
        func interval(_ minute: Double, _ rows: [TrafficRow]) -> TrafficInterval {
            let date = start.addingTimeInterval(minute * 60)
            return .init(start: date, end: date.addingTimeInterval(60), elapsed: 60, rows: rows)
        }
        try await db.save([
            (.processes, interval(0, [
                .init(app: app, bytes: .init(down: 120, up: 10),
                      destinations: [.init(endpoint: "192.0.2.1:443", bytes: .init(down: 120, up: 10))]),
                .init(app: core, bytes: .init(down: 400, up: 100)),
                .init(app: direct, bytes: .init(down: 50, up: 20))
            ])),
            (.mihomo, interval(0, [
                .init(app: app, bytes: .init(down: 100, up: 30),
                      destinations: [.init(endpoint: "example.com", bytes: .init(down: 100, up: 30))]),
                .init(app: proxied, bytes: .init(down: 60)),
                .init(app: .unattributed, bytes: .init(down: 200, up: 10))
            ])),
            (.processes, interval(1, [
                .init(app: app, bytes: .init(down: 40, up: 20),
                      destinations: [.init(endpoint: "192.0.2.2:443", bytes: .init(down: 40, up: 20))]),
                .init(app: core, bytes: .init(down: 90, up: 90))
            ])),
            (.mihomo, interval(3, [
                .init(app: app, bytes: .init(down: 200, up: 50),
                      destinations: [.init(endpoint: "example.com", bytes: .init(down: 200, up: 50))])
            ])),
            (.processes, interval(4, [.init(app: core, bytes: .init(down: 9))])),
            (.mihomo, interval(4, []))
        ])
        let range = DateInterval(start: start, duration: 300)
        let period = HistoryPeriod(range: range)
        let report = try await db.applicationTraffic(period: period, now: range.end, includeTargets: true)
        let rows = Dictionary(uniqueKeysWithValues: report.history.rows.map { ($0.id, $0) })
        XCTAssertNil(rows[core.id])
        XCTAssertEqual(rows[app.id]?.bytes, .init(down: 360, up: 100))
        XCTAssertEqual(rows[direct.id]?.bytes, .init(down: 50, up: 20))
        XCTAssertEqual(rows[proxied.id]?.bytes, .init(down: 60))
        XCTAssertEqual(rows[Application.unattributedProxy.id]?.bytes, .init(down: 90, up: 90))
        XCTAssertEqual(rows[Application.unattributed.id]?.bytes, .init(down: 130))
        XCTAssertEqual(report.points.map(\.date), [0, 60, 180, 240].map { start.addingTimeInterval($0) })
        XCTAssertEqual(report.points.last?.bytes, Bytes())
        XCTAssertEqual(report.history.total, report.points.reduce(Bytes()) { $0 + $1.bytes })
        XCTAssertEqual(report.history.observedSeconds, 240)
        XCTAssertEqual(report.history.missing, [.init(start: start.addingTimeInterval(120), duration: 60)])
        let trend = try await db.applicationTraffic(period: period, now: range.end, includeRows: false)
        XCTAssertTrue(trend.history.rows.isEmpty)
        XCTAssertEqual(trend.points.map(\.date), report.points.map(\.date))
        XCTAssertEqual(trend.points.map(\.bytes), report.points.map(\.bytes))
        XCTAssertEqual(trend.history.missing, report.history.missing)
        let detail = try await db.destinationHistory(appID: app.id, period: period, source: .applications)
        XCTAssertEqual(detail.total, rows[app.id]?.bytes)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: detail.rows.map { ($0.endpoint, $0.bytes) }), [
            "example.com": .init(down: 300, up: 80), "192.0.2.2:443": .init(down: 40, up: 20)
        ])
        let targets = try await db.trafficTargets(source: .applications, period: period)
        XCTAssertEqual(Set(targets[app.id]?.map(\.endpoint) ?? []), Set(detail.rows.map(\.endpoint)))
        let raw = try await db.history(source: .processes, period: period, now: range.end)
        XCTAssertEqual(raw.rows.first { $0.id == core.id }?.bytes, .init(down: 499, up: 190))
    }

    func testHistoricalTrafficCachePreservesOverlappingMinutesAndInvalidatesLateWrites() async throws {
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let core = Application(id: "process:mihomo", name: "mihomo")
        let direct = Application(id: "direct", name: "Direct")
        let interval: (Int, [TrafficRow]) -> TrafficInterval = { minute, rows in
            let date = start.addingTimeInterval(Double(minute * 60))
            return TrafficInterval(start: date, end: date.addingTimeInterval(60), elapsed: 60, rows: rows)
        }
        let samples: [(TrafficSource, TrafficInterval)] = (0..<180).flatMap { i in
            [(.processes, interval(i, [.init(app: direct, bytes: .init(down: UInt64(i + 1))),
                                      .init(app: core, bytes: .init(down: 50))])),
             (.mihomo, interval(i, [.init(app: self.app, bytes: .init(down: UInt64(i * 2 + 20)))]))]
        }
        try await db.save(samples)
        let now = start.addingTimeInterval(4 * 3_600)
        let firstRange = DateInterval(start: start, duration: 7_200)
        let secondRange = DateInterval(start: start.addingTimeInterval(3_300), duration: 7_200)
        let first = try await db.applicationTraffic(period: .init(range: firstRange), now: now)
        let second = try await db.applicationTraffic(period: .init(range: secondRange), now: now)
        let uncached = try await db.applicationTraffic(period: .init(range: secondRange), now: now, includeTargets: true)
        XCTAssertEqual(second.points.map(\.date), uncached.points.map(\.date))
        XCTAssertEqual(second.points.map(\.bytes), uncached.points.map(\.bytes))
        XCTAssertEqual(second.history.rows.map(\.bytes), uncached.history.rows.map(\.bytes))
        let overlap = Dictionary(uniqueKeysWithValues: first.points.map { ($0.date, $0.bytes) })
        for point in second.points where firstRange.start <= point.date && point.date < firstRange.end {
            XCTAssertEqual(point.bytes, overlap[point.date])
        }
        XCTAssertEqual(second.history.total, second.points.reduce(Bytes()) { $0 + $1.bytes })
        // A delayed write to a completed hour must evict the cached merged record.
        try await db.save([(.processes, interval(60, [.init(app: direct, bytes: .init(down: 500))]))])
        let refreshed = try await db.applicationTraffic(period: .init(range: secondRange), now: now)
        let date = start.addingTimeInterval(3_600)
        XCTAssertEqual(refreshed.points.first { $0.date == date }?.bytes.down,
                       (second.points.first { $0.date == date }?.bytes.down ?? 0) + 500)
        XCTAssertEqual(refreshed.history.total.down, second.history.total.down + 500)
    }

    func testCombinedLiveAttributionFallsBackToNativeWithoutProxyCoverage() {
        let core = Application(id: "process:mihomo", name: "mihomo")
        let native = [TrafficRow(app: app, bytes: .init(down: 400)),
                      TrafficRow(app: core, bytes: .init(down: 500))]
        let fallback = ApplicationTraffic.merge(native: native, proxy: nil)
        XCTAssertEqual(fallback.first { $0.id == app.id }?.bytes, .init(down: 400))
        XCTAssertEqual(fallback.first { $0.id == Application.unattributedProxy.id }?.bytes, .init(down: 500))
        let available = ApplicationTraffic.merge(native: native, proxy: [
            .init(app: app, bytes: .init(down: 350, up: 70)),
            .init(app: .unattributed, bytes: .init(down: 100))
        ])
        XCTAssertEqual(available.first { $0.id == app.id }?.bytes, .init(down: 400, up: 70))
        XCTAssertEqual(available.first { $0.id == Application.unattributed.id }?.bytes, .init(down: 50))
        XCTAssertFalse(available.contains { $0.id == core.id || $0.id == Application.unattributedProxy.id })
    }

    func testMihomoCoreRestartRebaselinesAllConnections() {
        var tracker = CounterTracker(source: .mihomo)
        var old = snapshot(seconds: 0, ["one": counter(80, 90)])
        old.proxyTotals = Bytes(down: 100, up: 100)
        var restarted = snapshot(seconds: 2, ["one": counter(90, 100)])
        restarted.proxyTotals = Bytes(down: 10, up: 20)
        XCTAssertNil(tracker.accept(old))
        XCTAssertNil(tracker.accept(restarted))
    }

    func testMihomoCountsTrafficBetweenEmptyConnectionSnapshots() async throws {
        var tracker = CounterTracker(source: .mihomo)
        let old = snapshot(seconds: 0, [:], proxyTotals: Bytes(down: 100, up: 200))
        XCTAssertNil(tracker.accept(old))

        let newer = snapshot(seconds: 2, [:], proxyTotals: Bytes(down: 165, up: 223))
        let interval = try XCTUnwrap(tracker.accept(newer))
        let expected = [TrafficRow(app: .unattributed, bytes: Bytes(down: 65, up: 23))]
        XCTAssertEqual(interval.rows, expected)
        let idle = snapshot(seconds: 4, [:], proxyTotals: newer.proxyTotals)
        XCTAssertEqual(tracker.accept(idle)?.rows, [])

        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        try await db.save([(.mihomo, interval)])
        let period = HistoryPeriod(range: DateInterval(start: origin, duration: 60))
        let history = try await db.history(source: .mihomo, period: period, now: interval.end)
        XCTAssertEqual(history.rows, expected)
        XCTAssertEqual(history.observedSeconds, 2)
    }

    func testMihomoSubtractsAllObservedConnectionsBeforeCountingUnattributedTraffic() throws {
        var tracker = CounterTracker(source: .mihomo)
        let old = snapshot(seconds: 0, [
            "open": counter(100, 200),
            "closing": counter(75, 30)
        ], proxyTotals: Bytes(down: 1_000, up: 2_000))
        XCTAssertNil(tracker.accept(old))

        let newer = snapshot(seconds: 2, [
            "open": counter(115, 225),
            "unknown": Counter(app: .unknown, bytes: Bytes(down: 5, up: 6), start: origin.addingTimeInterval(1))
        ], proxyTotals: Bytes(down: 1_030, up: 2_050))
        let interval = try XCTUnwrap(tracker.accept(newer))
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: interval.rows.map { ($0.app, $0.bytes) }), [
            app: Bytes(down: 15, up: 25),
            .unknown: Bytes(down: 5, up: 6),
            .unattributed: Bytes(down: 10, up: 19)
        ])
    }

    func testMihomoConflictingDetailKeepsOnlyGlobalDeltaAndRebaselines() throws {
        var tracker = CounterTracker(source: .mihomo)
        let old = snapshot(seconds: 0, ["one": counter(50, 100)], proxyTotals: Bytes(down: 1_000, up: 2_000))
        XCTAssertNil(tracker.accept(old))

        let conflicting = snapshot(seconds: 2, ["one": counter(72, 104)],
                                   proxyTotals: Bytes(down: 1_020, up: 2_005))
        XCTAssertEqual(tracker.accept(conflicting)?.rows,
                       [TrafficRow(app: .unattributed, bytes: Bytes(down: 20, up: 5))])

        let next = snapshot(seconds: 4, ["one": counter(82, 108)],
                            proxyTotals: Bytes(down: 1_030, up: 2_009))
        XCTAssertEqual(tracker.accept(next)?.rows, [TrafficRow(app: app, bytes: Bytes(down: 10, up: 4))])
    }

    func testNewInterfaceDoesNotImportLifetimeBytesOrDropOtherInterface() throws {
        var tracker = CounterTracker(source: .interfaces)
        XCTAssertNil(tracker.accept(snapshot(seconds: 0, ["en0": counter(30, 50)])))
        let interval = try XCTUnwrap(tracker.accept(snapshot(seconds: 1, [
            "en0": counter(43, 55), "en2": counter(9000, 3000)
        ])))
        XCTAssertEqual(interval.rows.first?.bytes, Bytes(down: 13, up: 5))
    }

    func testNetTopUsesTrailingFieldsAndPreservesUploadDirection() throws {
        let csv = ",bytes_in,bytes_out,\nApp, Helper.123,4096,750,\nOther.456,50,40,\n"
        let counters = try ProcessTraffic.parse(csv) { pid, name in
            (Application(id: String(pid), name: name), nil)
        }
        XCTAssertEqual(counters["App, Helper.123"]?.app.name, "App, Helper")
        XCTAssertEqual(counters["App, Helper.123"]?.bytes, Bytes(down: 4096, up: 750))
        XCTAssertThrowsError(try ProcessTraffic.parse("unexpected", identify: { _, _ in (.unknown, nil) }))
    }

    func testInterfaceClassificationConservesRawTrafficAndRejectsAmbiguousRoutes() throws {
        let started = origin.addingTimeInterval(-30)
        let csv = """
        ,interface,bytes_in,bytes_out,
        Browser.123,,1000,800,
        tcp4 192.0.2.1:50001<->192.0.2.4:443,en0,100,40,
        tcp4 127.0.0.1:50002<->127.0.0.1:7897,lo0,400,300,
        tcp6 ::1.50003<->2001:db8::1.443,utun4,300,300,
        udp4 192.0.2.1:50004<->*:*,en0,50,20,
        tcp4 192.0.2.1:50005<->192.0.2.5:443,,20,10,
        """
        let counters = try ProcessTraffic.parse(csv, identify: { _, _ in (app, started) }, strict: true)
        let counter = try XCTUnwrap(counters["Browser.123"])
        XCTAssertEqual(counter.connections?.values.filter { $0.interface == "en0" }.count, 2)
        XCTAssertEqual(counter.connections?.values.filter { $0.interface == nil }.count, 1)
        func sample(_ seconds: Double, _ counter: Counter) -> CounterSnapshot {
            .init(counters: ["Browser.123": counter], wallTime: origin.addingTimeInterval(seconds),
                  uptime: seconds, physicalInterfaces: ["en0"])
        }
        var baseline = counter
        baseline.bytes = Bytes()
        baseline.connections = baseline.connections?.mapValues { value in
            var connection = value
            connection.bytes = Bytes()
            return connection
        }
        var delta = NettopDeltaTracker()
        XCTAssertNil(try delta.accept(sample(0, baseline)))
        let interval = try XCTUnwrap(delta.accept(sample(2, counter)))
        let row = try XCTUnwrap(interval.rows.first)
        XCTAssertEqual(row.bytes, .init(down: 1000, up: 800))
        XCTAssertEqual(row.direct?.bytes, .init(down: 150, up: 60))
        XCTAssertEqual(row.direct?.targets, ["192.0.2.4:443": .init(down: 100, up: 40)])
        let merged = ApplicationTraffic.merge(native: [row], proxy: nil)
        XCTAssertEqual(merged.first?.bytes, row.direct?.bytes)
        XCTAssertEqual(merged.first?.destinations, row.direct?.destinations)
        let proxy = TrafficRow(app: app, bytes: .init(down: 120, up: 80),
                               destinations: [.init(endpoint: "example.com", bytes: .init(down: 120, up: 80))])
        let fused = ApplicationTraffic.merge(native: [row], proxy: [proxy])
        XCTAssertEqual(fused.first?.bytes, .init(down: 150, up: 80))
        XCTAssertEqual(fused.first?.destinations, proxy.destinations)
        var changed = counter
        changed.connections?["tcp6 ::1.50003<->2001:db8::1.443"]?.interface = "en0"
        let changedInterval = try XCTUnwrap(delta.accept(sample(4, changed)))
        XCTAssertEqual(changedInterval.rows.first?.direct?.bytes, .init(down: 150, up: 60))
        var mismatched = counter
        mismatched.bytes.down = 10
        let mismatch = try XCTUnwrap(delta.accept(sample(6, mismatched)))
        XCTAssertEqual(mismatch.rows.first?.direct?.bytes, .init(up: 60))

        var cumulative = CounterTracker(source: .processes)
        XCTAssertNil(cumulative.accept(sample(0, baseline)))
        var newer = counter
        newer.connections?["tcp4 192.0.2.1:51000<->192.0.2.5:443"] = .init(
            endpoint: "192.0.2.5:443", bytes: .init(down: 500), interface: "en0")
        let fallback = try XCTUnwrap(cumulative.accept(sample(2, newer)))
        XCTAssertEqual(fallback.rows.first?.direct?.bytes, .init(down: 150, up: 60))
        XCTAssertGreaterThan(fallback.rows.first?.bytes.down ?? 0, 150)
    }

    func testNetTopReadsIPv4IPv6AndConnectedUDPWithinTheirProcess() throws {
        let csv = """
        ,bytes_in,bytes_out,
        App, Helper.123,4096,750,
        tcp4 127.0.0.1:50001<->192.0.2.4:443,1000,50,
        tcp6 ::1.50002<->2001:db8::1.443,200,30,
        udp4 127.0.0.1:50003<->192.0.2.5:53,100,30,
        udp4 127.0.0.1:50003<->*:*,20,10,
        tcp4 127.0.0.1:50004<->*:*,,
        Other.456,50,40,
        tcp4 127.0.0.1:50005<->192.0.2.6:80,50,40,
        """
        let counters = try ProcessTraffic.parse(csv) { pid, name in
            (Application(id: String(pid), name: name), origin)
        }
        let browser = try XCTUnwrap(counters["App, Helper.123"])
        XCTAssertEqual(browser.bytes, Bytes(down: 4096, up: 750))
        let connections = try XCTUnwrap(browser.connections)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: connections.values.compactMap { connection in
            connection.endpoint.map { ($0, connection.bytes) }
        }), [
            "192.0.2.4:443": Bytes(down: 1000, up: 50),
            "[2001:db8::1]:443": Bytes(down: 200, up: 30),
            "192.0.2.5:53": Bytes(down: 100, up: 30)
        ])
        XCTAssertEqual(connections["udp4 127.0.0.1:50003<->*:*"]?.bytes, Bytes(down: 20, up: 10))
        XCTAssertNil(connections["udp4 127.0.0.1:50003<->*:*"]?.endpoint)
        XCTAssertEqual(counters["Other.456"]?.connections?.values.first?.endpoint, "192.0.2.6:80")
    }

    func testProcessSnapshotsCountObservedConnectionsAndKeepUnknownTargetsUnattributed() throws {
        let started = origin.addingTimeInterval(-30)
        let endpoint = "192.0.2.1:443"
        var tracker = CounterTracker(source: .processes)
        let baseline = Counter(app: app, bytes: .init(down: 100, up: 100), start: started, connections: [
            "known": .init(endpoint: endpoint, bytes: .init(down: 50, up: 25)),
            "closing": .init(endpoint: "192.0.2.2:443", bytes: .init(down: 20, up: 10)),
            "unknown": .init(endpoint: nil, bytes: .init(down: 30, up: 65))
        ])
        XCTAssertNil(tracker.accept(snapshot(seconds: 0, ["Browser.123": baseline])))
        let newer = Counter(app: app, bytes: .init(down: 108, up: 110), start: started, connections: [
            "known": .init(endpoint: endpoint, bytes: .init(down: 65, up: 30)),
            "firstSeen": .init(endpoint: "192.0.2.3:443", bytes: .init(down: 8, up: 10)),
            "unknown": .init(endpoint: nil, bytes: .init(down: 35, up: 70))
        ])
        let reading = try XCTUnwrap(tracker.accept(snapshot(seconds: 2, ["Browser.123": newer])))
        XCTAssertEqual(reading.rows, [.init(app: app, bytes: .init(down: 28, up: 20),
            destinations: [.init(endpoint: endpoint, bytes: .init(down: 15, up: 5))])])

        var reset = newer
        reset.bytes = .init(down: 49, up: 83)
        reset.connections?["known"]?.bytes = .init(down: 1, up: 1)
        reset.connections?["firstSeen"]?.bytes = .init(down: 13, up: 12)
        let fallback = try XCTUnwrap(tracker.accept(snapshot(seconds: 4, ["Browser.123": reset])))
        XCTAssertEqual(fallback.rows, [.init(app: app, bytes: .init(down: 5, up: 2),
            destinations: [.init(endpoint: "192.0.2.3:443", bytes: .init(down: 5, up: 2))])])
    }

    func testIndependentProcessSnapshotsRetainTrafficWhenAnotherConnectionCloses() throws {
        let started = origin.addingTimeInterval(-30)
        let older = """
        ,bytes_in,bytes_out,
        Browser.123,600,300,
        tcp4 127.0.0.1:50001<->192.0.2.1:443,100,50,
        tcp4 127.0.0.1:50002<->192.0.2.2:443,500,250,
        """
        let newer = """
        ,bytes_in,bytes_out,
        Browser.123,140,70,
        tcp4 127.0.0.1:50001<->192.0.2.1:443,140,70,
        """
        var tracker = CounterTracker(source: .processes)
        XCTAssertNil(tracker.accept(snapshot(seconds: 0, try ProcessTraffic.parse(older) { _, _ in (app, started) })))
        let interval = try XCTUnwrap(tracker.accept(snapshot(seconds: 2, try ProcessTraffic.parse(newer) { _, _ in (app, started) })))
        XCTAssertEqual(interval.rows, [TrafficRow(app: app, bytes: .init(down: 40, up: 20),
            destinations: [.init(endpoint: "192.0.2.1:443", bytes: .init(down: 40, up: 20))])])
    }

    func testContinuousFramerHandlesSplitHeadersAndUTF8WithoutPublishingTail() throws {
        var framer = NettopFramer()
        let first = ",interface,bytes_in,bytes_out,\r\n浏览器.123,,10,20,\r\n"
        let next = ",interface,bytes_in,bytes_out,\r\nBrowser.123,,15,25,\r\n"
        let bytes = Data(first.utf8)
        let split = Data(",interface,bytes_in,bytes_out,\r\n".utf8).count + 1
        XCTAssertTrue(try framer.append(Data(bytes.prefix(split)), at: origin, uptime: 0).isEmpty)
        XCTAssertTrue(try framer.append(Data(bytes.dropFirst(split)), at: origin, uptime: 0.01).isEmpty)
        let nextBytes = Data(next.utf8)
        XCTAssertTrue(try framer.append(Data(nextBytes.prefix(5)), at: origin.addingTimeInterval(2), uptime: 2).isEmpty)
        let reports = try framer.append(Data(nextBytes.dropFirst(5)), at: origin.addingTimeInterval(2), uptime: 2)
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(reports.first?.wallTime, origin)
        XCTAssertEqual(reports.first?.csv, ",interface,bytes_in,bytes_out,\n浏览器.123,,10,20,\n")
        let last = try framer.append(Data(",interface,bytes_in,bytes_out,\n".utf8), at: origin.addingTimeInterval(4), uptime: 4)
        XCTAssertEqual(last.first?.uptime, 2)
        XCTAssertTrue(try framer.append(Data(), at: origin.addingTimeInterval(6), uptime: 6).isEmpty)
    }

    func testContinuousDeltaConservesClosedFlowAndShortProcessBytes() throws {
        var tracker = NettopDeltaTracker()
        let started = origin.addingTimeInterval(-30)
        let baseline = Counter(app: app, bytes: .init(down: 10_000, up: 9_000), start: started)
        XCTAssertNil(try tracker.accept(snapshot(seconds: 0, ["Browser.123": baseline])))
        let endpoint = "192.0.2.1:443"
        let delta = Counter(app: app, bytes: .init(down: 655_360, up: 9), start: started, connections: [
            "surviving": .init(endpoint: endpoint, bytes: .init(down: 131_072, up: 10))
        ])
        let exited = Counter(app: .unknown, bytes: .init(up: 524_288), start: nil)
        let measured = try XCTUnwrap(tracker.accept(snapshot(seconds: 2, [
            "Browser.123": delta, "Exited.456": exited
        ])))
        let browser = try XCTUnwrap(measured.rows.first { $0.app == app })
        XCTAssertEqual(browser.bytes, delta.bytes)
        XCTAssertEqual(browser.destinations, [.init(endpoint: endpoint, bytes: .init(down: 131_072))])
        XCTAssertEqual(browser.destinationBreakdown(browser.destinations).unattributed, .init(down: 524_288, up: 9))
        XCTAssertEqual(measured.rows.first { $0.app == .unknown }?.bytes, exited.bytes)
        let repeated = try XCTUnwrap(tracker.accept(snapshot(seconds: 4, ["Browser.123": delta])))
        XCTAssertEqual(repeated.rows.first?.bytes, delta.bytes)
        let idle = try XCTUnwrap(tracker.accept(snapshot(seconds: 6, [:])))
        XCTAssertTrue(idle.rows.isEmpty)
        XCTAssertThrowsError(try tracker.accept(snapshot(seconds: 15, ["Browser.123": delta])))
    }

    func testContinuousDeltaKeepsReusedIdentityUnattributed() throws {
        var tracker = NettopDeltaTracker()
        let old = Counter(app: app, bytes: Bytes(), start: origin.addingTimeInterval(-10))
        XCTAssertNil(try tracker.accept(snapshot(seconds: 0, ["Browser.123": old])))
        let replacement = Counter(app: app, bytes: .init(down: 50), start: origin.addingTimeInterval(1),
                                  connections: ["a": .init(endpoint: "192.0.2.1:443", bytes: .init(down: 50))])
        let interval = try XCTUnwrap(tracker.accept(snapshot(seconds: 2, ["Browser.123": replacement])))
        XCTAssertEqual(interval.rows, [TrafficRow(app: .unknown, bytes: .init(down: 50))])
    }

    func testSnapshotDoesNotInferContinuityFromTwoMissingProcessIdentities() {
        var tracker = CounterTracker(source: .processes)
        let initial = Counter(app: .unknown, bytes: .init(down: 10), start: nil,
                              connections: ["socket": .init(endpoint: nil, bytes: .init(down: 10))])
        var subsequent = initial
        subsequent.bytes.down = 20
        subsequent.connections?["socket"]?.bytes.down = 20
        XCTAssertNil(tracker.accept(snapshot(seconds: 0, ["Unknown.123": initial])))
        XCTAssertNil(tracker.accept(snapshot(seconds: 2, ["Unknown.123": subsequent])))
    }

    func testContinuousDeltaHistoryConservesTotalsAndMissingDestinations() async throws {
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        var tracker = NettopDeltaTracker()
        let started = origin.addingTimeInterval(-30)
        let baseline = Counter(app: app, bytes: .init(down: 9_000), start: started)
        XCTAssertNil(try tracker.accept(snapshot(seconds: 59, ["Browser.123": baseline])))
        let endpoint = "192.0.2.1:443"
        let delta = Counter(app: app, bytes: .init(down: 655_360), start: started, connections: [
            "surviving": .init(endpoint: endpoint, bytes: .init(down: 131_072))
        ])
        let interval = try XCTUnwrap(tracker.accept(snapshot(seconds: 61, ["Browser.123": delta])))
        try await db.save([(.processes, interval)])
        let period = HistoryPeriod(range: .init(start: origin, duration: 120))
        let history = try await db.history(source: .processes, period: period, now: origin.addingTimeInterval(120))
        let details = try await db.destinationHistory(appID: app.id, period: period)
        XCTAssertEqual(history.total, delta.bytes)
        XCTAssertEqual(history.observedSeconds, 2)
        XCTAssertEqual(details.total, delta.bytes)
        XCTAssertEqual(details.rows, [.init(endpoint: endpoint, bytes: .init(down: 131_072))])
    }

    func testNettopHealthRejectsSustainedCPUAndExcessiveFootprint() {
        var health = NettopHealth()
        XCTAssertTrue(health.accept(.init(cpuSeconds: 0, footprint: 1024), at: 0))
        XCTAssertTrue(health.accept(.init(cpuSeconds: 5, footprint: 1024), at: 5))
        XCTAssertFalse(health.accept(.init(cpuSeconds: 10, footprint: 1024), at: 10))
        var healthy = NettopHealth()
        XCTAssertTrue(healthy.accept(.init(cpuSeconds: 0, footprint: 1024), at: 0))
        XCTAssertTrue(healthy.accept(.init(cpuSeconds: 0.1, footprint: 1024), at: 5))
        XCTAssertFalse(healthy.accept(.init(cpuSeconds: 0.2, footprint: 300 * 1024 * 1024), at: 10))
    }

    private func relayChildren() -> [Int32: Date] {
        var pids = [Int32](repeating: 0, count: 64)
        let count = pids.withUnsafeMutableBytes { proc_listchildpids(getpid(), $0.baseAddress, Int32($0.count)) }
        return Dictionary(uniqueKeysWithValues: pids.prefix(max(0, Int(count))).compactMap { pid in
            guard ApplicationIdentity.executablePath(for: pid) == "/usr/bin/script",
                  let start = ProcessTraffic.processStart(pid: pid) else { return nil }
            return (pid, start)
        })
    }

    func testContinuousNettopProducesRealIntervalsAndReapsOnStop() async throws {
        let existing = relayChildren()
        let collector = NettopCollector()
        var measured: [TrafficInterval] = []
        do {
            for try await interval in collector.intervals {
                measured.append(interval)
                if measured.count == 2 { break }
            }
        } catch {
            await collector.stop()
            throw error
        }
        let relays = relayChildren().filter { existing[$0.key] != $0.value }
        let children = relays.keys.compactMap { NettopChild.find(parent: $0) }
        await collector.stop()
        XCTAssertEqual(measured.count, 2)
        XCTAssertEqual(measured.first?.end, measured.last?.start)
        XCTAssertTrue(measured.allSatisfy { $0.elapsed >= 1 && $0.elapsed <= 6 })
        XCTAssertEqual(relays.count, 1)
        XCTAssertEqual(children.count, 1)
        for (pid, start) in relays { XCTAssertNotEqual(ProcessTraffic.processStart(pid: pid), start) }
        for child in children { XCTAssertNotEqual(ProcessTraffic.processStart(pid: child.pid), child.start) }
    }

    func testContinuousNettopWatchdogReapsStalledOwnedChild() async throws {
        let existing = relayChildren()
        let collector = NettopCollector()
        var iterator = collector.intervals.makeAsyncIterator()
        var relay: (key: Int32, value: Date)?
        var stoppedChild: NettopChild?
        var failed = false
        do {
            let first = try await iterator.next()
            if first != nil {
                relay = relayChildren().first { existing[$0.key] != $0.value }
                if let relay, let child = NettopChild.find(parent: relay.key),
                   child.sample() != nil, kill(child.pid, SIGSTOP) == 0 {
                    stoppedChild = child
                    while try await iterator.next() != nil { }
                }
            }
        } catch {
            failed = true
        }
        await collector.stop()
        let child = try XCTUnwrap(stoppedChild)
        let parent = try XCTUnwrap(relay)
        XCTAssertTrue(failed)
        XCTAssertNotEqual(ProcessTraffic.processStart(pid: child.pid), child.start)
        XCTAssertNotEqual(ProcessTraffic.processStart(pid: parent.key), parent.value)
    }

    func testApplicationIdentityRequiresCanonicalAppBundleContainment() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appending(path: "Fixture.app")
        let contents = bundle.appending(path: "Contents")
        let macOS = contents.appending(path: "MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let plist: [String: String] = ["CFBundleIdentifier": "test.coronagraph.fixture",
            "CFBundleName": "Fixture", "CFBundlePackageType": "APPL", "CFBundleExecutable": "Fixture"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        let executable = macOS.appending(path: "Fixture")
        try Data().write(to: executable)
        let outside = root.appending(path: "external")
        try Data().write(to: outside)
        let escaped = macOS.appending(path: "escaped")
        try FileManager.default.createSymbolicLink(at: escaped, withDestinationURL: outside)
        let resolver = ApplicationIdentity()
        XCTAssertEqual(resolver.resolve(path: executable.path, processName: nil).bundleIdentifier, "test.coronagraph.fixture")
        let tool = resolver.resolve(path: "/usr/bin/curl", processName: nil)
        let paths: [Int32: ProcessAncestry.Process] = [
            11: .init(parent: 10, start: origin, path: "/usr/bin/curl"),
            10: .init(parent: 1, start: origin.addingTimeInterval(-10), path: executable.path)
        ]
        let owner = ProcessAncestry.initiator(pid: 11, executor: tool, start: origin) { paths[$0] }
        XCTAssertEqual(owner?.bundleIdentifier, "test.coronagraph.fixture")
        XCTAssertNil(resolver.resolve(path: escaped.path, processName: nil).bundleIdentifier)
        XCTAssertNil(resolver.resolve(path: bundle.appending(path: "not-contained").path, processName: nil).bundleIdentifier)
    }

    func testNettopRejectsMultipleSnapshotsAndCommandTimeoutTerminatesChild() throws {
        let csv = ",bytes_in,bytes_out,\nBrowser.123,100,50,\n"
        XCTAssertThrowsError(try ProcessTraffic.parse(csv + csv) { _, _ in (app, origin) })
        let start = ContinuousClock.now
        XCTAssertThrowsError(try CommandOutput.read("/bin/sleep", arguments: ["10"], timeout: 0.1))
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))
    }

    func testDestinationHistoryMatchesApplicationTotalsAcrossMinuteBoundary() async throws {
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let next = origin.addingTimeInterval(60)
        let interval = TrafficInterval(start: next.addingTimeInterval(-1), end: next.addingTimeInterval(1),
            elapsed: 2, rows: [.init(app: app, bytes: .init(down: 9, up: 5), destinations: [
                .init(endpoint: "192.0.2.1:443", bytes: .init(down: 3, up: 1)),
                .init(endpoint: "[2001:db8::1]:443", bytes: .init(down: 3, up: 1))
            ])])
        try await db.save([(.processes, interval)])
        var measured = Bytes()
        for start in [origin, next] {
            let period = HistoryPeriod(range: .init(start: start, duration: 60))
            let totals = try await db.history(source: .processes, period: period, now: interval.end)
            let endpoints = try await db.destinationHistory(appID: app.id, period: period)
            XCTAssertEqual(endpoints.total, totals.total)
            let total = endpoints.rows.reduce(Bytes()) { $0 + $1.bytes }
            XCTAssertNotNil(totals.total.difference(from: total))
            measured = measured + total
        }
        XCTAssertEqual(measured, Bytes(down: 6, up: 2))
        let all = try await db.history(source: .processes, period: .init(range: .init(start: origin, duration: 120)),
                                       now: interval.end)
        XCTAssertEqual(all.total, interval.rows[0].bytes)
    }

    func testMihomoParsesConnectionWithoutGuessingUnknownApp() throws {
        let data = Data("""
            {"downloadTotal":1500,"uploadTotal":1000,"connections":[
              {"id":"a","download":600,"upload":210,"start":"2026-11-17T03:00:00.123456789Z",
               "metadata":{"processPath":"/usr/bin/curl","host":"Example.COM","destinationIP":"192.0.2.1"}},
              {"id":"b","download":900,"upload":790,"metadata":{"process":"unverified","host":"","destinationIP":"2001:db8::1"}}
            ]}
            """.utf8)
        let snapshot = try Mihomo.parse(data)
        XCTAssertEqual(snapshot.proxyTotals, Bytes(down: 1500, up: 1000))
        XCTAssertEqual(snapshot.counters["a"]?.app.name, "curl")
        XCTAssertNil(snapshot.counters["a"]?.initiator)
        XCTAssertNotNil(snapshot.counters["a"]?.start)
        XCTAssertEqual(snapshot.counters["a"]?.bytes, Bytes(down: 600, up: 210))
        XCTAssertEqual(snapshot.counters["b"]?.app, .unknown)
        XCTAssertEqual(snapshot.counters["a"]?.target, "example.com")
        XCTAssertEqual(snapshot.counters["b"]?.target, "2001:db8::1")
    }

    func testTargetBreakdownNeverOverattributesApplicationBytes() {
        let row = TrafficRow(app: app, bytes: .init(down: 100, up: 40))
        let known = DestinationTraffic(endpoint: "example.com", bytes: .init(down: 60, up: 40))
        let valid = row.destinationBreakdown([known])
        XCTAssertEqual(valid.known, [known])
        XCTAssertEqual(valid.unattributed, .init(down: 40))
        let invalid = row.destinationBreakdown([known, .init(endpoint: "other", bytes: .init(up: 1))])
        XCTAssertTrue(invalid.known.isEmpty)
        XCTAssertEqual(invalid.unattributed, row.bytes)
    }

    func testTargetsRankAcrossAppsAndPreserveUnattributedBytes() throws {
        let other = Application(id: "other", name: "Other")
        let rows = [TrafficRow(app: app, bytes: .init(down: 100, up: 20)),
                    TrafficRow(app: other, bytes: .init(down: 80, up: 30))]
        let targets: [String: [DestinationTraffic]] = [
            app.id: [.init(endpoint: "example.com", bytes: .init(down: 60, up: 10))],
            other.id: [.init(endpoint: "example.com", bytes: .init(down: 80, up: 30))]
        ]
        let ranked = TrafficTargetGroup.ranked(rows, targets: targets)
        XCTAssertEqual(ranked.map(\.endpoint), ["example.com", nil])
        let known = try XCTUnwrap(ranked.first)
        XCTAssertEqual(known.rows.map(\.app), [other, app])
        XCTAssertEqual(known.bytes, .init(down: 140, up: 40))
        XCTAssertEqual(ranked.reduce(Bytes()) { $0 + $1.bytes }, .init(down: 180, up: 50))
    }

    func testTrafficTrendAndMinuteDetailsDistinguishIdleFromMissingHistory() async throws {
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let idle = origin.addingTimeInterval(60)
        let missing = origin.addingTimeInterval(120)
        let range = DateInterval(start: origin, duration: 180)
        let rows = [
            TrafficRow(app: app, bytes: Bytes(down: 100, up: 25)),
            TrafficRow(app: .unattributed, bytes: Bytes(down: 40, up: 5))
        ]
        try await db.save([
            (.mihomo, .init(start: origin, end: idle, elapsed: 60, rows: rows)),
            (.mihomo, .init(start: idle, end: missing, elapsed: 60, rows: [])),
            (.processes, .init(start: missing, end: range.end, elapsed: 60, rows: rows))
        ])
        let trend = try await db.trafficTrend(source: .mihomo, in: range)
        XCTAssertEqual(trend.map(\.date), [origin, idle])
        XCTAssertEqual(trend.map(\.value), [170, 0])

        let active = try await db.history(source: .mihomo,
            period: .init(range: DateInterval(start: origin, end: idle)), now: range.end)
        let idleHistory = try await db.history(source: .mihomo,
            period: .init(range: DateInterval(start: idle, end: missing)), now: range.end)
        let missingHistory = try await db.history(source: .mihomo,
            period: .init(range: DateInterval(start: missing, end: range.end)), now: range.end)
        XCTAssertEqual(active.rows, rows)
        XCTAssertEqual(idleHistory.observedSeconds, 60)
        XCTAssertEqual(idleHistory.recordedTotal, Bytes())
        XCTAssertTrue(idleHistory.rows.isEmpty)
        XCTAssertEqual(missingHistory.observedSeconds, 0)
        XCTAssertNil(missingHistory.recordedTotal)
        XCTAssertTrue(missingHistory.rows.isEmpty)
    }

    func testHistoryPersistsByDayMonthAndSourceWithCoverageGaps() async throws {
        let dates = HistoryCalendar(timeZone: try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai")))
        let midnight = try XCTUnwrap(dates.calendar.date(from: DateComponents(year: 2026, month: 11, day: 17)))
        let dbURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dbURL, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dbURL) }
        let path = dbURL.appending(path: "traffic.sqlite3").path
        let departure = midnight.addingTimeInterval(-1)
        let arrival = midnight.addingTimeInterval(1)
        let db = try HistoryDatabase(path: path, dates: dates)
        try await db.save([
            (.mihomo, .init(start: departure, end: arrival, elapsed: 2,
                           rows: [.init(app: app, bytes: Bytes(down: 101, up: 40))])),
            (.interfaces, .init(start: departure, end: arrival, elapsed: 2,
                               rows: [.init(app: .all, bytes: Bytes(down: 60, up: 20))])),
            (.mihomo, .init(start: arrival, end: arrival.addingTimeInterval(2), elapsed: 2, rows: []))
        ])
        let reopened = try HistoryDatabase(path: path, dates: dates)
        let now = midnight.addingTimeInterval(10)
        let today = dates.period(containing: now, unit: .day)
        let month = dates.period(containing: now, unit: .month)
        let appToday = try await reopened.history(source: .mihomo, period: today, now: now)
        let appMonth = try await reopened.history(source: .mihomo, period: month, now: now)
        let network = try await reopened.history(source: .interfaces, period: today, now: now)

        XCTAssertEqual(appToday.rows, [.init(app: app, bytes: Bytes(down: 51, up: 20))])
        XCTAssertEqual(appToday.observedSeconds, 3)
        XCTAssertEqual(appToday.missing, [.init(start: midnight.addingTimeInterval(3), end: now)])
        XCTAssertEqual(appMonth.total, Bytes(down: 101, up: 40))
        XCTAssertEqual(network.total, Bytes(down: 30, up: 10))
        XCTAssertEqual(network.observedSeconds, 1)
    }

    func testMinuteQueriesIncludeLegacyTotalsOnlyForWholeDays() async throws {
        let dates = HistoryCalendar(timeZone: .gmt)
        let day = dates.period(containing: origin, unit: .day)
        let start = day.range.start
        let minute = start.addingTimeInterval(3_600)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "history.sqlite3").path
        let db = try HistoryDatabase(path: path, dates: dates)
        var legacy: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &legacy), SQLITE_OK)
        let key = dates.dayKey(start)
        let status = sqlite3_exec(legacy, """
            INSERT INTO usage VALUES ('processes', '\(key)', '\(app.id)', 'Browser', 90, 10);
            INSERT INTO resource_usage VALUES ('\(key)', '\(app.id)', 'Browser', 7, 10, 0, 0, 3, 1);
            INSERT INTO coverage VALUES ('processes', \(start.timeIntervalSince1970), \(start.timeIntervalSince1970 + 5));
            """, nil, nil, nil)
        sqlite3_close(legacy)
        XCTAssertEqual(status, SQLITE_OK)

        try await db.save([(.processes, .init(start: minute.addingTimeInterval(-1), end: minute.addingTimeInterval(1),
                                             elapsed: 2, rows: [.init(app: app, bytes: .init(down: 21, up: 10))]))],
                          resources: [.init(rows: [.init(app: app, cpuPercent: 100, cpuMilliwatts: 500)],
                                            timestamp: minute.addingTimeInterval(1), elapsed: 2)])
        let narrow = HistoryPeriod(range: .init(start: minute, duration: 60))
        let earlier = HistoryPeriod(range: .init(start: start, duration: 60))
        let part = try await db.history(source: .processes, period: narrow, now: day.range.end)
        let whole = try await db.history(source: .processes, period: day, now: day.range.end)
        let legacyPart = try await db.history(source: .processes, period: earlier, now: day.range.end)
        let cpuPart = try await db.cpuHistory(period: narrow)
        let cpuWhole = try await db.cpuHistory(period: day)
        let cpuTrend = try await db.cpuTrend(in: day.range)
        let excludesLegacy = try await db.hasExcludedDailyRecords(source: .processes, period: narrow)
        let wholeExcludesLegacy = try await db.hasExcludedDailyRecords(source: .processes, period: day)
        XCTAssertEqual(part.total, .init(down: 11, up: 5))
        XCTAssertEqual(whole.total, .init(down: 111, up: 20))
        XCTAssertEqual(whole.recordedTotal, .init(down: 111, up: 20))
        XCTAssertEqual(whole.observedSeconds, 7)
        XCTAssertEqual(legacyPart.observedSeconds, 0)
        XCTAssertTrue(excludesLegacy)
        XCTAssertNil(legacyPart.recordedTotal)
        XCTAssertFalse(wholeExcludesLegacy)
        XCTAssertEqual(cpuPart.first?.cpuSeconds, 1)
        XCTAssertEqual(cpuPart.first?.cpuPercent, 100)
        XCTAssertEqual(cpuWhole.first?.cpuSeconds, 9)
        XCTAssertEqual(cpuWhole.first?.cpuJoules, 4)
        XCTAssertEqual(cpuTrend.map(\.date), [minute.addingTimeInterval(-60), minute])
        XCTAssertEqual(cpuTrend.map(\.value), [1, 1])
    }

    @MainActor
    func testInterfaceHistoryRefreshesOnlyAfterSuccessfulInterfaceWrites() async throws {
        let database = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let writer = HistoryWriter(database: database)
        let interval = TrafficInterval(start: origin, end: origin.addingTimeInterval(1), elapsed: 1, rows: [])
        writer.enqueue((.processes, interval), to: \.traffic)
        await writer.flush()
        XCTAssertNil(writer.lastSavedInterfaceDate)
        writer.enqueue((.interfaces, interval), to: \.traffic)
        XCTAssertNil(writer.lastSavedInterfaceDate)
        await writer.flush()
        XCTAssertEqual(writer.lastSavedInterfaceDate, interval.end)
    }

    @MainActor
    func testHistoryWriterLimitsFailedWritesAndResumesWithoutDuplicatingSamples() async throws {
        let dates = HistoryCalendar(timeZone: .gmt)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "history.sqlite3").path
        let database = try HistoryDatabase(path: path, dates: dates)
        let writer = HistoryWriter(database: database)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        XCTAssertEqual(sqlite3_exec(connection, """
            CREATE TRIGGER reject_utilization BEFORE INSERT ON utilization_samples
            BEGIN SELECT RAISE(ABORT, 'write failed'); END;
            """, nil, nil, nil), SQLITE_OK)

        let traffic = [TrafficRow(app: app, bytes: Bytes(down: 12, up: 4))]
        let first = TrafficInterval(start: origin, end: origin.addingTimeInterval(1), elapsed: 1, rows: traffic)
        XCTAssertTrue(writer.enqueue((.processes, first), to: \.traffic, rows: traffic.count))
        XCTAssertTrue(writer.enqueue(UtilizationSample(date: origin, memory: 50, gpu: nil), to: \.utilization))
        await writer.flush()
        XCTAssertEqual(writer.warning, L10n.text("无法保存这段时间的本地历史。"))

        for offset in 1..<(HistoryWriter.sampleLimit - 1) {
            let sample = UtilizationSample(date: origin.addingTimeInterval(Double(offset)), memory: 50, gpu: nil)
            XCTAssertTrue(writer.enqueue(sample, to: \.utilization))
        }
        let skipped = TrafficInterval(start: first.end, end: origin.addingTimeInterval(2), elapsed: 1, rows: traffic)
        XCTAssertFalse(writer.enqueue((.processes, skipped), to: \.traffic, rows: traffic.count))
        await writer.flush()
        XCTAssertFalse(writer.enqueue((.processes, skipped), to: \.traffic, rows: traffic.count))

        XCTAssertEqual(sqlite3_exec(connection, "DROP TRIGGER reject_utilization", nil, nil, nil), SQLITE_OK)
        await writer.flush()
        let next = TrafficInterval(start: origin.addingTimeInterval(3), end: origin.addingTimeInterval(4),
                                   elapsed: 1, rows: traffic)
        XCTAssertTrue(writer.enqueue((.processes, next), to: \.traffic, rows: traffic.count))
        await writer.flush()
        await writer.flush()

        let period = HistoryPeriod(range: DateInterval(start: origin, end: next.end))
        let saved = try await database.history(source: .processes, period: period, now: next.end)
        XCTAssertEqual(saved.total, Bytes(down: 24, up: 8))
        XCTAssertEqual(saved.missing, [DateInterval(start: first.end, end: next.start)])
        let utilization = try await database.utilizationHistory(
            in: DateInterval(start: origin, duration: Double(HistoryWriter.sampleLimit)))
        XCTAssertEqual(utilization.count, HistoryWriter.sampleLimit - 1)
        XCTAssertEqual(writer.warning, L10n.text("本地历史缓冲区达到上限，部分样本未保存。"))
    }

    @MainActor
    func testHistoryWriterCapsApplicationRowsAcrossSamples() async throws {
        let database = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let writer = HistoryWriter(database: database)
        let rows = Array(repeating: ApplicationResourceUsage(app: app), count: HistoryWriter.rowLimit)
        let reading = ResourceReading(rows: rows, timestamp: origin, elapsed: 2)
        let small = ResourceReading(rows: [ApplicationResourceUsage(app: app)], timestamp: origin, elapsed: 2)
        XCTAssertTrue(writer.enqueue(reading, to: \.resources, rows: reading.rows.count))
        XCTAssertFalse(writer.enqueue(small, to: \.resources, rows: small.rows.count))
        XCTAssertTrue(writer.enqueue(UtilizationSample(date: origin, memory: 50, gpu: nil), to: \.utilization))
        await writer.flush()
        XCTAssertTrue(writer.enqueue(small, to: \.resources, rows: small.rows.count))
    }

    private func counter(_ down: UInt64, _ up: UInt64, start: Date? = nil) -> Counter {
        Counter(app: app, bytes: Bytes(down: down, up: up), start: start)
    }

    private func snapshot(seconds: TimeInterval, _ counters: [String: Counter],
                          proxyTotals: Bytes? = nil) -> CounterSnapshot {
        CounterSnapshot(counters: counters, proxyTotals: proxyTotals,
                        wallTime: origin.addingTimeInterval(seconds), uptime: 100 + seconds)
    }
}
