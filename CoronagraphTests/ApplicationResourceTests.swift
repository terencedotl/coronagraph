import AppKit
import Foundation
import SQLite3
import SwiftUI
import XCTest

final class ApplicationResourceTests: XCTestCase {
    private let browser = Application(id: "bundle:browser", name: "Browser")
    private let editor = Application(id: "bundle:editor", name: "Editor")
    private let instant = Date(timeIntervalSince1970: 1_800_000_000)

    @MainActor
    func testApplicationPreferencesPreserveDefaultsAndRestoreConfiguredValues() throws {
        let suite = "CoronagraphTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let database = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let monitor = Monitor(defaults: defaults, database: database)
        XCTAssertEqual(monitor.appLanguage, .system)
        XCTAssertNil(defaults.object(forKey: "appLanguage"))
        XCTAssertEqual(monitor.startupDestination, .statistics)
        XCTAssertEqual(monitor.dockVisibility, .windows)
        XCTAssertTrue(monitor.fillOnTitlebarDoubleClick)
        XCTAssertFalse(monitor.overviewFloats)
        XCTAssertEqual(monitor.overviewSpace, .system)
        XCTAssertEqual(monitor.page, .memory)
        XCTAssertEqual(monitor.statisticsPage, .traffic)
        XCTAssertEqual(monitor.defaultStatisticsRange, .lastDay)

        var windowPreferenceChanges = 0
        var languages: [AppLanguage] = []
        monitor.updateLanguage = { languages.append($0) }
        monitor.appLanguage = .japanese
        monitor.appLanguage = .japanese
        XCTAssertEqual(languages, [.japanese])
        monitor.updateWindowPreferences = { windowPreferenceChanges += 1 }
        monitor.startupDestination = .menuBar
        monitor.dockVisibility = .always
        monitor.fillOnTitlebarDoubleClick = false
        monitor.overviewFloats = true
        monitor.overviewSpace = .all
        monitor.defaultOverviewPage = .cpu
        monitor.defaultStatisticsPage = .memory
        monitor.defaultStatisticsRange = .today
        XCTAssertEqual(windowPreferenceChanges, 3)
        XCTAssertEqual(monitor.page, .memory)
        XCTAssertEqual(monitor.statisticsPage, .traffic)

        let restored = Monitor(defaults: defaults, database: database)
        XCTAssertEqual(restored.appLanguage, .japanese)
        restored.appLanguage = .system
        XCTAssertNil(defaults.object(forKey: "appLanguage"))
        XCTAssertEqual(restored.startupDestination, .menuBar)
        XCTAssertEqual(restored.dockVisibility, .always)
        XCTAssertFalse(restored.fillOnTitlebarDoubleClick)
        XCTAssertTrue(restored.overviewFloats)
        XCTAssertEqual(restored.overviewSpace, .all)
        XCTAssertEqual(restored.page, .cpu)
        XCTAssertEqual(restored.statisticsPage, .memory)
        XCTAssertEqual(restored.defaultStatisticsRange, .today)

        for key in ["appLanguage", "startupDestination", "dockVisibility", "overviewSpace",
                    "defaultOverviewPage", "defaultStatisticsPage", "defaultStatisticsRange"] {
            defaults.set("invalid", forKey: key)
        }
        let fallback = Monitor(defaults: defaults, database: database)
        XCTAssertEqual(fallback.appLanguage, .system)
        XCTAssertEqual(fallback.startupDestination, .statistics)
        XCTAssertEqual(fallback.dockVisibility, .windows)
        XCTAssertEqual(fallback.overviewSpace, .system)
        XCTAssertEqual(fallback.page, .memory)
        XCTAssertEqual(fallback.statisticsPage, .traffic)
        XCTAssertEqual(fallback.defaultStatisticsRange, .lastDay)
    }

    func testExplicitDestinationsAndDockPolicies() {
        XCTAssertEqual(StartupDestination.explicit("monitor"), .monitor)
        XCTAssertEqual(StartupDestination.explicit("statistics"), .statistics)
        XCTAssertNil(StartupDestination.explicit("menuBar"))
        XCTAssertNil(StartupDestination.explicit("unknown"))
        XCTAssertEqual(OverviewSpace.system.behavior, [])
        XCTAssertEqual(OverviewSpace.current.behavior, .moveToActiveSpace)
        XCTAssertEqual(OverviewSpace.all.behavior, .canJoinAllSpaces)
    }

    @MainActor
    func testLegacyDockPreferencesMigrateToWindowBasedVisibility() throws {
        let suite = "CoronagraphTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let database = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        for legacy in ["never", "statistics"] {
            defaults.set(legacy, forKey: "dockVisibility")
            let monitor = Monitor(defaults: defaults, database: database)
            XCTAssertEqual(monitor.dockVisibility, .windows)
            XCTAssertEqual(defaults.string(forKey: "dockVisibility"), "windows")
        }
        XCTAssertEqual(DockVisibility.allCases, [.windows, .always])
    }

    func testDockPreservesApplicationMenuWhileAnyIndependentWindowIsOpen() {
        XCTAssertEqual(DockVisibility.windows.policy(openWindows: []), .accessory)
        XCTAssertEqual(DockVisibility.always.policy(openWindows: []), .regular)
        for layout in WindowLayout.allCases {
            XCTAssertEqual(DockVisibility.windows.policy(openWindows: [layout]), .regular)
            XCTAssertEqual(DockVisibility.always.policy(openWindows: [layout]), .regular)
        }
        var openWindows = Set(WindowLayout.allCases)
        openWindows.remove(.statistics)
        XCTAssertEqual(DockVisibility.windows.policy(openWindows: openWindows), .regular)
        openWindows.remove(.overview)
        XCTAssertEqual(DockVisibility.windows.policy(openWindows: openWindows), .accessory)
    }

    func testWindowFrameRecoveryRespectsAvailableDisplaysAndMinimumSize() {
        let primary = NSRect(x: 0, y: 40, width: 1000, height: 700)
        let external = NSRect(x: -1400, y: 0, width: 1400, height: 900)
        let minimum = NSSize(width: 400, height: 300)
        let externalWindow = NSRect(x: -1200, y: 100, width: 600, height: 500)
        XCTAssertEqual(WindowLayout.reachableFrame(externalWindow, visibleFrames: [primary, external],
                                                     minimumSize: minimum), externalWindow)
        let recovered = WindowLayout.reachableFrame(externalWindow, visibleFrames: [primary], minimumSize: minimum)
        XCTAssertTrue(primary.contains(recovered))
        XCTAssertEqual(recovered.size, externalWindow.size)
        let oversized = NSRect(x: 50, y: 50, width: 1600, height: 1000)
        XCTAssertEqual(WindowLayout.reachableFrame(oversized, visibleFrames: [primary], minimumSize: minimum), primary)
        let smallScreen = NSRect(x: 0, y: 0, width: 320, height: 240)
        let constrained = WindowLayout.reachableFrame(oversized, visibleFrames: [smallScreen], minimumSize: minimum)
        XCTAssertEqual(constrained.size, minimum)
        XCTAssertEqual(constrained.maxY, smallScreen.maxY)
        XCTAssertEqual(constrained.minX, smallScreen.minX)
        let centered = WindowLayout.centeredFrame(size: externalWindow.size, in: external, minimumSize: minimum)
        XCTAssertEqual(centered, NSRect(x: -1000, y: 200, width: 600, height: 500))
        XCTAssertEqual(WindowLayout.centeredFrame(size: oversized.size, in: smallScreen, minimumSize: minimum), constrained)
    }

    @MainActor
    func testTitlebarDoubleClickFillsAndCentersWithoutTakingControlClicks() throws {
        _ = NSApplication.shared
        let suite = "CoronagraphTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let monitor = Monitor(defaults: defaults, database: db)
        let screen = try XCTUnwrap(NSScreen.main?.visibleFrame)
        for layout in WindowLayout.allCases {
            let size = NSSize(width: layout.minimumContentSize.width + 24, height: layout.minimumContentSize.height + 10)
            let window = NSWindow(contentRect: NSRect(origin: screen.origin, size: size),
                                  styleMask: MainWindowConfiguration.styleMask, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentMinSize = layout.minimumContentSize
            let accessory = NSTitlebarAccessoryViewController()
            accessory.layoutAttribute = .right
            accessory.view = NSButton(title: "Test", target: nil, action: nil)
            accessory.view.frame.size = NSSize(width: 100, height: 24)
            window.addTitlebarAccessoryViewController(accessory)
            window.display()
            let original = window.frame
            let visible = try XCTUnwrap(window.screen?.visibleFrame)
            guard visible.width > original.width, visible.height > original.height else { throw XCTSkip("Small display") }
            func click(_ point: NSPoint, count: Int = 2, modifiers: NSEvent.ModifierFlags = []) throws -> Bool {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point,
                    modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: count, pressure: 1))
                return monitor.handleTitlebarDoubleClick(event, layout: layout)
            }
            func titlePoint() -> NSPoint {
                NSPoint(x: window.frame.width / 2, y: (window.contentLayoutRect.maxY + window.frame.height) / 2)
            }
            XCTAssertFalse(try click(titlePoint(), count: 1))
            XCTAssertFalse(try click(titlePoint(), modifiers: .control))
            XCTAssertFalse(try click(NSPoint(x: 100, y: window.contentLayoutRect.maxY - 1)))
            let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
            for view in [zoom, accessory.view] {
                XCTAssertFalse(try click(view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)))
            }
            monitor.fillOnTitlebarDoubleClick = false
            XCTAssertFalse(try click(titlePoint()))
            XCTAssertEqual(window.frame, original)
            monitor.fillOnTitlebarDoubleClick = true
            XCTAssertTrue(try click(titlePoint()))
            XCTAssertEqual(window.frame, visible)
            XCTAssertFalse(window.styleMask.contains(.fullScreen))
            XCTAssertEqual(defaults.string(forKey: layout.sizeBeforeFillKey).map(NSSizeFromString), original.size)
            XCTAssertTrue(try click(titlePoint()))
            XCTAssertEqual(window.frame.size, original.size)
            XCTAssertEqual(window.frame.midX, visible.midX, accuracy: 0.5)
            XCTAssertEqual(window.frame.midY, visible.midY, accuracy: 0.5)
            window.setFrame(visible, display: false)
            defaults.removeObject(forKey: layout.sizeBeforeFillKey)
            XCTAssertTrue(try click(titlePoint()))
            XCTAssertNotEqual(window.frame, visible)
            XCTAssertTrue(visible.contains(window.frame))
        }
    }

    @MainActor
    func testInitiatorDetailsRenderWithToolAndAppDestinations() async throws {
        _ = NSApplication.shared
        let tool = Application(id: "tool", name: "curl")
        let agent = Application(id: "agent", name: "Codex")
        let traffic = TrafficBreakdown(bytes: .init(down: 800_000, up: 500),
                                    targets: ["download.example": .init(down: 800_000, up: 500)])
        let rows = ApplicationTraffic.merge(native: [], proxy: [
            .init(app: agent, bytes: .init(down: 64_000, up: 320),
                  destinations: [.init(endpoint: "api.example", bytes: .init(down: 64_000, up: 320))]),
            .init(app: tool, bytes: traffic.bytes, destinations: traffic.destinations, initiators: [agent: traffic])
        ])
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.executionBreakdown.map(\.app), [agent, tool])
        for (width, realtime) in [(420.0, true), (620.0, false)] {
            let view = DestinationUsage(row: row, realtime: realtime, history: nil, source: .applications)
            let host = NSHostingView(rootView: view.frame(width: width).padding(8).background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.appearance = NSAppearance(named: realtime ? .aqua : .darkAqua)
            window.contentView = host
            window.display()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.width, width + 16)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "initiator-details-\(Int(width))"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @MainActor
    func testGeneralSettingsRenderInSystemAppearances() async throws {
        _ = NSApplication.shared
        let suite = "CoronagraphTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let database = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let monitor = Monitor(defaults: defaults, database: database)
        monitor.openSettings(.general)
        let size = NSSize(width: 820, height: 640)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let controller = NSHostingController(rootView: StatisticsWindow(monitor: monitor))
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable, .resizable]
            window.setContentSize(size)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.alphaValue = 0
            window.orderBack(nil)
            window.display()
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(300))
            let host = controller.view
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.size, size)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "general-settings-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testAggregatesHelperProcessesAndIgnoresReusedPID() throws {
        var tracker = ApplicationResourceTracker()
        let main = ProcessResources.Identity(pid: 1, start: 50)
        let helper = ProcessResources.Identity(pid: 2, start: 70)
        let reused = ProcessResources.Identity(pid: 2, start: 90)
        let first = tracker.accept([
            main: process(browser, ticks: 100, memory: 80, energy: 500),
            helper: process(browser, ticks: 100, memory: 20, energy: 100)
        ], at: 10, timestamp: instant, nanosecondsPerTick: 40)
        XCTAssertEqual(first.rows.first?.memoryBytes, 100)
        XCTAssertNil(first.rows.first?.cpuPercent)
        XCTAssertNil(first.rows.first?.cpuMilliwatts)

        let next = tracker.accept([
            main: process(browser, ticks: 50_000_100, memory: 96, energy: 4_000_000_500),
            helper: process(browser, ticks: 25_000_100, memory: 24, energy: 2_000_000_100)
        ], at: 12, timestamp: instant.addingTimeInterval(2), nanosecondsPerTick: 40)
        XCTAssertEqual(next.rows.first?.memoryBytes, 120)
        XCTAssertEqual(next.rows.first?.cpuPercent, 150)
        XCTAssertEqual(next.rows.first?.cpuMilliwatts, 3000)

        let replacement = tracker.accept([
            reused: process(editor, ticks: 300_000_000, memory: 70, energy: 9_000_000_000)
        ], at: 14, timestamp: instant.addingTimeInterval(4), nanosecondsPerTick: 40)
        XCTAssertEqual(replacement.rows.first?.app, editor)
        XCTAssertNil(replacement.rows.first?.cpuPercent)
        XCTAssertNil(replacement.rows.first?.cpuMilliwatts)
    }

    func testGPUCounterDeltasExcludeNewClientsResetsAndPIDReuse() {
        var tracker = GPUActivityTracker()
        let process = ProcessResources.Identity(pid: 10, start: 1)
        let replacement = ProcessResources.Identity(pid: 10, start: 2)
        let client = GPUActivityTracker.Client(registryID: 1, process: process, appID: browser.id, counterCount: 1)
        let newClient = GPUActivityTracker.Client(registryID: 2, process: process, appID: browser.id, counterCount: 1)
        let reused = GPUActivityTracker.Client(registryID: 1, process: replacement, appID: editor.id, counterCount: 1)
        XCTAssertTrue(tracker.accept([client: 100], validInterval: false).isEmpty)
        XCTAssertEqual(tracker.accept([client: 120, newClient: 9_000], validInterval: true), [process: 20])
        XCTAssertEqual(tracker.accept([client: 1, newClient: 9_050], validInterval: true), [process: 50])
        XCTAssertTrue(tracker.accept([reused: 10_000], validInterval: true).isEmpty)
        XCTAssertTrue(tracker.accept([reused: 11_000], validInterval: false).isEmpty)
        XCTAssertEqual(tracker.accept([reused: 11_000], validInterval: true), [replacement: 0])
        let shares = GPUActivityTracker.addShares([
            .init(app: browser, gpuActivity: 75), .init(app: editor, gpuActivity: 25),
            .init(app: .unknown)
        ])
        XCTAssertEqual(shares.map(\.gpuShare), [75, 25, nil])
    }

    func testGPUHistoryPreservesActivityAcrossMinuteBoundariesAndUnknowns() async throws {
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let minute = HistoryCalendar.minuteStart(instant)
        let timestamp = minute.addingTimeInterval(1)
        try await db.save([], resources: [
            .init(rows: [.init(app: browser, gpuActivity: 90), .init(app: editor, gpuActivity: 10),
                         .init(app: .unknown)], timestamp: timestamp, elapsed: 2)
        ])
        let first = try await db.gpuHistory(period: .init(range: .init(start: minute.addingTimeInterval(-60), duration: 60)))
        XCTAssertEqual(first.first { $0.app == browser }?.gpuActivity, 45)
        XCTAssertEqual(first.first { $0.app == editor }?.gpuActivity, 5)
        XCTAssertEqual(first.first { $0.app == browser }?.gpuShare, 90)
        XCTAssertEqual(first.count, 2)
        let both = try await db.gpuHistory(period: .init(range: .init(start: minute.addingTimeInterval(-60), duration: 120)))
        XCTAssertEqual(both.first { $0.app == browser }?.gpuActivity, 90)
    }

    func testBatteryFilterUsesOnlyWholeConfirmedDischargingMinutes() async throws {
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let start = HistoryCalendar.minuteStart(instant)
        let battery: [BatterySample] = [
            .init(date: start.addingTimeInterval(20), percent: 80, powerSource: .battery, state: .discharging),
            .init(date: start.addingTimeInterval(80), percent: 79, powerSource: .battery, state: .discharging),
            .init(date: start.addingTimeInterval(140), percent: 78, powerSource: .battery, state: .discharging),
            .init(date: start.addingTimeInterval(180), percent: 78, powerSource: .adapter, state: .charging),
            .init(date: start.addingTimeInterval(240), percent: 80, powerSource: .battery, state: .discharging),
            .init(date: start.addingTimeInterval(480), percent: 79, powerSource: .battery, state: .discharging)
        ]
        let readings = [40.0, 100, 160, 190, 310].map { offset in
            ResourceReading(rows: [.init(app: browser, cpuMilliwatts: 500)], timestamp: start.addingTimeInterval(offset), elapsed: 2)
        }
        let range = DateInterval(start: start, duration: 540)
        try await db.save([], resources: readings, battery: battery)
        let all = try await db.energyHistory(period: .init(range: range), onlyBattery: false)
        XCTAssertEqual(all.first?.cpuJoules, 5)
        let unplugged = try await db.energyHistory(period: .init(range: range), onlyBattery: true)
        XCTAssertEqual(unplugged.first?.cpuJoules, 1)
        let trend = try await db.energyTrend(in: range, onlyBattery: true)
        XCTAssertEqual(trend.map(\.date), [start.addingTimeInterval(60)])
        XCTAssertEqual(trend.map(\.value), [1])
        let minute = try await db.energyHistory(period: .init(range: DateInterval(start: start.addingTimeInterval(60), duration: 60)), onlyBattery: true)
        XCTAssertEqual(minute.first?.cpuJoules, 1)
    }

    func testCPUHistoryMigratesExistingUtilizationTableAndKeepsMemoryPeak() async throws {
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &connection), SQLITE_OK)
        let date = HistoryCalendar.minuteStart(instant)
        XCTAssertEqual(sqlite3_exec(connection, """
            CREATE TABLE utilization_samples (sampled_at REAL PRIMARY KEY NOT NULL, memory INTEGER, gpu INTEGER) WITHOUT ROWID;
            INSERT INTO utilization_samples VALUES (\(date.timeIntervalSince1970), 38, 12);
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(connection)
        let db = try HistoryDatabase(path: path.path, dates: HistoryCalendar(timeZone: .gmt))
        let next = date.addingTimeInterval(60)
        try await db.save([], memory: [
            .init(rows: [.init(app: browser, memoryBytes: 100)], timestamp: date, elapsed: 0),
            .init(rows: [.init(app: browser, memoryBytes: 300)], timestamp: next, elapsed: 0)
        ], utilization: [.init(date: next, memory: 45, gpu: 10, cpu: 23)])
        let range = DateInterval(start: date, duration: 120)
        let samples = try await db.utilizationHistory(in: range)
        XCTAssertEqual(samples.map(\.memory), [38, 45])
        XCTAssertEqual(samples.map(\.gpu), [12, 10])
        XCTAssertEqual(samples.map(\.cpu), [nil, 23])
        let memory = try await db.memoryAverageHistory(period: .init(range: range))
        XCTAssertEqual(memory.minuteRows.first?.memoryBytes, 200)
        XCTAssertEqual(memory.minuteRows.first?.memoryPeakBytes, 300)
    }

    func testSortUsesRawValuesWithMissingValuesAlwaysLast() {
        let rows = [
            ApplicationResourceUsage(app: browser, cpuPercent: 20, memoryBytes: 2_000),
            ApplicationResourceUsage(app: editor, cpuPercent: 100, memoryBytes: 1_000),
            ApplicationResourceUsage(app: Application(id: "missing", name: "Missing"))
        ]
        var order = MetricOrder("cpu")
        let value: (ApplicationResourceUsage, String) -> Double? = {
            $1 == "cpu" ? $0.cpuPercent : $0.memoryBytes.map(Double.init)
        }
        XCTAssertEqual(order.sorted(rows, app: \.app, value: value).map(\.app.id), [editor.id, browser.id, "missing"])
        order.select("cpu")
        XCTAssertEqual(order.sorted(rows, app: \.app, value: value).map(\.app.id), [browser.id, editor.id, "missing"])
        order.select("memory")
        XCTAssertTrue(order.descending)
        XCTAssertEqual(order.sorted(rows, app: \.app, value: value).map(\.app.id), [browser.id, editor.id, "missing"])
    }

    func testCPUHistoryAccumulatesTimeAndEnergyAcrossMidnightAndSkipsMemoryOnlyRows() async throws {
        let dates = HistoryCalendar(timeZone: try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai")))
        let midnight = try XCTUnwrap(dates.calendar.date(from: DateComponents(year: 2026, month: 11, day: 17)))
        let db = try HistoryDatabase(path: ":memory:", dates: dates)
        let nextDay = midnight.addingTimeInterval(1)
        try await db.save([], resources: [
            ResourceReading(rows: [
                .init(app: browser, cpuPercent: 75, memoryBytes: 1000, cpuMilliwatts: 400),
                .init(app: editor, memoryBytes: 500)
            ], timestamp: nextDay, elapsed: 2),
            ResourceReading(rows: [.init(app: browser, cpuPercent: 25, memoryBytes: 3000, cpuMilliwatts: 200)],
                            timestamp: nextDay.addingTimeInterval(4), elapsed: 4),
            ResourceReading(rows: [.init(app: editor, memoryBytes: 500)],
                            timestamp: nextDay.addingTimeInterval(4), elapsed: 0)
        ])
        let previous = try await db.cpuHistory(period: dates.period(
            containing: midnight.addingTimeInterval(-1), unit: .day))
        XCTAssertEqual(previous.map(\.app), [browser])
        XCTAssertEqual(previous.first?.cpuSeconds, 0.75)
        XCTAssertEqual(previous.first?.cpuPercent, 75)
        XCTAssertNil(previous.first?.memoryBytes)
        XCTAssertEqual(try XCTUnwrap(previous.first?.cpuJoules), 0.4, accuracy: 0.0001)

        let today = try await db.cpuHistory(period: dates.period(containing: nextDay, unit: .day))
        let appToday = try XCTUnwrap(today.first { $0.app == browser })
        XCTAssertEqual(appToday.cpuSeconds, 1.75)
        XCTAssertEqual(appToday.cpuPercent, 35)
        XCTAssertNil(appToday.memoryBytes)
        XCTAssertEqual(try XCTUnwrap(appToday.cpuJoules), 1.2, accuracy: 0.0001)
        XCTAssertEqual(today.map(\.app), [browser])
    }

    @MainActor
    func testHardwareHistorySurvivesReopeningAcrossDays() async throws {
        let dates = HistoryCalendar(timeZone: .gmt)
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: path) }
        let databasePath = path.appending(path: "traffic.sqlite3").path
        let old = BatterySample(date: instant.addingTimeInterval(-BatterySample.window - 1),
                                percent: 42, powerSource: .battery, state: .discharging)
        let first = BatterySample(date: instant.addingTimeInterval(-BatterySample.window),
                                  percent: 43, powerSource: .adapter, state: .charging)
        let last = BatterySample(date: instant, percent: 80, powerSource: .adapter, state: .notCharging)
        let db = try HistoryDatabase(path: databasePath, dates: dates)
        try await db.save([], battery: [old, first], utilization: [
            .init(date: old.date, memory: 45, gpu: nil), .init(date: first.date, memory: 46, gpu: 3)
        ])
        let writer = HistoryWriter(database: db)
        writer.enqueue(last, to: \.battery)
        writer.enqueue(UtilizationSample(date: instant, memory: 52, gpu: 6), to: \.utilization)
        XCTAssertNil(writer.lastSavedBatteryDate)
        XCTAssertNil(writer.lastSavedUtilizationDate)
        await writer.flush()
        XCTAssertEqual(writer.lastSavedBatteryDate, last.date)
        XCTAssertEqual(writer.lastSavedUtilizationDate, instant)
        let reopened = try HistoryDatabase(path: databasePath, dates: dates)
        let range = DateInterval(start: old.date, end: instant.addingTimeInterval(1))
        let samples = try await reopened.batteryHistory(in: range)
        XCTAssertEqual(samples, [old, first, last])
        let beforeLatest = try await reopened.batteryHistory(in: .init(start: first.date, end: instant))
        XCTAssertEqual(beforeLatest, [first])
        let utilization = try await reopened.utilizationHistory(in: range)
        XCTAssertEqual(utilization.map(\.memory), [45, 46, 52])
        XCTAssertEqual(utilization.map(\.gpu), [nil, 3, 6])
    }

    func testRelativeHistoryRangesAdvanceWhileCustomRangeStaysFixed() throws {
        let dates = HistoryCalendar(timeZone: try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai")))
        let midnight = try XCTUnwrap(dates.calendar.date(from: DateComponents(year: 2026, month: 12, day: 1)))
        let before = midnight.addingTimeInterval(-1)
        let after = midnight.addingTimeInterval(1)
        let today = HistoryRangeSelection.preset(.today)
        let previousDay = today.range(at: before, dates: dates)
        XCTAssertEqual(previousDay.end, midnight)
        XCTAssertEqual(today.range(at: after, dates: dates).start, midnight)
        XCTAssertEqual(HistoryRangeSelection.preset(.yesterday).range(at: after, dates: dates), previousDay)

        let month = HistoryRangeSelection.preset(.month)
        XCTAssertEqual(month.range(at: before, dates: dates).end, midnight)
        XCTAssertEqual(month.range(at: after, dates: dates).start, midnight)
        let lastDay = HistoryRangeSelection.preset(.lastDay)
        XCTAssertEqual(lastDay.range(at: after, dates: dates).end,
                       lastDay.range(at: before, dates: dates).end.addingTimeInterval(HistoryCalendar.minute))
        XCTAssertEqual(HistoryRangeSelection.custom(previousDay).range(at: after, dates: dates), previousDay)
    }

    func testLiveTimelinePresetsShareCurrentMinuteWithoutChangingCalendarQueries() throws {
        let dates = HistoryCalendar(timeZone: try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai")))
        let midnight = try XCTUnwrap(dates.calendar.date(from: DateComponents(year: 2026, month: 12, day: 1)))
        let now = midnight.addingTimeInterval(9 * 3_600 + 17 * 60 + 23)
        let end = midnight.addingTimeInterval(9 * 3_600 + 18 * 60)
        let defaultRange = HistoryRangeSelection.defaultTimeline.timelineRange(at: now, dates: dates)
        XCTAssertEqual(HistoryRangeSelection.defaultTimeline, .preset(.lastDay))
        XCTAssertEqual(defaultRange.end, end)
        XCTAssertEqual(defaultRange.duration, 24 * 3_600)
        XCTAssertEqual(HistoryRangeSelection.liveTimeline(preferred: .yesterday), .defaultTimeline)

        let shortRange = HistoryRangeSelection.liveTimeline(preferred: .lastHalfHour).timelineRange(at: now, dates: dates)
        XCTAssertEqual(shortRange, HistoryCalendar.recentTimelineRange(at: now, duration: 30 * 60))
        XCTAssertEqual(shortRange.end, end)
        XCTAssertEqual(shortRange.duration, 30 * 60)
        XCTAssertEqual(defaultRange, HistoryCalendar.recentTimelineRange(at: now, duration: BatterySample.window))

        for preset in [HistoryRangeSelection.Preset.today, .month] {
            let selection = HistoryRangeSelection.liveTimeline(preferred: preset)
            XCTAssertEqual(selection, .preset(preset))
            XCTAssertEqual(selection.timelineRange(at: now, dates: dates), DateInterval(start: midnight, end: end))
            XCTAssertGreaterThan(selection.range(at: now, dates: dates).end, end)
            XCTAssertTrue(selection.includesTime)
        }
        let yesterday = HistoryRangeSelection.preset(.yesterday)
        XCTAssertEqual(yesterday.timelineRange(at: now, dates: dates), yesterday.range(at: now, dates: dates))
        let custom = HistoryRangeSelection.custom(DateInterval(start: now, duration: 2 * 3_600))
        XCTAssertEqual(custom.timelineRange(at: now.addingTimeInterval(60), dates: dates), custom.range(at: now, dates: dates))
    }

    func testBatterySamplingRecordsPowerTransitionsWithoutWaitingForTheNextMinute() {
        let current = BatterySample(date: instant, percent: 80, powerSource: .adapter, state: .notCharging)
        let unchanged = BatterySample(date: instant.addingTimeInterval(5), percent: 80,
                                      powerSource: .adapter, state: .notCharging)
        let unplugged = BatterySample(date: instant.addingTimeInterval(6), percent: 80,
                                      powerSource: .battery, state: .discharging)
        XCTAssertFalse(unchanged.shouldFollow(current))
        XCTAssertTrue(unplugged.shouldFollow(current))
    }

    func testTrendZoomKeepsThePointUnderThePointerAndEnforcesTheMinimumSpan() {
        let bounds = instant...instant.addingTimeInterval(600)
        var axis = TrendTimeAxis()
        axis.zoom(by: 2, anchor: 0.75, in: bounds, minimumSpan: 30)
        XCTAssertEqual(axis.visibleRange(in: bounds),
                       instant.addingTimeInterval(225)...instant.addingTimeInterval(525))

        axis.zoom(by: 100, anchor: 1, in: bounds, minimumSpan: 30)
        XCTAssertEqual(axis.visibleRange(in: bounds),
                       instant.addingTimeInterval(495)...instant.addingTimeInterval(525))
    }

    func testTrendPanStaysInHistoryAndResetFollowsTheLatestSamples() {
        let bounds = instant...instant.addingTimeInterval(600)
        var axis = TrendTimeAxis()
        axis.zoom(by: 2, anchor: 0.5, in: bounds, minimumSpan: 30)
        let advanced = instant.addingTimeInterval(60)...instant.addingTimeInterval(660)
        XCTAssertEqual(axis.visibleRange(in: advanced),
                       instant.addingTimeInterval(150)...instant.addingTimeInterval(450))
        axis.pan(by: -2, in: bounds)
        XCTAssertEqual(axis.visibleRange(in: bounds), instant...instant.addingTimeInterval(300))

        XCTAssertEqual(axis.visibleRange(in: advanced),
                       instant.addingTimeInterval(60)...instant.addingTimeInterval(360))
        axis.pan(by: 2, in: advanced)
        XCTAssertEqual(axis.visibleRange(in: advanced),
                       instant.addingTimeInterval(360)...instant.addingTimeInterval(660))
        axis.reset()
        XCTAssertEqual(axis.visibleRange(in: advanced), advanced)
    }

    func testTrendInspectionSelectsMinutesInTheVisibleRangeAndKeepsTheEndExclusive() {
        let start = HistoryCalendar.minuteStart(instant)
        let range = DateInterval(start: start, duration: 600)
        let zoomed = start.addingTimeInterval(130)...start.addingTimeInterval(280)
        XCTAssertEqual(HistoryCalendar.inspectionMinute(at: 0, visible: zoomed, in: range),
                       start.addingTimeInterval(120))
        XCTAssertEqual(HistoryCalendar.inspectionMinute(at: 0.5, visible: zoomed, in: range),
                       start.addingTimeInterval(180))
        XCTAssertEqual(HistoryCalendar.inspectionMinute(at: 1, visible: range.start...range.end, in: range),
                       start.addingTimeInterval(540))
        let alignedZoom = start.addingTimeInterval(120)...start.addingTimeInterval(300)
        XCTAssertEqual(HistoryCalendar.inspectionMinute(at: 1, visible: alignedZoom, in: range),
                       start.addingTimeInterval(240))
        XCTAssertEqual(HistoryCalendar.inspectionMinute(at: 1, visible: zoomed, in: range),
                       start.addingTimeInterval(240))
    }

    func testMemoryHistoryKeepsOneIndependentSnapshotPerMinute() async throws {
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let start = HistoryCalendar.minuteStart(instant)
        let first = Application.bundled("test.first", name: "First")
        let second = Application.bundled("test.second", name: "Second")
        let initial = ResourceReading(rows: [.init(app: first, memoryBytes: 2_048)],
                                      timestamp: start.addingTimeInterval(2), elapsed: 0)
        let newMinute = ResourceReading(rows: [.init(app: second, memoryBytes: 4_096)],
                                        timestamp: start.addingTimeInterval(60), elapsed: 0)
        try await db.save([], memory: [initial, newMinute])
        let replacement = ResourceReading(rows: [.init(app: second, memoryBytes: 8_192)],
                                          timestamp: start.addingTimeInterval(10), elapsed: 0)
        try await db.save([], memory: [replacement])
        let replaced = try await db.memoryHistory(at: start)
        let following = try await db.memoryHistory(at: start.addingTimeInterval(60))
        let missing = try await db.memoryHistory(at: start.addingTimeInterval(120))
        XCTAssertEqual(replaced.map(\.app), [second])
        XCTAssertEqual(replaced.map(\.memoryBytes), [8_192])
        XCTAssertEqual(following.map(\.memoryBytes), [4_096])
        XCTAssertTrue(missing.isEmpty)
        let average = try await db.memoryAverageHistory(period: .init(range: .init(start: start, duration: 180)))
        XCTAssertEqual(average.minuteRows.map(\.app), [second])
        XCTAssertEqual(average.minuteRows.map(\.memoryBytes), [6_144])
        XCTAssertTrue(average.dailyRows.isEmpty)
    }

    func testCPUHistoryIncludesRecordedIdleIntervalsWithoutInventingMissingSamples() async throws {
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let start = HistoryCalendar.minuteStart(instant)
        try await db.save([], resources: [
            .init(rows: [.init(app: browser, cpuPercent: 80)], timestamp: start.addingTimeInterval(2), elapsed: 2),
            .init(rows: [.init(app: browser, cpuPercent: 0), .init(app: editor, cpuPercent: 0)],
                  timestamp: start.addingTimeInterval(6), elapsed: 4),
            .init(rows: [.init(app: browser, memoryBytes: 500)], timestamp: start.addingTimeInterval(8), elapsed: 2),
            .init(rows: [.init(app: editor, cpuMilliwatts: 500)], timestamp: start.addingTimeInterval(62), elapsed: 2)
        ])
        let rows = try await db.cpuHistory(period: .init(range: .init(start: start, duration: 60)))
        let busy = try XCTUnwrap(rows.first { $0.app == browser })
        XCTAssertEqual(try XCTUnwrap(busy.cpuPercent), 80.0 / 3, accuracy: 0.0001)
        XCTAssertEqual(busy.cpuSeconds, 1.6)
        XCTAssertEqual(rows.first { $0.app == editor }?.cpuPercent, 0)
        let trend = try await db.cpuTrend(in: .init(start: start, duration: 120))
        XCTAssertEqual(trend.map(\.date), [start])
        XCTAssertEqual(trend.map(\.value), [1.6])
    }

    func testMemoryAveragesKeepLegacyDailyRecordsSeparateAndExcludePartialDays() async throws {
        let dates = HistoryCalendar(timeZone: .gmt)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "history.sqlite3").path
        let db = try HistoryDatabase(path: path, dates: dates)
        let day = dates.period(containing: instant, unit: .day)
        let key = dates.dayKey(day.range.start)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &connection), SQLITE_OK)
        let status = sqlite3_exec(connection, """
            INSERT INTO resource_usage VALUES ('\(key)', '\(browser.id)', 'Browser', 0, 0, 9000, 3, 0, 0);
            """, nil, nil, nil)
        sqlite3_close(connection)
        XCTAssertEqual(status, SQLITE_OK)
        let minute = day.range.start.addingTimeInterval(3600)
        try await db.save([], memory: [
            .init(rows: [.init(app: browser, memoryBytes: 1000)], timestamp: minute, elapsed: 0),
            .init(rows: [.init(app: browser, memoryBytes: 2000)], timestamp: minute.addingTimeInterval(60), elapsed: 0)
        ])
        let full = try await db.memoryAverageHistory(period: day)
        XCTAssertEqual(full.dailyRows.map(\.memoryBytes), [3000])
        XCTAssertEqual(full.minuteRows.map(\.memoryBytes), [1500])
        XCTAssertFalse(full.excludedDailyRecords)
        let partial = try await db.memoryAverageHistory(period: .init(range: .init(start: minute, duration: 120)))
        XCTAssertTrue(partial.dailyRows.isEmpty)
        XCTAssertEqual(partial.minuteRows.map(\.memoryBytes), [1500])
        XCTAssertTrue(partial.excludedDailyRecords)
    }

    func testCompletedDayRollupsPreserveWeightsAndInvalidateLateWrites() async throws {
        let dates = HistoryCalendar(timeZone: .gmt)
        let db = try HistoryDatabase(path: ":memory:", dates: dates)
        let today = dates.calendar.startOfDay(for: .now)
        let yesterday = today.addingTimeInterval(-86_400)
        let range = DateInterval(start: yesterday, end: today.addingTimeInterval(120))
        func reading(_ date: Date, cpu: Double, memory: UInt64, elapsed: TimeInterval) -> ResourceReading {
            .init(rows: [.init(app: browser, cpuPercent: cpu, memoryBytes: memory, cpuMilliwatts: 1000)],
                  timestamp: date, elapsed: elapsed)
        }
        let samples = [
            reading(yesterday.addingTimeInterval(30), cpu: 50, memory: 1024, elapsed: 10),
            reading(yesterday.addingTimeInterval(90), cpu: 100, memory: 3072, elapsed: 20),
            reading(today.addingTimeInterval(30), cpu: 20, memory: 8192, elapsed: 10)
        ]
        try await db.save([], resources: samples, memory: samples)
        let period = HistoryPeriod(range: range)
        for _ in 0..<2 {
            let cpu = try await db.cpuHistory(period: period)
            XCTAssertEqual(try XCTUnwrap(cpu.first?.cpuSeconds), 27, accuracy: 0.001)
            XCTAssertEqual(try XCTUnwrap(cpu.first?.cpuPercent), 67.5, accuracy: 0.001)
            XCTAssertEqual(cpu.first?.cpuJoules, 40)
            let memory = try await db.memoryAverageHistory(period: period)
            XCTAssertEqual(memory.minuteRows.first?.memoryBytes, 4096)
            XCTAssertEqual(memory.minuteRows.first?.memoryPeakBytes, 8192)
        }
        // Late writes to a cached day must invalidate the aggregate, including removed snapshots.
        let late = reading(yesterday.addingTimeInterval(40), cpu: 100, memory: 100, elapsed: 10)
        let replacement = ResourceReading(rows: [.init(app: editor, memoryBytes: 5000)],
                                          timestamp: late.timestamp, elapsed: 0)
        try await db.save([], resources: [late], memory: [replacement])
        let cpu = try await db.cpuHistory(period: period)
        XCTAssertEqual(try XCTUnwrap(cpu.first?.cpuSeconds), 37, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(cpu.first?.cpuPercent), 74, accuracy: 0.001)
        let memory = try await db.memoryAverageHistory(period: period)
        XCTAssertEqual(memory.minuteRows.first { $0.app == browser }?.memoryBytes, 5632)
        XCTAssertEqual(memory.minuteRows.first { $0.app == browser }?.memoryPeakBytes, 8192)
        XCTAssertEqual(memory.minuteRows.first { $0.app == editor }?.memoryBytes, 5000)
    }

    func testBatteryHistoryFitsAvailableSamplesWithMinimumFiveMinuteSpan() {
        let range = DateInterval(start: instant.addingTimeInterval(-86_400), end: instant)
        let recent = instant.addingTimeInterval(-120)
        XCTAssertEqual(TrendTimeAxis.availableRange(in: range, firstSample: recent, minimumSpan: 300).duration, 300)
        let older = instant.addingTimeInterval(-600)
        XCTAssertEqual(TrendTimeAxis.availableRange(in: range, firstSample: older, minimumSpan: 300).start, older)
        XCTAssertEqual(TrendTimeAxis.availableRange(in: range, firstSample: range.start, minimumSpan: 300), range)
        XCTAssertEqual(TrendTimeAxis.availableRange(in: range, firstSample: nil, minimumSpan: 300), range)
    }

    private func process(_ app: Application, ticks: UInt64, memory: UInt64, energy: UInt64) -> ProcessResources {
        ProcessResources(app: app, cpuTicks: ticks, memoryBytes: memory, cpuEnergyNanojoules: energy)
    }
}

final class DisplayStateTests: XCTestCase {
    @MainActor
    func testSmallWindowRendersAllFiveHistoricalChartsWithInspection() async throws {
        _ = NSApplication.shared
        let suite = "CoronagraphTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let database = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .current))
        let date = Date.now.addingTimeInterval(-60)
        try await database.save([], battery: [
            .init(date: date, percent: 75, powerSource: .battery, state: .discharging)
        ], utilization: [
            .init(date: date, memory: 45, gpu: 12, cpu: 33)
        ])
        let monitor = Monitor(defaults: defaults, database: database)
        monitor.sampledAt = .now
        for page in DashboardPage.allCases {
            monitor.page = page
            try await assertTrend(Dashboard(monitor: monitor, showStatistics: {}, showSettings: {}),
                                  size: Dashboard.size, context: "Small window: \(page)")
            try await assertTrend(Dashboard(monitor: monitor, showStatistics: {}, showSettings: {}, inlineControls: false),
                                  size: CGSize(width: 620, height: 560), context: "Resized details: \(page)")
        }
    }

    @MainActor
    func testStatisticsWindowRendersSelectableChartsForAllFiveModules() async throws {
        _ = NSApplication.shared
        let suite = "CoronagraphTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let database = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .current))
        let date = Date.now.addingTimeInterval(-30)
        let app = Application(id: "fixture", name: "Fixture")
        let reading = ResourceReading(rows: [.init(app: app, cpuPercent: 25, memoryBytes: 1_024)],
                                      timestamp: date, elapsed: 2)
        let trafficStart = HistoryCalendar.minuteStart(date).addingTimeInterval(-60)
        let trafficEnd = trafficStart.addingTimeInterval(60)
        let interval = TrafficInterval(start: trafficStart, end: trafficEnd, elapsed: 60,
            rows: [.init(app: app, bytes: .init(down: 100_000, up: 20_000),
                         direct: .init(bytes: .init(down: 100_000, up: 20_000)))])
        let physical = TrafficInterval(start: trafficStart, end: trafficEnd, elapsed: 60,
            rows: [.init(app: .all, bytes: .init(down: 160_000, up: 10_000))])
        try await database.save([(.processes, interval), (.interfaces, physical)], resources: [reading], memory: [reading], battery: [
            .init(date: date, percent: 75, powerSource: .battery, state: .discharging)
        ], utilization: [
            .init(date: date, memory: 45, gpu: 12, cpu: 33)
        ])
        let monitor = Monitor(defaults: defaults, database: database)
        for page in DashboardPage.allCases {
            monitor.statisticsPage = page
            monitor.monitorViewMode = .history
            try await assertTrend(StatisticsWindow(monitor: monitor), size: CGSize(width: 820, height: 460),
                                  context: "Statistics window: \(page)", attachmentName: "default-\(page)")
        }
    }

    @MainActor
    func testTrendPointerPreviewPinExitAndDoubleClickReset() async throws {
        _ = NSApplication.shared
        let start = HistoryCalendar.minuteStart(.now).addingTimeInterval(-600)
        let range = DateInterval(start: start, duration: 600)
        var selection = HistoryTrend.Inspection()
        let binding = Binding(get: { selection }, set: { selection = $0 })
        let chart = HistoryTrend(title: "CPU", metric: "CPU",
                                 samples: [.init(date: start, value: 20), .init(date: start.addingTimeInterval(60), value: 30)],
                                 range: range, maximumGap: 120, height: 120, inspection: binding)
        let host = NSHostingView(rootView: chart)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 420, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.display()
        defer { window.close() }
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            if let input = trendInput(in: host), input.bounds.width > 0 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let input = try XCTUnwrap(trendInput(in: host))
        func event(_ type: NSEvent.EventType, clickCount: Int = 1) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type,
                location: input.convert(CGPoint(x: input.bounds.width * 0.55, y: input.bounds.midY), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: clickCount, pressure: 0))
        }
        input.mouseMoved(with: try event(.mouseMoved))
        let expected = start.addingTimeInterval(300)
        XCTAssertEqual(selection.hover, expected)
        input.mouseDown(with: try event(.leftMouseDown))
        input.mouseUp(with: try event(.leftMouseUp))
        XCTAssertEqual(selection.pinned, expected)
        XCTAssertNil(selection.hover)
        input.mouseExited(with: try event(.mouseMoved))
        XCTAssertEqual(selection.minute, expected)
        input.mouseDown(with: try event(.leftMouseDown, clickCount: 2))
        XCTAssertNil(selection.minute)
    }

    func testTimelineViewportCanPanAndZoomBeyondTheDateFilter() {
        let start = HistoryCalendar.minuteStart(.now)
        let initial = start...start.addingTimeInterval(600)
        let limits = Date.distantPast...Date.distantFuture
        var axis = TrendTimeAxis(selection: initial)
        axis.pan(by: -1, in: limits)
        XCTAssertEqual(axis.visibleRange(in: limits), start.addingTimeInterval(-600)...start)
        axis.zoom(by: 0.5, anchor: 0.5, in: limits, minimumSpan: 300)
        XCTAssertEqual(axis.visibleRange(in: limits),
                       start.addingTimeInterval(-900)...start.addingTimeInterval(300))
        let exactMinutes = HistoryCalendar.coveringMinutes(.init(start: start.addingTimeInterval(20), duration: 300))
        XCTAssertEqual(exactMinutes, DateInterval(start: start, duration: 360))
        XCTAssertEqual(HistoryCalendar.coveringMinutes(exactMinutes), exactMinutes)
    }

    @MainActor
    func testOffscreenPrefetchPeakDoesNotCompressVisibleTraffic() async throws {
        _ = NSApplication.shared
        let start = HistoryCalendar.minuteStart(.now).addingTimeInterval(-3_600)
        let range = DateInterval(start: start, duration: 600)
        let chart = HistoryTrend(title: "Traffic", metric: "Traffic", samples: [
            .init(date: start.addingTimeInterval(-300), value: 400_000_000),
            .init(date: start.addingTimeInterval(120), value: 0),
            .init(date: start.addingTimeInterval(180), value: 100_000_000),
            .init(date: start.addingTimeInterval(240), value: 0)
        ], range: range, maximumGap: 60, height: 180, scale: .bytes,
           viewport: .constant(range))
        let extent = try await plottedBlueExtent(chart)
        XCTAssertGreaterThan(extent, 0.65, "An offscreen buffered spike must not compress a measured visible peak")
    }

    @MainActor
    func testVectorizedTrafficSeriesDoNotConnectDownloadsToUploads() async throws {
        let start = HistoryCalendar.minuteStart(.now).addingTimeInterval(-3_600)
        let range = DateInterval(start: start, duration: 600)
        let dates = (1...4).map { start.addingTimeInterval(Double($0 * 60)) }
        let chart = HistoryTrend(title: "Traffic", metric: "Traffic",
                                 samples: dates.map { .init(date: $0, value: 100_000_000) },
                                 range: range, maximumGap: 60, height: 180, scale: .bytes,
                                 secondarySamples: dates.map { .init(date: $0, value: 0) }, viewport: .constant(range))
        let extent = try await plottedBlueExtent(chart)
        XCTAssertLessThan(extent, 0.1, "Independent series must not be joined by a diagonal line")
    }

    @MainActor
    private func plottedBlueExtent(_ chart: HistoryTrend) async throws -> CGFloat {
        let host = NSHostingView(rootView: chart)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.display()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        let input = try XCTUnwrap(trendInput(in: host))
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let plot = input.convert(input.bounds, to: host)
        let pixelScale = CGFloat(image.pixelsHigh) / host.bounds.height
        let minY = host.isFlipped ? plot.minY : host.bounds.height - plot.maxY
        let rows = max(0, Int(minY * pixelScale))..<min(image.pixelsHigh, Int((minY + plot.height) * pixelScale))
        let columns = max(0, Int(plot.minX * pixelScale))..<min(image.pixelsWide, Int(plot.maxX * pixelScale))
        var blueRows: Set<Int> = []
        for y in rows {
            for x in columns {
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      color.blueComponent > color.redComponent + 0.22,
                      color.blueComponent > color.greenComponent + 0.12 else { continue }
                blueRows.insert(y)
            }
        }
        let extent = try XCTUnwrap(blueRows.max()) - (try XCTUnwrap(blueRows.min()))
        let plotHeight = input.bounds.height * CGFloat(image.pixelsHigh) / host.bounds.height
        return CGFloat(extent) / plotHeight
    }

    @MainActor
    func testTrendRunRetainsInterpolatedPointsAtBothViewportEdges() {
        let start = HistoryCalendar.minuteStart(.now)
        let samples: [HistoryTrend.Sample] = [
            .init(date: start, value: 0),
            .init(date: start.addingTimeInterval(60), value: 60),
            .init(date: start.addingTimeInterval(120), value: 120)
        ]
        let edges = HistoryTrend.clipRun(samples, to: start.addingTimeInterval(20)...start.addingTimeInterval(100))
        XCTAssertEqual(edges.map(\.date), [20, 60, 100].map { start.addingTimeInterval($0) })
        XCTAssertEqual(edges.compactMap(\.value), [20, 60, 100])
        let inside = HistoryTrend.clipRun(samples, to: start.addingTimeInterval(15)...start.addingTimeInterval(45))
        XCTAssertEqual(inside.compactMap(\.value), [15, 45])
    }

    @MainActor
    func testGapLinesConnectMissingMinutesButNotPartiallyRecordedMinutes() throws {
        let start = HistoryCalendar.minuteStart(.now)
        let samples: [HistoryTrend.Sample] = [
            .init(date: start, value: 10),
            .init(date: start.addingTimeInterval(60), value: 20),
            .init(date: start.addingTimeInterval(180), value: 40),
            .init(date: start.addingTimeInterval(240), value: 50)
        ]
        let gaps = HistoryTrend.gapLines(samples, missing: [
            .init(start: start.addingTimeInterval(30), duration: 10),
            .init(start: start.addingTimeInterval(120), duration: 60),
            .init(start: start.addingTimeInterval(300), duration: 120)
        ], maximumGap: 60, visible: start...start.addingTimeInterval(420))
        XCTAssertEqual(gaps.count, 2)
        XCTAssertEqual(gaps[0].start, start.addingTimeInterval(60))
        XCTAssertEqual(gaps[0].end, start.addingTimeInterval(180))
        XCTAssertEqual(gaps[0].startValue, 20)
        XCTAssertEqual(gaps[0].endValue, 40)
        XCTAssertEqual(gaps[1].start, start.addingTimeInterval(240))
        XCTAssertEqual(gaps[1].end, start.addingTimeInterval(420))
        let clipped = try XCTUnwrap(gaps[0].clipped(to: start.addingTimeInterval(90)...start.addingTimeInterval(150)))
        XCTAssertEqual(clipped.startValue, 25)
        XCTAssertEqual(clipped.endValue, 35)
        let absent = HistoryTrend.gapLines([], missing: [.init(start: start, duration: 120)], maximumGap: 60,
                                          visible: start...start.addingTimeInterval(120))
        XCTAssertEqual(absent.count, 1)
        XCTAssertNil(absent.first?.startValue)
        XCTAssertNil(absent.first?.endValue)
    }

    func testBufferedTimelineContainsAdjacentViewsAndOnlyQueriesNewSlices() {
        let start = Date(timeIntervalSince1970: 1_800_001_200)
        let original = DateInterval(start: start, duration: 4 * 3600)
        let buffer = TrendTimeAxis.bufferedRange(for: original)
        let adjacent = DateInterval(start: start.addingTimeInterval(60), duration: original.duration)
        XCTAssertEqual(buffer, TrendTimeAxis.bufferedRange(for: adjacent))
        let shifted = DateInterval(start: start.addingTimeInterval(46 * 60), duration: original.duration)
        XCTAssertLessThanOrEqual(buffer.start, shifted.start)
        XCTAssertGreaterThanOrEqual(buffer.end, shifted.end)
        let next = TrendTimeAxis.bufferedRange(for: shifted)
        let uncovered = TrendTimeAxis.uncoveredRanges(in: next, retaining: buffer)
        XCTAssertLessThan(uncovered.reduce(0) { $0 + $1.duration }, next.duration)
        XCTAssertTrue(uncovered.allSatisfy { $0.start >= buffer.end || $0.end <= buffer.start })
        let far = DateInterval(start: buffer.end.addingTimeInterval(60), duration: 600)
        XCTAssertEqual(TrendTimeAxis.uncoveredRanges(in: far, retaining: buffer), [far])
    }

    @MainActor
    func testTrafficValueAxisKeepsItsScaleAcrossPansAndRefitsOnZoom() {
        var axis = HistoryTrend.ValueAxis()
        axis.fit(peak: 128_836_883, scale: .bytes, span: 90_600, revision: 0)
        let initial = axis.upper
        axis.fit(peak: 128_836_883, scale: .bytes, span: 90_600, revision: 0)
        XCTAssertEqual(axis.upper, initial)
        axis.fit(peak: 1_000_000, scale: .bytes, span: 90_600, revision: 0)
        XCTAssertEqual(axis.upper, initial)
        axis.fit(peak: 290_509_006, scale: .bytes, span: 90_600, revision: 0)
        XCTAssertGreaterThan(axis.upper, initial)
        let expanded = axis.upper
        axis.fit(peak: 128_836_883, scale: .bytes, span: 90_600, revision: 0)
        XCTAssertEqual(axis.upper, expanded)
        axis.fit(peak: 1_000_000, scale: .bytes, span: 4_800, revision: 0)
        XCTAssertEqual(axis.upper, 1_000_000)
        axis.fit(peak: 500_000, scale: .bytes, span: 4_800, revision: 1)
        XCTAssertEqual(axis.upper, 500_000)
    }

    @MainActor
    func testTrendDownsamplingKeepsTheSameExtremaInOverlappingTimeBuckets() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let samples = (0..<60).map { index in
            HistoryTrend.Sample(date: start.addingTimeInterval(Double(index * 60)), value: Double((index * 31) % 71))
        }
        let first = HistoryTrend.stableExtrema(Array(samples[0..<45]), width: 300)
        let second = HistoryTrend.stableExtrema(Array(samples[7..<60]), width: 300)
        let overlap = start.addingTimeInterval(600)..<start.addingTimeInterval(2_700)
        XCTAssertEqual(first.filter { overlap.contains($0.date) }.map(\.date),
                       second.filter { overlap.contains($0.date) }.map(\.date))
        XCTAssertEqual(first.filter { overlap.contains($0.date) }.compactMap(\.value),
                       second.filter { overlap.contains($0.date) }.compactMap(\.value))
    }

    func testTwoClicksSelectInclusiveMinutesAndThirdClickStartsOver() {
        let start = HistoryCalendar.minuteStart(.now)
        let later = start.addingTimeInterval(180)
        var inspection = HistoryTrend.Inspection()
        inspection.select(later, allowsRange: true)
        XCTAssertEqual(inspection.selectedRange, DateInterval(start: later, duration: 60))
        inspection.select(start, allowsRange: true)
        XCTAssertEqual(inspection.selectedRange, DateInterval(start: start, duration: 240))
        inspection.select(later, allowsRange: true)
        XCTAssertEqual(inspection.selectedRange, DateInterval(start: later, duration: 60))
        XCTAssertNil(HistoryTrend.Inspection().selectedRange)
    }

    @MainActor
    func testAICostTrendPinchPanSelectionAndReset() async throws {
        final class Pinch: NSEvent {
            var anchor = CGPoint.zero
            override var locationInWindow: CGPoint { anchor }
            override var phase: NSEvent.Phase { .began }
            override var magnification: CGFloat { 6 }
        }
        let start = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 1)))
        let end = start.addingTimeInterval(7 * 86_400)
        let records = (0..<(168 * 12)).compactMap { slot -> AIUsageAnalytics.Record? in
            if slot == 84 * 12 + 1 { return nil }
            return .init(id: "\(slot)", at: start.addingTimeInterval(Double(slot) * 300),
                         agent: "Pi", provider: "OpenAI", sessionID: "fixture", counts: .init(input: 10),
                         sourceEstimatedUSD: Double(1 + slot % 11) / 100)
        }
        let report = AIUsageAnalytics.makeReport(records, days: 7, now: end.addingTimeInterval(-1))
        var selected: DateInterval?
        let chart = AICostTrend(report: report, bounds: start...end, currency: .usd, rates: .staticFallback,
                                selection: Binding(get: { selected }, set: { selected = $0 }))
        let host = NSHostingView(rootView: ScrollView {
            chart.padding(12)
            Color.clear.frame(height: 400)
        }.background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 232),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        window.display()
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let input = try XCTUnwrap(trendInput(in: host) as? TrendInput.InputView)
        func event(_ type: NSEvent.EventType, clicks: Int = 1, offset: CGFloat = 0,
                   modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            let point = CGPoint(x: input.bounds.width * 0.52 + offset, y: input.bounds.midY)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: input.convert(point, to: nil),
                modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: clicks, pressure: 0))
        }
        func click(offset: CGFloat = 0) throws {
            window.sendEvent(try event(.leftMouseDown, offset: offset))
            window.sendEvent(try event(.leftMouseUp, offset: offset))
            host.layoutSubtreeIfNeeded()
        }
        func render(_ name: String) throws {
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            let image = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        try render("Daily")
        XCTAssertTrue(host.hitTest(host.convert(try event(.leftMouseDown).locationInWindow, from: nil)) === input)
        try click()
        let day = DateInterval(start: start.addingTimeInterval(3 * 86_400), duration: 86_400)
        XCTAssertEqual(selected, day)
        try click(offset: -input.bounds.width * 2 / 7)
        let days = DateInterval(start: day.start.addingTimeInterval(-2 * 86_400), end: day.end)
        XCTAssertEqual(selected, days, "Clicking an earlier point must include both endpoint days.")
        input.mouseMoved(with: try event(.mouseMoved, offset: input.bounds.width / 7))
        try render("SelectedDays")
        window.sendEvent(try event(.leftMouseDown))
        window.sendEvent(try event(.leftMouseDragged, offset: 1))
        window.sendEvent(try event(.leftMouseUp, offset: 1))
        XCTAssertEqual(selected, day, "A one-point movement during a click should still pin a point.")
        let pinch = Pinch()
        pinch.anchor = input.convert(CGPoint(x: input.bounds.midX, y: input.bounds.midY), to: nil)
        input.magnify(with: pinch)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(input.canPan)
        XCTAssertEqual(selected, day)
        try click()
        let hour = DateInterval(start: day.start.addingTimeInterval(12 * 3600), duration: 3600)
        XCTAssertEqual(selected, hour)
        let pan = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                        wheel1: 0, wheel2: -Int32(input.bounds.width / 4), wheel3: 0))
        input.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: pan)))
        XCTAssertEqual(selected, hour)
        try click()
        let hours = DateInterval(start: hour.start, duration: 7 * 3600)
        XCTAssertEqual(selected, hours)
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(CGSize(width: 440, height: 232))
        host.layoutSubtreeIfNeeded()
        input.mouseMoved(with: try event(.mouseMoved, offset: -80))
        try render("Hourly")
        XCTAssertEqual(selected, hours)
        // Recenter before zooming further: the wheel event above has integer pixel deltas.
        window.sendEvent(try event(.leftMouseDown, clicks: 2))
        window.sendEvent(try event(.leftMouseUp, clicks: 2))
        host.layoutSubtreeIfNeeded()
        pinch.anchor = input.convert(CGPoint(x: input.bounds.midX, y: input.bounds.midY), to: nil)
        input.magnify(with: pinch)
        host.layoutSubtreeIfNeeded()
        for (duration, title) in [(900.0, "QuarterHourly"), (300.0, "FiveMinute")] {
            pinch.anchor = input.convert(CGPoint(x: input.bounds.midX, y: input.bounds.midY), to: nil)
            input.magnify(with: pinch)
            host.layoutSubtreeIfNeeded()
            try click()
            let interval = try XCTUnwrap(selected)
            XCTAssertEqual(interval.duration, duration)
            XCTAssertEqual(interval.start, hour.start)
            XCTAssertEqual(report.costBucket(for: interval)?.totals.tokens, duration == 900 ? 20 : 10)
            input.mouseMoved(with: try event(.mouseMoved, offset: -90))
            try render(title)
        }
        try click(offset: input.bounds.width / 3)
        let pinned = DateInterval(start: hour.start, duration: 900)
        XCTAssertEqual(selected, pinned, "The missing middle interval should remain inside the selection.")
        let totals = report.estimate(from: pinned.start, to: pinned.end)
        XCTAssertEqual(totals.recordCount, 2)
        XCTAssertEqual(totals.tokens, 20)
        XCTAssertEqual(report.modelBreakdown(in: pinned).first?.totals.tokens, 20)
        try render("SelectedMinutes")
        let third = input.bounds.width / 3
        window.sendEvent(try event(.leftMouseDown, offset: third, modifiers: .shift))
        window.sendEvent(try event(.leftMouseDragged, offset: -third, modifiers: .shift))
        window.sendEvent(try event(.leftMouseUp, offset: -third, modifiers: .shift))
        XCTAssertEqual(selected, DateInterval(start: hour.start.addingTimeInterval(-600), end: pinned.end))
        let dragged = selected
        window.sendEvent(try event(.leftMouseDown))
        window.sendEvent(try event(.leftMouseDragged, offset: 40))
        window.sendEvent(try event(.leftMouseUp, offset: 40))
        XCTAssertEqual(selected, dragged)
        window.sendEvent(try event(.leftMouseDown, clicks: 2))
        window.sendEvent(try event(.leftMouseUp, clicks: 2))
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(input.canPan)
        XCTAssertEqual(selected, dragged)
        try click()
        XCTAssertEqual(selected, day)
        window.sendEvent(try event(.leftMouseDown))
        window.sendEvent(try event(.leftMouseDragged, offset: -input.bounds.width * 2 / 7))
        window.sendEvent(try event(.leftMouseUp, offset: -input.bounds.width * 2 / 7))
        XCTAssertEqual(selected, days)
        let page = try XCTUnwrap(input.enclosingScrollView)
        let offset = page.contentView.bounds.minY
        let scrolled = XCTNSNotificationExpectation(name: NSView.boundsDidChangeNotification, object: page.contentView)
        let scroll = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                           wheel1: -60, wheel2: 0, wheel3: 0))
        input.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: scroll)))
        let result = await XCTWaiter.fulfillment(of: [scrolled], timeout: 2)
        XCTAssertEqual(result, .completed)
        XCTAssertGreaterThan(page.contentView.bounds.minY, offset)
        XCTAssertFalse(input.canPan)
    }

    @MainActor
    func testStatisticsChartClicksAndDragUpdateSelectionAndViewport() async throws {
        _ = NSApplication.shared
        let start = HistoryCalendar.minuteStart(.now).addingTimeInterval(-600)
        let initial = DateInterval(start: start, duration: 600)
        var range = initial
        var selection = HistoryTrend.Inspection()
        let chart = HistoryTrend(title: "CPU", metric: "CPU", samples: [], range: initial,
                                 maximumGap: 120, height: 120,
                                 inspection: Binding(get: { selection }, set: { selection = $0 }),
                                 viewport: Binding(get: { range }, set: { range = $0 }))
        let host = NSHostingView(rootView: chart)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 420, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.display()
        defer { window.close() }
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            if let input = trendInput(in: host), input.bounds.width > 0 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let input = try XCTUnwrap(trendInput(in: host))
        func event(_ type: NSEvent.EventType, fraction: CGFloat, clicks: Int = 1) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type,
                location: input.convert(CGPoint(x: input.bounds.width * fraction, y: input.bounds.midY), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: clicks, pressure: 0))
        }
        input.mouseMoved(with: try event(.mouseMoved, fraction: 0.25))
        XCTAssertNil(selection.minute)
        input.mouseDown(with: try event(.leftMouseDown, fraction: 0.25))
        input.mouseUp(with: try event(.leftMouseUp, fraction: 0.25))
        let selectedMinute = DateInterval(start: start.addingTimeInterval(120), duration: 60)
        XCTAssertEqual(selection.selectedRange, selectedMinute)
        func zoom(_ ticks: Int32) throws {
            let mouse = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line,
                                             wheelCount: 1, wheel1: ticks, wheel2: 0, wheel3: 0))
            input.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: mouse)))
        }
        try zoom(3)
        XCTAssertLessThan(range.duration, initial.duration)
        XCTAssertEqual(selection.selectedRange, selectedMinute)
        try zoom(-3)
        XCTAssertEqual(range.duration, initial.duration, accuracy: 0.01)
        XCTAssertEqual(selection.selectedRange, selectedMinute)
        input.mouseDown(with: try event(.leftMouseDown, fraction: 0.65, clicks: 2))
        input.mouseUp(with: try event(.leftMouseUp, fraction: 0.65, clicks: 2))
        let selectedInterval = DateInterval(start: start.addingTimeInterval(120), duration: 300)
        XCTAssertEqual(selection.selectedRange, selectedInterval)
        input.mouseDown(with: try event(.leftMouseDown, fraction: 0.25))
        input.mouseDragged(with: try event(.leftMouseDragged, fraction: 0.75))
        input.mouseUp(with: try event(.leftMouseUp, fraction: 0.75))
        XCTAssertEqual(range.start.timeIntervalSince(start), -300, accuracy: 0.01)
        XCTAssertEqual(range.duration, initial.duration, accuracy: 0.01)
        XCTAssertEqual(selection.selectedRange, selectedInterval)
        try zoom(3)
        XCTAssertLessThan(range.duration, initial.duration)
        XCTAssertEqual(selection.selectedRange, selectedInterval)
    }

    @MainActor
    func testStatisticsWindowTrafficSelectionAndNavigationKeepTheChartMounted() async throws {
        _ = NSApplication.shared
        let suite = "CoronagraphTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let database = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .current))
        let start = HistoryCalendar.minuteStart(.now).addingTimeInterval(-1800)
        let initial = DateInterval(start: start, duration: 600)
        let fixtures: [(Double, UInt64, String)] = [
            (-2, 900_000, "Earlier App"), (2, 100_000, "First App"), (3, 150_000, "Adjacent App"),
            (4, 200_000, "Second App"), (7, 400_000, "Third App")
        ]
        let traffic = fixtures.flatMap { minute, bytes, name -> [(TrafficSource, TrafficInterval)] in
            let date = start.addingTimeInterval(minute * 60)
            return [
                (.processes, .init(start: date, end: date.addingTimeInterval(60), elapsed: 60,
                    rows: [.init(app: .init(id: name, name: name), bytes: .init(down: bytes, up: 0))])),
                (.interfaces, .init(start: date, end: date.addingTimeInterval(30), elapsed: 30,
                    rows: [.init(app: .all, bytes: .init(down: bytes, up: 0))]))
            ]
        }
        let core = Application(id: "process:verge-mihomo", name: "verge-mihomo")
        let first = Application(id: "First App", name: "First App")
        let proxyDate = start.addingTimeInterval(120)
        let proxySamples: [(TrafficSource, TrafficInterval)] = [
            (.processes, .init(start: proxyDate, end: proxyDate.addingTimeInterval(60), elapsed: 60,
                              rows: [.init(app: core, bytes: .init(down: 900_000))])),
            (.mihomo, .init(start: proxyDate, end: proxyDate.addingTimeInterval(60), elapsed: 60,
                            rows: [.init(app: first, bytes: .init(down: 100_000),
                                         destinations: [.init(endpoint: "example.com", bytes: .init(down: 100_000))])]))
        ]
        let service = Application(id: "executable:service", name: "nsurlsessiond")
        let serviceDate = start.addingTimeInterval(240)
        let serviceSamples: [(TrafficSource, TrafficInterval)] = [
            (.processes, .init(start: serviceDate, end: serviceDate.addingTimeInterval(60), elapsed: 60,
                rows: [.init(app: service, bytes: .init(down: 350_000, up: 5_000), destinations: [
                    .init(endpoint: "updates.cdn-apple.com", bytes: .init(down: 300_000, up: 2_000)),
                    .init(endpoint: "example.net", bytes: .init(down: 40_000, up: 2_000))
                ])])),
            (.interfaces, .init(start: serviceDate, end: serviceDate.addingTimeInterval(30), elapsed: 30,
                rows: [.init(app: .all, bytes: .init(down: 350_000, up: 5_000))]))
        ]
        try await database.save(traffic + proxySamples + serviceSamples)
        let monitor = Monitor(defaults: defaults, database: database)
        monitor.statisticsPage = .traffic
        monitor.defaultStatisticsRange = .yesterday
        monitor.monitorViewMode = .history
        let controller = NSHostingController(rootView: StatisticsWindow(monitor: monitor, selection: .custom(initial)))
        let host = controller.view
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(CGSize(width: 960, height: 640))
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        // AppKit dispatches button clicks only to an ordered window.
        window.alphaValue = 0
        window.orderBack(nil)
        window.display()
        defer { window.close() }
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            if let input = trendInput(in: host), input.bounds.width > 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let input = try XCTUnwrap(trendInput(in: host))
        func saveImage(_ name: String, dark: Bool = false, view: NSView? = nil) throws {
            let captureView = view ?? host
            captureView.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(captureView.bitmapImageRepForCachingDisplay(in: captureView.bounds))
            captureView.cacheDisplay(in: captureView.bounds, to: bitmap)
            let raw = try XCTUnwrap(bitmap.cgImage)
            let canvas = try XCTUnwrap(CGContext(data: nil, width: raw.width, height: raw.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let rect = CGRect(x: 0, y: 0, width: raw.width, height: raw.height)
            canvas.setFillColor(CGColor(gray: dark ? 0.12 : 0.96, alpha: 1))
            canvas.fill(rect)
            canvas.draw(raw, in: rect)
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(canvas.makeImage()))
            let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        func event(_ type: NSEvent.EventType, fraction: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type,
                location: input.convert(CGPoint(x: input.bounds.width * fraction, y: input.bounds.midY), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 0))
        }
        func click(_ fraction: CGFloat) async throws {
            input.mouseDown(with: try event(.leftMouseDown, fraction: fraction))
            input.mouseUp(with: try event(.leftMouseUp, fraction: fraction))
            try await Task.sleep(for: .milliseconds(250))
        }
        func drag(from: CGFloat, to: CGFloat) async throws {
            input.mouseDown(with: try event(.leftMouseDown, fraction: from))
            input.mouseDragged(with: try event(.leftMouseDragged, fraction: to))
            input.mouseUp(with: try event(.leftMouseUp, fraction: to))
            try await Task.sleep(for: .milliseconds(350))
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(trendInput(in: host) === input, "Range navigation must not replace the gesture input view")
        }

        try await Task.sleep(for: .milliseconds(200))
        try saveImage("01-full-range")
        input.mouseMoved(with: try event(.mouseMoved, fraction: 0.55))
        try await Task.sleep(for: .milliseconds(80))
        try saveImage("10-missing-hover")
        input.mouseExited(with: try event(.mouseMoved, fraction: 0.55))
        try await click(0.25)
        try saveImage("02-selected-minute")
        try await drag(from: 0.05, to: 0.95)
        try saveImage("03-minute-offscreen")
        try await drag(from: 0.95, to: 0.05)
        try await click(0.45)
        try saveImage("04-selected-interval")

        try await drag(from: 0.25, to: 0.75)
        try saveImage("05-panned-interval")
        try await drag(from: 0.10, to: 0.90)
        try saveImage("06-interval-offscreen")
        try await drag(from: 0.90, to: 0.10)
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line,
                                          wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0))
        input.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
        try await Task.sleep(for: .milliseconds(350))
        try saveImage("07-zoomed-interval")

        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(CGSize(width: 820, height: 460))
        try await Task.sleep(for: .milliseconds(150))
        try saveImage("08-dark-minimum", dark: true)

        func rendered(_ rect: NSRect) throws -> Data {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
            host.cacheDisplay(in: rect, to: bitmap)
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        func pressTopButton(_ inset: CGFloat) async throws {
            let position = NSPoint(x: host.bounds.width - inset, y: host.safeAreaInsets.top + 20)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: host.convert(position, to: nil),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        let dateLabel = NSRect(x: 200, y: 0, width: 320, height: 40)
        let totals = NSRect(x: 200, y: 70, width: 260, height: 60)
        let browsedDate = try rendered(dateLabel)
        let selectedTotals = try rendered(totals)
        try await pressTopButton(140)
        XCTAssertEqual(try rendered(dateLabel), browsedDate)
        XCTAssertNotEqual(try rendered(totals), selectedTotals)
        try saveImage("11-cleared", dark: true)
        try await click(0.25)
        let minuteTotals = try rendered(totals)
        try await pressTopButton(55)
        XCTAssertNotEqual(try rendered(dateLabel), browsedDate)
        XCTAssertNotEqual(try rendered(totals), minuteTotals)
        try saveImage("12-jumped", dark: true)
        let liveTotals = try rendered(totals)
        try await click(0.25)
        XCTAssertNotEqual(try rendered(totals), liveTotals)
        try await pressTopButton(140)
        XCTAssertEqual(try rendered(totals), liveTotals)

        monitor.page = .traffic
        monitor.readings[.interfaces] = .init(state: .live, rows: [.init(app: .all, bytes: .init(down: 1_200_000))])
        monitor.readings[.processes] = .init(state: .live, rows: [
            .init(app: first, bytes: .init(down: 100_000)),
            .init(app: core, bytes: .init(down: 900_000)),
            .init(app: .init(id: "Direct App", name: "Direct App"), bytes: .init(down: 60_000))
        ])
        monitor.readings[.mihomo] = .init(state: .live, rows: [
            .init(app: first, bytes: .init(down: 80_000)),
            .init(app: .init(id: "Proxy App", name: "Proxy App"), bytes: .init(down: 50_000))
        ])
        let small = NSHostingView(rootView: Dashboard(monitor: monitor, showStatistics: {}, showSettings: {}))
        let smallWindow = NSWindow(contentRect: CGRect(origin: .zero, size: Dashboard.size),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        smallWindow.isReleasedWhenClosed = false
        smallWindow.appearance = NSAppearance(named: .aqua)
        smallWindow.contentView = small
        smallWindow.display()
        defer { smallWindow.close() }
        try await Task.sleep(for: .milliseconds(350))
        try saveImage("09-small-traffic", view: small)
    }

    @MainActor
    private func assertTrend<V: View>(_ view: V, size: CGSize, context: String, attachmentName: String? = nil) async throws {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if attachmentName != nil { window.appearance = NSAppearance(named: .darkAqua) }
        window.contentView = host
        window.display()
        defer { window.close() }
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            if let input = trendInput(in: host), input.bounds.width > 0,
               input.trackingAreas.contains(where: { $0.options.contains(.mouseMoved) }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let input = try XCTUnwrap(trendInput(in: host), "Chart missing: \(context)")
        XCTAssertGreaterThan(input.bounds.height, 0)
        XCTAssertTrue(input.trackingAreas.contains { $0.options.contains(.mouseMoved) },
                      "Chart must support inspection: \(context)")
        if let attachmentName {
            try await Task.sleep(for: .milliseconds(200))
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let raw = try XCTUnwrap(bitmap.cgImage)
            let canvas = try XCTUnwrap(CGContext(data: nil, width: raw.width, height: raw.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let rect = CGRect(x: 0, y: 0, width: raw.width, height: raw.height)
            canvas.setFillColor(CGColor(gray: 0.12, alpha: 1))
            canvas.fill(rect)
            canvas.draw(raw, in: rect)
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(canvas.makeImage()))
            let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = attachmentName
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @MainActor
    private func trendInput(in view: NSView) -> NSView? {
        if view.identifier?.rawValue == "Coronagraph.HistoryTrend.Input" { return view }
        return view.subviews.lazy.compactMap { self.trendInput(in: $0) }.first
    }

    func testMetricOrderPreservesValidChoicesAndAddsMissingMetrics() {
        XCTAssertEqual(DisplayMetric.restoredOrder(["memory", "missing", "battery", "memory"]),
                       [.memory, .battery, .download, .upload, .cpu, .ai])
        XCTAssertEqual(DisplayMetric.restoredOrder([]), DisplayMetric.allCases)
    }

    func testMetricReorderingPreservesTheOrderOfOtherRows() {
        let original = DisplayMetric.allCases
        let down = DisplayMetric.reordered(original, moving: .download, to: 3)
        XCTAssertEqual(down, [.upload, .cpu, .memory, .download, .battery, .ai])
        XCTAssertEqual(DisplayMetric.reordered(down, moving: .download, to: 0), original)
        XCTAssertEqual(DisplayMetric.reordered(original, moving: .battery, to: -1), original)
    }

    func testChargingUsesEstimatedTimeToFullAndLightningIcon() {
        let battery = Battery(percent: 57, powerSource: .adapter, isCharging: true, isFull: false,
                              minutesToFull: 42, minutesToEmpty: 120)
        XCTAssertEqual(battery.state, .charging)
        XCTAssertEqual(battery.summaryStatusTitle, L10n.text("正在充电"))
        XCTAssertEqual(battery.estimatedMinutes, 42)
        XCTAssertEqual(battery.symbol, "battery.100percent.bolt")
    }

    func testAdapterPowerDoesNotTurnZeroMinutesIntoAChargeEstimate() {
        let battery = Battery(percent: 80, powerSource: .adapter, isCharging: false, isFull: false,
                              minutesToFull: 0, minutesToEmpty: 0)
        XCTAssertEqual(battery.state, .notCharging)
        XCTAssertEqual(battery.powerSource, .adapter)
        XCTAssertEqual(battery.summaryStatusTitle, L10n.text("电源适配器"))
        XCTAssertNil(battery.estimatedMinutes)
        XCTAssertEqual(battery.symbol, "bolt.circle")
    }

    func testUnavailableTimeAndFullChargeStates() {
        let battery = Battery(percent: 100, powerSource: .battery, isCharging: false, isFull: true,
                              minutesToFull: 0, minutesToEmpty: -1)
        XCTAssertEqual(battery.state, .discharging)
        XCTAssertEqual(battery.summaryStatusTitle, L10n.text("电池供电"))
        XCTAssertNil(battery.estimatedMinutes)
        let charged = Battery(percent: 100, powerSource: .adapter, isCharging: false, isFull: true,
                              minutesToFull: 0, minutesToEmpty: 0)
        XCTAssertEqual(charged.state, .charged)
        XCTAssertEqual(charged.summaryStatusTitle, L10n.text("电源适配器"))
    }

    func testBatterySummaryUsesKnownSourceEvenWhenChargeStateIsUnknown() {
        let adapter = Battery(percent: 80, powerSource: .adapter, isCharging: nil, isFull: false,
                              minutesToFull: nil, minutesToEmpty: nil)
        XCTAssertEqual(adapter.state, .unknown)
        XCTAssertEqual(adapter.summaryStatusTitle, L10n.text("电源适配器"))
        let unknown = Battery(percent: 80, powerSource: .unknown, isCharging: nil, isFull: false,
                              minutesToFull: nil, minutesToEmpty: nil)
        XCTAssertEqual(unknown.summaryStatusTitle, L10n.text("未知"))
    }
}
