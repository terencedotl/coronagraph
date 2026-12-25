import Foundation
import AppKit
import SwiftUI
import SQLite3
import Synchronization
import Vision
import XCTest

final class UtilityPanelTests: XCTestCase {
    func testAppTranslationsPreserveKeysAndFormatArguments() throws {
        let shared = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Shared")
        func strings(_ language: String) throws -> [String: String] {
            let data = try Data(contentsOf: shared.appendingPathComponent("\(language).lproj/Localizable.strings"))
            let values = try PropertyListSerialization.propertyList(from: data, format: nil)
            return try XCTUnwrap(values as? [String: String])
        }
        let source = try strings("en")
        let languages = AppLanguage.allCases.filter { $0 != .system }.map(\.rawValue)
        XCTAssertEqual(Set(languages), Set(["en", "zh-Hans", "zh-Hant", "ja", "es"]))
        for language in languages {
            let localized = try strings(language)
            XCTAssertNotNil(localized["语言"])
            XCTAssertNotNil(localized["跟随系统"])
            XCTAssertEqual(Set(source.keys), Set(localized.keys), language)
            for (key, value) in localized {
                let format = /%(?:@|lld|d|%)/
                XCTAssertFalse(value.isEmpty)
                XCTAssertEqual(value.matches(of: format).map(\.output),
                               source[key]?.matches(of: format).map(\.output), "\(language) · \(key)")
            }
        }
    }

    func testCompactionPreservesUserRows() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("utility-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("test.sqlite3")
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &raw), SQLITE_OK)
        guard let raw else { return XCTFail() }
        defer { sqlite3_close(raw) }
        XCTAssertEqual(sqlite3_exec(raw, "CREATE TABLE fixture(value TEXT); INSERT INTO fixture VALUES('keep'); CREATE TABLE scratch(x); INSERT INTO scratch VALUES(zeroblob(2097152)); DROP TABLE scratch;", nil, nil, nil), SQLITE_OK)
        let db = try HistoryDatabase(path: file.path, dates: HistoryCalendar(timeZone: .gmt))
        let before = try await db.storageSpace()
        XCTAssertGreaterThan(before.reclaimableBytes, 0)
        let released = try await db.reclaimUnusedPages()
        XCTAssertGreaterThan(released, 0)
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(raw,"SELECT value FROM fixture",-1,&stmt,nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_step(stmt),SQLITE_ROW)
        XCTAssertEqual(String(cString: sqlite3_column_text(stmt,0)),"keep")
    }
    func testStorageInventoryFindsOnlyRegularUpgradeBackups() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("storage-inventory-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbName = "history.sqlite3"
        let active = dir.appendingPathComponent(dbName)
        let wal = dir.appendingPathComponent(dbName + "-wal")
        let backup = dir.appendingPathComponent(dbName + ".resource-upgrade-AAA.sqlite3")
        let wrongSuffix = dir.appendingPathComponent(dbName + ".resource-upgrade-BBB.sqlite3-wal")
        let unrelated = dir.appendingPathComponent("other.sqlite3")
        let link = dir.appendingPathComponent(dbName + ".resource-upgrade-LINK.sqlite3")
        for url in [active, wal, backup, wrongSuffix, unrelated] {
            try Data(repeating: 1, count: 8192).write(to: url)
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: backup)
        let found = StorageInventory.upgradeBackups(in: dir, databaseName: dbName)
        XCTAssertEqual(found.map(\.url.lastPathComponent), [backup.lastPathComponent])
        XCTAssertEqual(found.first?.allocatedBytes, 8192)
        XCTAssertFalse(found.first?.isPartial ?? true)
        XCTAssertEqual(StorageInventory.upgradeBackups(in: dir, databaseName: "missing.sqlite3"), [])
    }

    @MainActor func testUtilityPanelsFitRegularAndCompactEntryPoints() throws {
        let suite = "UtilityPanelTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let monitor = Monitor(defaults: defaults, database: db)
        for compact in [true,false] {
            let hosting = NSHostingView(rootView: AIAllowancePanel(compact: compact, monitor: monitor).defaultAppStorage(defaults).frame(width: compact ? 420 : 700))
            XCTAssertGreaterThan(hosting.fittingSize.height, 30)
        }
        let storage = NSHostingView(rootView: StorageSpacePanel(database: nil).frame(width: 620))
        XCTAssertGreaterThan(storage.fittingSize.height, 30)
    }
    @MainActor func testUserFacingEntriesRenderSnapshotAndStorage() async throws {
        let suite = "UtilityPanelTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }
        let reset = Date.now.addingTimeInterval(3_600)
        let expiry = Date.now.addingTimeInterval(4 * 86_400)
        let quota = AIUsageSnapshot(providers: [
            .init(id: "codex", name: "Codex", observed: .now,
                  windows: [.init(id: "week", label: "7d", minutes: 10_080, remaining: 83, resets: reset)],
                  cards: 2, cardExpiry: expiry, hasError: false),
            .init(id: "antigravity:gemini", name: "GeminiFixture", observed: .now, windows: [
                .init(id: "5h", label: "5h", minutes: 300, remaining: 39, resets: reset),
                .init(id: "week", label: "7d", minutes: 10_080, remaining: 66, resets: reset)
            ], cards: nil, cardExpiry: nil, hasError: false)
        ])
        let report = AIAgentDiscovery.Report(findings: [
            .init(agent: .codex, presence: .installed, quota: .ready, session: .ready),
            .init(agent: .antigravity, presence: .installed, quota: .ready, session: .notSupported),
            .init(agent: .pi, presence: .localRecords, quota: .notSupported, session: .waitingForData)
        ], snapshot: quota, sessions: [], refreshedAt: .now)
        let now = Date.now
        let day = Calendar.current.startOfDay(for: now)
        let tally = AIUsageAnalytics.Counts(input: 90, cached: 900, write: 0, output: 10, reasoning: 3)
        var rows: [AIUsageAnalytics.Record] = []
        for i in 0..<5_000 {
            let timestamp = day.addingTimeInterval(-Double(i % 5) * 86_400)
            let session = "fixture-session-\(i % 60)"
            let tier = i % 3 == 0 ? "fast" : "standard"
            let estimate: Double? = i % 2 == 0 ? 0.01 : nil
            rows.append(.init(id: "req-\(i)", at: timestamp, agent: "Codex", provider: "openai-codex",
                              model: "ModelFixtureOne", project: "ExampleProject", projectID: "test-project",
                              sessionID: session, tier: tier, counts: tally, sourceEstimatedUSD: estimate))
        }
        let report30d = AIUsageAnalytics.makeReport(rows, now: now, partial: true)
        XCTAssertEqual(report30d.summary.tokens, 5_000_000)
        XCTAssertEqual(report30d.summary.pricedRecords, 2_500)
        let db = try HistoryDatabase(path: dir.appendingPathComponent("QAStorage987.sqlite3").path, dates: HistoryCalendar(timeZone: .gmt))
        let monitor = Monitor(defaults: defaults, database: db)
        monitor.updateAIQuotaReport(report)
        monitor.utilitiesPage = .ai
        monitor.mainWindowVisible = true
        monitor.monitorPopoverVisible = true

        func check<V: View>(_ view: V, size: CGSize, name: String, marker: String) async throws {
            let controller = NSHostingController(rootView: view.defaultAppStorage(defaults)
                .environment(\.loadAIAnalytics, { _, _ in report30d })
                .environment(\.loadFXRates, { _, _, _ in .initialFallback })
                .background(Color(nsColor: .windowBackgroundColor)))
            let host = controller.view
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable, .resizable]
            window.setContentSize(size)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            window.alphaValue = 0
            window.orderBack(nil)
            window.display()
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(700))
            let observed = try capture(host, name: name, recognitionLanguages: ["zh-Hans", "en-US"])
            let normalized = observed.filter { !$0.isWhitespace }.lowercased()
            XCTAssertTrue(normalized.contains(marker.lowercased()), "Missing fixture in " + name + ": " + observed)
            if name == "AI-Popover" {
                // Both detected subscription tools must appear in one compact popover; Pi must be omitted.
                // Vision occasionally reads Codex's leading C as o next to the official OpenAI glyph.
                let providerText = normalized.replacingOccurrences(of: "coaex", with: "codex")
                XCTAssertTrue(providerText.contains("codex") && normalized.contains("geminifixture"), observed)
                XCTAssertEqual(report.providers(for: .codex).flatMap(\.windows).compactMap(\.minutes), [10_080])
                XCTAssertEqual(report.providers(for: AIAgentDiscovery.Agent.antigravity).flatMap(\.windows).compactMap(\.remaining), [39, 66])
                XCTAssertFalse(normalized.contains("modelfixtureone"), observed)
                XCTAssertFalse(normalized.contains("仅本机用量统计"), observed)
                XCTAssertFalse(normalized.contains("localusageonly"), observed)
                XCTAssertNil(observed.range(of: #"\bpi\b"#, options: [.regularExpression, .caseInsensitive]), observed)
            } else if name == "AI-Unified-Main" {
                // Single unified view shows compact K/M/B tokens, cost, quotas, and expanded source model together.
                XCTAssertTrue(normalized.contains("5m"), observed)
                XCTAssertTrue(normalized.contains("25.00") || normalized.contains("25,00"), observed)
                XCTAssertTrue(normalized.contains("83%"), observed)
                XCTAssertTrue(normalized.contains("39%"), observed)
                XCTAssertTrue(normalized.contains("17%"), observed)
                XCTAssertTrue(normalized.contains("61%"), observed)
                XCTAssertFalse(normalized.contains("估算usd"), observed)
                XCTAssertFalse(normalized.contains("用量与费用"), observed)
                XCTAssertFalse(normalized.contains("额度与来源"), observed)
                func chartInput(in node: NSView) -> TrendInput.InputView? {
                    if let input = node as? TrendInput.InputView { return input }
                    return node.subviews.lazy.compactMap { chartInput(in: $0) }.first
                }
                let input = try XCTUnwrap(chartInput(in: host))
                func click(day: Int) throws {
                    let point = CGPoint(x: input.bounds.width * (CGFloat(day) + 0.5) / 30, y: input.bounds.midY)
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: input.convert(point, to: nil),
                            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                            eventNumber: 1, clickCount: 1, pressure: 0)))
                    }
                }
                try click(day: 27)
                let pinned = try capture(host, name: "AI-Pinned", recognitionLanguages: ["zh-Hans", "en-US"])
                let compact = pinned.filter { !$0.isWhitespace }.lowercased()
                XCTAssertTrue(compact.contains("清除选点") || compact.contains("clearselection"), pinned)
                try click(day: 29)
                let range = try capture(host, name: "AI-Range", recognitionLanguages: ["zh-Hans", "en-US"])
                let summary = range.filter { !$0.isWhitespace }.lowercased()
                XCTAssertTrue(summary.contains("3mtokens"), range)
                XCTAssertTrue(summary.contains("15.00") || summary.contains("15,00"), range)
            }
        }
        try await check(StatisticsWindow(monitor:monitor), size: .init(width: 980, height: 1_520),
                        name:"AI-Unified-Main", marker:"ModelFixtureOne")
        try await check(Dashboard(monitor:monitor, showStatistics:{}, showSettings:{}, showsAI:true),
                        size:Dashboard.size,name:"AI-Popover",marker:"39%")
        monitor.utilitiesPage = .storage
        try await check(StatisticsWindow(monitor:monitor),size:.init(width:820,height:570),name:"Storage-Main",marker:"QAStorage987")
    }
    @MainActor private func capture(_ host: NSView, name: String, recognitionLanguages: [String] = ["en-US"],
                                    customWords: [String] = []) throws -> String {
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let raw = try XCTUnwrap(rep.cgImage)
        let canvas = try XCTUnwrap(CGContext(data: nil, width: raw.width, height: raw.height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let rect = CGRect(x: 0, y: 0, width: raw.width, height: raw.height)
        canvas.setFillColor(CGColor(gray: 0.96, alpha: 1))
        canvas.fill(rect)
        canvas.draw(raw, in: rect)
        let image = try XCTUnwrap(canvas.makeImage())
        let req = VNRecognizeTextRequest()
        req.recognitionLanguages = recognitionLanguages
        req.usesLanguageCorrection = !customWords.isEmpty
        req.customWords = customWords
        try VNImageRequestHandler(cgImage: image).perform([req])
        let observed = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let picture = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        picture.name = name; picture.lifetime = .keepAlways; add(picture)
        return observed
    }

    @MainActor func testProcessTableRefreshesSamePIDAndMatchesResourceRows() async throws {
        let app = Application(id: "fixture", name: "MemoryFixture")
        let identity = LiveProcessIdentity(pid: 24680, uid: 501, realUID: 501, startSeconds: 1,
                                           startMicroseconds: 1, executable: "/fixtures/MemoryFixture")
        let amount = Mutex(UInt64(1025 * 1_048_576))
        let live = LiveMemoryProcessesPanel(active: true) {
            [.init(identity: identity, bytes: amount.withLock { $0 }, application: app)]
        }
        let resource = ResourceUsageList(rows: [.init(app: app, cpuPercent: 12.5, memoryBytes: 750_000)],
                                         metric: .cpu, secondary: .memory)
        let view = HStack(alignment: .top, spacing: 20) {
            live.frame(width: 480)
            resource.frame(width: 480)
        }.padding(16).background(Color(nsColor: .windowBackgroundColor))
        let controller = NSHostingController(rootView: view)
        let host = controller.view
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable]
        window.setContentSize(CGSize(width: 1012, height: 300))
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.alphaValue = 0
        window.orderBack(nil)
        window.display()
        defer { window.close() }

        func normalized(_ text: String) -> String {
            text.filter { !$0.isWhitespace && $0 != "," }.lowercased()
        }
        try await Task.sleep(for: .milliseconds(750))
        let first = normalized(try capture(host, name: "Process-Table-Initial"))
        XCTAssertTrue(first.contains("1025mib"), first)
        XCTAssertTrue(first.contains("24680"), first)
        XCTAssertTrue(first.contains("12.5%"), first)
        amount.withLock { $0 = 1028 * 1_048_576 }
        try await Task.sleep(for: .milliseconds(1750))
        let second = normalized(try capture(host, name: "Process-Table-Updated"))
        XCTAssertTrue(second.contains("1028mib"), second)
        XCTAssertFalse(second.contains("1025mib"), second)
        XCTAssertTrue(second.contains("24680"), second)
        XCTAssertTrue(second.contains("12.5%"), second)
    }

    @MainActor func testMainWindowSwitchesBetweenLiveAndExistingHistory() async throws {
        let name = "MainModesTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let monitor = Monitor(defaults: defaults, database: db)
        XCTAssertEqual(monitor.monitorViewMode, .live)
        let controller = NSHostingController(rootView: StatisticsWindow(monitor: monitor))
        let host = controller.view
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable]
        window.setContentSize(WindowLayout.statistics.contentSize)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderBack(nil)
        window.display()
        defer { window.close() }

        func hasHistoryInput(_ node: NSView) -> Bool {
            node.identifier?.rawValue == "Coronagraph.HistoryTrend.Input" || node.subviews.contains(where: hasHistoryInput)
        }
        func checkHistoryInput(_ visible: Bool, page: DashboardPage) async throws {
            for _ in 0..<30 {
                host.layoutSubtreeIfNeeded()
                if hasHistoryInput(host) == visible { return }
                try await Task.sleep(for: .milliseconds(45))
            }
            XCTAssertEqual(hasHistoryInput(host), visible, "Unexpected history chart for " + page.rawValue)
        }
        for page in DashboardPage.allCases {
            monitor.statisticsPage = page
            monitor.monitorViewMode = .history
            try await checkHistoryInput(true, page: page)
            monitor.monitorViewMode = .live
            try await Task.sleep(for: .milliseconds(40))
            try await checkHistoryInput(false, page: page)
        }
    }

    @MainActor func testEditMenuProvidesStandardEditingCommands() {
        let menu = AppMenuBuilder.editMenu()
        let items = menu.items.filter { !$0.isSeparatorItem }
        XCTAssertEqual(items.map(\.keyEquivalent), ["z", "z", "x", "c", "v", "a"])
        XCTAssertEqual(items.map(\.action), [
            Selector(("undo:")), Selector(("redo:")), Selector(("cut:")),
            Selector(("copy:")), Selector(("paste:")), Selector(("selectAll:"))
        ])
        XCTAssertTrue(items[1].keyEquivalentModifierMask.contains(.shift))
        XCTAssertFalse(items[0].keyEquivalentModifierMask.contains(.shift))
        XCTAssertTrue(items.allSatisfy { $0.target == nil })
    }

    @MainActor func testUnifiedMenuBarConfigurationAndPopoverTabs() throws {
        XCTAssertEqual(StatusBarConfiguration.statusItemCount, 1)
        XCTAssertFalse(StatusBarConfiguration.includesSeparateAIStatusItem)
        XCTAssertEqual(StatusBarConfiguration.primaryAutosaveName, "PulseAtlas.Monitor")
        XCTAssertEqual(PopoverTab.allCases, [.memory, .cpu, .gpu, .battery, .traffic, .ai])
        XCTAssertNil(PopoverTab.ai.dashboardPage)
        XCTAssertEqual(PopoverTab.memory.dashboardPage, .memory)
        XCTAssertEqual(PopoverTab(dashboardPage: .traffic), .traffic)

        let suite = "UnifiedTabsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let monitor = Monitor(defaults: defaults, database: db)
        XCTAssertEqual(monitor.popoverTab, PopoverTab(dashboardPage: monitor.page))
        XCTAssertEqual(monitor.popoverTabOrder, PopoverTab.allCases)
        monitor.selectPopoverTab(.gpu)
        XCTAssertEqual(monitor.page, .gpu)
        monitor.selectPopoverTab(.ai)
        XCTAssertEqual(monitor.popoverTab, .ai)
        XCTAssertEqual(monitor.page, .gpu)
        monitor.openAIUsageAnalytics()
        XCTAssertEqual(monitor.utilitiesPage, .ai)
    }

    func testPopoverTabOrderRestoresValidTabsAndAppendsMissingOnes() {
        XCTAssertEqual(PopoverTab.restoredOrder(["ai", "missing", "memory", "ai"]),
                       [.ai, .memory, .cpu, .gpu, .battery, .traffic])
        XCTAssertEqual(PopoverTab.restoredOrder([]), PopoverTab.allCases)
    }

    func testPopoverTabReorderingMovesOnlyTheRequestedTab() {
        let original = PopoverTab.allCases
        let moved = PopoverTab.reordered(original, moving: .ai, to: 0)
        XCTAssertEqual(moved, [.ai, .memory, .cpu, .gpu, .battery, .traffic])
        XCTAssertEqual(PopoverTab.reordered(moved, moving: .ai, to: original.count - 1), original)
        XCTAssertEqual(PopoverTab.reordered(original, moving: .gpu, to: -1), original)
        XCTAssertEqual(PopoverTab.reordered(original, moving: .gpu, to: 99), original)
    }

    @MainActor func testPopoverTabOrderPersistsAndRecoversSavedTabs() throws {
        let suite = "PopoverTabOrderTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["traffic", "invalid", "traffic", "ai"], forKey: "popoverTabOrder")
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let monitor = Monitor(defaults: defaults, database: db)
        XCTAssertEqual(monitor.popoverTabOrder, [.traffic, .ai, .memory, .cpu, .gpu, .battery])

        monitor.movePopoverTab(.memory, to: 0)
        XCTAssertEqual(monitor.popoverTabOrder, [.memory, .traffic, .ai, .cpu, .gpu, .battery])
        XCTAssertEqual(defaults.stringArray(forKey: "popoverTabOrder"),
                       ["memory", "traffic", "ai", "cpu", "gpu", "battery"])

        let restored = Monitor(defaults: defaults, database: db)
        XCTAssertEqual(restored.popoverTabOrder, monitor.popoverTabOrder)
        restored.movePopoverTab(.memory, to: 99)
        XCTAssertEqual(restored.popoverTabOrder, monitor.popoverTabOrder)
    }

    func testCompactTokenFormattingBoundaries() {
        XCTAssertEqual(TokenFormatting.compact(0), "0")
        XCTAssertEqual(TokenFormatting.compact(842), "842")
        XCTAssertEqual(TokenFormatting.compact(999), "999")
        XCTAssertEqual(TokenFormatting.compact(1_000), "1K")
        XCTAssertEqual(TokenFormatting.compact(12_300), "12.3K")
        XCTAssertEqual(TokenFormatting.compact(145_000), "145K")
        XCTAssertEqual(TokenFormatting.compact(999_499), "999K")
        XCTAssertEqual(TokenFormatting.compact(999_500), "1M")
        XCTAssertEqual(TokenFormatting.compact(999_950), "1M")
        XCTAssertEqual(TokenFormatting.compact(6_100_000), "6.1M")
        XCTAssertEqual(TokenFormatting.compact(107_000_000), "107M")
        XCTAssertEqual(TokenFormatting.compact(999_500_000), "1B")
        XCTAssertEqual(TokenFormatting.compact(1_200_000_000), "1.2B")
        XCTAssertEqual(TokenFormatting.compact(1_000_000_000_000), "1T")

        var unmetered = AIUsageAnalytics.Totals()
        unmetered.recordCount = 2
        unmetered.unmeteredRecords = 2
        XCTAssertEqual(TokenFormatting.compact(unmetered), "—")

        var metered = AIUsageAnalytics.Totals()
        metered.recordCount = 1
        metered.tokens = 145_000
        XCTAssertEqual(TokenFormatting.compact(metered), "145K")
    }

    private static let goReply = """
    {"usage":{
        "rolling":{"status":"ok","percent":30,"resetsAt":"2031-01-02T05:00:00.000Z"},
        "weekly":{"status":"rate-limited","percent":100,"resetsAt":"2031-01-07T00:00:00Z"},
        "monthly":{"status":"ok","percent":55,"resetsAt":"2031-02-01T00:00:00.123Z"}
    }}
    """
    private static let balanceReply = """
    {"is_available":true,"balance_infos":[
        {"currency":"CNY","total_balance":"110.00","granted_balance":"10.00","topped_up_balance":"100.00"},
        {"currency":"USD","total_balance":"0.00001","granted_balance":"0","topped_up_balance":"0.00001"}
    ]}
    """

    func testOfficialAccountRequestsAndMenuBar() async throws {
        let id = UUID().uuidString
        let counts = Mutex<[String: Int]>([:])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockFXURLProtocol.self]
        config.httpAdditionalHeaders = [MockFXURLProtocol.headerName: id]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            MockFXURLProtocol.unregister(id: id)
        }
        MockFXURLProtocol.register(id: id) { request in
            let url = try XCTUnwrap(request.url)
            let go = url.absoluteString == "https://opencode.ai/inference/go/v1/usage"
            if !go { XCTAssertEqual(url.absoluteString, "https://api.deepseek.com/user/balance") }
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), go ? "Bearer test-go" : "Bearer test-ds")
            counts.withLock { $0[url.host()!, default: 0] += 1 }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data((go ? UtilityPanelTests.goReply : UtilityPanelTests.balanceReply).utf8))
        }
        let client = AIAccountClient(session: session) { $0 == .openCodeGo ? "test-go" : "test-ds" }
        async let first = client.readings()
        async let second = client.readings()
        let (accounts, again) = await (first, second)
        XCTAssertEqual(counts.withLock { $0 }, ["opencode.ai": 1, "api.deepseek.com": 1])
        let go = try XCTUnwrap(accounts.openCodeGo).get()
        XCTAssertEqual(go.observed, try again.openCodeGo?.get().observed)
        XCTAssertEqual(go.compact.map(\.remaining), [70, 0, 45])
        XCTAssertEqual(go.windows.map(\.minutes), [300, 10_080, nil])
        XCTAssertEqual(go.windows[2].resets, try Date("2031-02-01T00:00:00.123Z", strategy: .iso8601))
        let balance = try XCTUnwrap(accounts.deepSeek).get()
        XCTAssertTrue(balance.available)
        XCTAssertEqual(balance.amounts.map(\.currency), ["CNY", "USD"])
        XCTAssertEqual(balance.amounts.map(\.total), ["110.00", "0.00001"])
        XCTAssertEqual(balance.amounts.first?.granted, "10.00")
        XCTAssertEqual(balance.amounts.first?.toppedUp, "100.00")

        let now = try Date("2031-01-02T00:00:00Z", strategy: .iso8601)
        var report = AIAgentDiscovery.Report(findings: [], snapshot: .init(providers: []), sessions: [],
                                               refreshedAt: now, accounts: accounts)
        XCTAssertEqual(report.subscriptionQuotaGroups.map(\.provider), [.openCodeGo])
        let auto = AIMenuBarFormatting.readout(from: report, configuration: .init(), enabled: true, now: now)
        XCTAssertEqual(AIMenuBarProviderSource(provider: go.provider), .openCodeGo)
        XCTAssertEqual(auto.provider, .openCodeGo)
        XCTAssertEqual(auto.topText, "0%")
        let monthly = AIMenuBarFormatting.readout(from: report, configuration: .init(provider: .openCodeGo, window: .monthly),
                                                   enabled: true, now: now)
        XCTAssertEqual(monthly.topText, "45%")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        AIQuotaSnapshotCache.store(report, in: defaults)
        XCTAssertNil(defaults.data(forKey: AIQuotaSnapshotCache.defaultsKey))
        let previous = report
        for state in [AIAgentDiscovery.QuotaState.timedOut, .unavailable] {
            let failed = AIAgentDiscovery.Report(
                findings: report.findings, snapshot: report.snapshot, sessions: [],
                refreshedAt: now.addingTimeInterval(60),
                accounts: .init(openCodeGo: .failure(state), deepSeek: nil)
            )
            let cached = failed.carryingForwardQuota(from: previous)
            XCTAssertEqual(cached.subscriptionQuotaGroups.map(\.provider), [.openCodeGo])
            XCTAssertEqual(cached.subscriptionQuotaGroups.first?.state, state)
            XCTAssertEqual(cached.subscriptionQuotaProviders.map(\.id), [go.id])
            XCTAssertEqual(cached.subscriptionQuotaProviders.first?.observed, go.observed)
            XCTAssertEqual(cached.subscriptionQuotaProviders.first?.windows.map(\.remaining), go.windows.map(\.remaining))
            let readout = AIMenuBarFormatting.readout(
                from: cached, configuration: .init(provider: .openCodeGo, window: .monthly),
                enabled: true, now: now
            )
            XCTAssertTrue(readout.hasData)
            XCTAssertEqual(readout.topText, "45%")
            let automatic = AIMenuBarFormatting.readout(from: cached, configuration: .init(), enabled: true, now: now)
            XCTAssertEqual(automatic.provider, .openCodeGo)
            XCTAssertTrue(automatic.hasData)
            AIQuotaSnapshotCache.store(cached, in: defaults)
            XCTAssertNil(defaults.data(forKey: AIQuotaSnapshotCache.defaultsKey))

            // Consecutive temporary failures keep the same in-memory reading.
            let nextFailure = AIAgentDiscovery.Report(
                findings: [], snapshot: .init(providers: []), sessions: [],
                refreshedAt: now.addingTimeInterval(120),
                accounts: .init(openCodeGo: .failure(state), deepSeek: nil)
            )
            let repeated = nextFailure.carryingForwardQuota(from: cached)
            XCTAssertEqual(repeated.subscriptionQuotaProviders.map(\.id), [go.id])
            XCTAssertEqual(repeated.subscriptionQuotaGroups.first?.state, state)
        }
        let invalidKey = AIAgentDiscovery.Report(
            findings: [], snapshot: .init(providers: []), sessions: [], refreshedAt: now,
            accounts: .init(openCodeGo: .failure(.invalidKey), deepSeek: nil)
        )
        XCTAssertTrue(invalidKey.carryingForwardQuota(from: previous).subscriptionQuotaProviders.isEmpty)
        let timedOut = AIAgentDiscovery.Report(
            findings: [], snapshot: .init(providers: []), sessions: [], refreshedAt: now,
            accounts: .init(openCodeGo: .failure(.timedOut), deepSeek: nil)
        )
        let cached = timedOut.carryingForwardQuota(from: previous)
        let recovered = report.carryingForwardQuota(from: cached)
        XCTAssertNil(recovered.accounts.cachedOpenCodeGo)
        XCTAssertEqual(recovered.subscriptionQuotaGroups.first?.state, .ready)
        XCTAssertEqual(recovered.subscriptionQuotaProviders.map(\.id), [go.id])
        report.accounts.openCodeGo = nil
        XCTAssertTrue(report.hasAccountData)
        XCTAssertTrue(report.subscriptionQuotaGroups.isEmpty)
        XCTAssertFalse(AIMenuBarFormatting.readout(from: report, configuration: .init(), enabled: true, now: now).hasData)
    }

    func testInvalidAccountDataAndAccessErrors() async throws {
        let now = Date.now
        for bad in ["-1", "101", "0.1", "null"] {
            let data = Data(Self.goReply.replacingOccurrences(of: ":30,", with: ":" + bad + ",").utf8)
            XCTAssertThrowsError(try AIAccountClient.decodeGo(data, observed: now))
        }
        for bad in ["weekly", "2031-02-01T00:00:00.123Z", "rate-limited"] {
            let data = Data(Self.goReply.replacingOccurrences(of: bad, with: "invalid").utf8)
            XCTAssertThrowsError(try AIAccountClient.decodeGo(data, observed: now))
        }
        for bad in ["NaN", "1e3", "1.00 USD", ""] {
            let data = Data(Self.balanceReply.replacingOccurrences(of: "110.00", with: bad).utf8)
            XCTAssertThrowsError(try AIAccountClient.decodeBalance(data, observed: now))
        }
        let limited = Data(Self.goReply.replacingOccurrences(of: ":100,", with: ":99,").utf8)
        XCTAssertEqual(try AIAccountClient.decodeGo(limited, observed: now).windows[1].remaining, 0)
        let insufficient = Data(Self.balanceReply.replacingOccurrences(of: "true", with: "false").utf8)
        XCTAssertFalse(try AIAccountClient.decodeBalance(insufficient, observed: now).available)
        let missing = await AIAccountClient { _ in nil }.readings()
        XCTAssertNil(missing.openCodeGo)
        XCTAssertNil(missing.deepSeek)
        let invalid = await AIAccountClient { _ in "bad\r\nkey" }.readings()
        guard case .failure(.invalidKey) = invalid.deepSeek else { return XCTFail("Unsafe key accepted") }

        let id = UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockFXURLProtocol.self]
        config.httpAdditionalHeaders = [MockFXURLProtocol.headerName: id]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            MockFXURLProtocol.unregister(id: id)
        }
        let cases: [(Int, AIAgentDiscovery.QuotaState)] = [
            (401, .invalidKey), (403, .accessDenied), (429, .rateLimited), (503, .unavailable), (200, .invalidResponse)
        ]
        for (code, expected) in cases {
            MockFXURLProtocol.register(id: id) { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
                return (response, Data("invalid".utf8))
            }
            let client = AIAccountClient(session: session) { service in
                if service == .deepSeek { throw CollectorError.authentication }
                return "test"
            }
            let result = await client.readings()
            guard case .failure(let issue) = result.openCodeGo, case .failure(.keyUnavailable) = result.deepSeek else {
                return XCTFail("Expected independent account errors")
            }
            XCTAssertEqual(issue, expected)
        }
    }

    func testProviderAccountsAndOpenAIKeyValidation() async throws {
        XCTAssertEqual(SettingsProvider.allCases, [
            .codex, .claudeCode, .antigravity, .openAIAPI, .anthropicAPI, .googleGeminiAPI,
            .xAI, .deepSeek, .openRouter, .mistral, .groq, .together, .openCodeGo
        ])
        XCTAssertTrue(SettingsProvider.codex.isAutomatic)
        XCTAssertTrue(SettingsProvider.claudeCode.isAutomatic)
        XCTAssertTrue(SettingsProvider.antigravity.isAutomatic)
        XCTAssertFalse(SettingsProvider.openAIAPI.isAutomatic)
        XCTAssertEqual(SettingsProvider.anthropicAPI.iconProvider, .anthropic)
        XCTAssertEqual(SettingsProvider.googleGeminiAPI.iconProvider, .google)
        XCTAssertEqual(SettingsProvider.xAI.iconProvider, .xAI)
        XCTAssertEqual(SettingsProvider.openRouter.iconProvider, .openRouter)
        XCTAssertEqual(SettingsProvider.mistral.iconProvider, .mistral)
        XCTAssertEqual(SettingsProvider.groq.iconProvider, .groq)
        XCTAssertEqual(SettingsProvider.together.iconProvider, .together)
        XCTAssertNil(SettingsProvider.codex.accountService)
        XCTAssertEqual(SettingsProvider.openCodeGo.accountService, .openCodeGo)
        XCTAssertEqual(SettingsProvider.deepSeek.accountService, .deepSeek)
        XCTAssertEqual(SettingsProvider.codex.loginCommand, "codex login")
        XCTAssertEqual(SettingsProvider.antigravity.loginCommand, "agy login")
        XCTAssertNil(SettingsProvider.claudeCode.loginCommand)
        XCTAssertEqual(SettingsProvider.openCodeGo.iconProvider, .openCodeGo)
        XCTAssertEqual(SettingsProvider.deepSeek.iconProvider, .deepSeek)

        let signedIn = try CodexQuotaClient.decodeAccountReply(Data(#"{"id":3,"result":{"account":{"type":"chatgpt","email":"sample@example.com","planType":"plus"}}}"#.utf8))
        XCTAssertEqual(signedIn.email, "sample@example.com")
        XCTAssertEqual(signedIn.planType, "plus")
        XCTAssertEqual(signedIn.type, "chatgpt")
        XCTAssertThrowsError(try CodexQuotaClient.decodeAccountReply(Data(#"{"id":3,"result":{"account":null}}"#.utf8))) {
            guard case CodexQuotaClient.Failure.notSignedIn = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertEqual(ProviderAccountProbe.parseAntigravityStatus("Signed in as sample@example.com (Google OAuth)."),
                       .signedIn(account: "sample@example.com", method: "Google OAuth"))
        XCTAssertEqual(ProviderAccountProbe.parseAntigravityStatus("Not signed in"), .signedOut)

        let id = UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockFXURLProtocol.self]
        config.httpAdditionalHeaders = [MockFXURLProtocol.headerName: id]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            MockFXURLProtocol.unregister(id: id)
        }
        let status = Mutex(200)
        MockFXURLProtocol.register(id: id) { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/models")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-openai")
            let code = status.withLock { $0 }
            let body = code == 200 ? #"{"object":"list","data":[{"id":"gpt-5"}]}"# : "invalid"
            return (HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }

        let valid = ProviderAPIKeyClient(session: session) { _ in "test-openai" }
        let stored = try await valid.validateStoredKey(for: .openAIAPI)
        guard case .success = stored else { return XCTFail("Expected valid OpenAI API key") }
        let absent = await ProviderAPIKeyClient(session: session) { _ in nil }.validateStoredKey(for: .openAIAPI)
        XCTAssertNil(absent)
        let malformed = await ProviderAPIKeyClient(session: session) { _ in "bad key" }
            .validate(key: "bad key", for: .openAIAPI)
        guard case .failure(.invalidKey) = malformed else { return XCTFail("Expected invalid key state") }
        for (code, expected) in [(401, AIAgentDiscovery.QuotaState.invalidKey), (403, .accessDenied), (429, .rateLimited), (503, .unavailable)] {
            status.withLock { $0 = code }
            let result = await valid.validate(key: "test-openai", for: .openAIAPI)
            guard case .failure(expected) = result else {
                return XCTFail("Expected \(expected) for status \(code)")
            }
        }
    }

    func testProviderKeyPresenceUsesMetadataAndCachesStoredReads() async throws {
        let id = UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockFXURLProtocol.self]
        config.httpAdditionalHeaders = [MockFXURLProtocol.headerName: id]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            MockFXURLProtocol.unregister(id: id)
        }
        let requests = Mutex(0)
        MockFXURLProtocol.register(id: id) { request in
            requests.withLock { $0 += 1 }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"data":[{"id":"gpt-5"}]}"#.utf8))
        }
        let existenceChecks = Mutex(0)
        let secretReads = Mutex(0)
        let client = ProviderAPIKeyClient(session: session, readKey: { _ in
            secretReads.withLock { $0 += 1 }
            return "test-key"
        }, keyExists: { _ in
            existenceChecks.withLock { $0 += 1 }
            return true
        })
        let present = try await client.hasKey(for: .openAIAPI)
        XCTAssertTrue(present)
        XCTAssertEqual(existenceChecks.withLock { $0 }, 1)
        XCTAssertEqual(secretReads.withLock { $0 }, 0)
        guard case .success = await client.validateStoredKey(for: .openAIAPI),
              case .success = await client.validateStoredKey(for: .openAIAPI) else {
            return XCTFail("Expected verification to succeed")
        }
        XCTAssertEqual(secretReads.withLock { $0 }, 1)
        XCTAssertEqual(requests.withLock { $0 }, 2)

        let missingService = "com.yoonshi.PulseAtlas.tests." + UUID().uuidString
        XCTAssertTrue(KeychainSecret.accounts(service: missingService).isEmpty)
        XCTAssertFalse(try KeychainSecret(service: missingService, account: "missing").exists())
    }

    func testCredentialStoreCoversEveryProviderAndSeparatesProxy() {
        let accounts = SettingsProvider.allCases.compactMap { $0.accountService?.rawValue ?? $0.apiKeyAccount }
        XCTAssertEqual(Set(accounts), CredentialStore.providers)
        XCTAssertEqual(Set(accounts).count, accounts.count)
        XCTAssertFalse(CredentialStore.providers.contains(KeychainSecret.proxy.account))
        XCTAssertEqual(KeychainSecret.proxy.service, KeychainSecret.aiService)
    }

    @MainActor func testAdditionalProviderSpecsAndPersistence() async throws {
        let id = UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockFXURLProtocol.self]
        config.httpAdditionalHeaders = [MockFXURLProtocol.headerName: id]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            MockFXURLProtocol.unregister(id: id)
        }
        MockFXURLProtocol.register(id: id) { request in
            let url = try XCTUnwrap(request.url)
            let response: (String, Int)
            switch url.host {
            case "api.openai.com":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
                response = (#"{"data":[{"id":"gpt-5"}]}"#, 200)
            case "api.anthropic.com":
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key")
                XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
                response = (#"{"data":[{"id":"claude"}]}"#, 200)
            case "generativelanguage.googleapis.com":
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "test-key")
                response = (#"{"models":[{"name":"models/gemini"}]}"#, 200)
            case "api.x.ai":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
                response = (#"{"data":[{"id":"grok"}]}"#, 200)
            case "openrouter.ai":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
                response = (#"{"data":{"label":"test"}}"#, 200)
            case "api.mistral.ai":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
                response = (#"{"data":[{"id":"mistral"}]}"#, 200)
            case "api.groq.com":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
                response = (#"{"data":[{"id":"llama"}]}"#, 200)
            case "api.together.xyz":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
                response = (#"[{"id":"together"}]"#, 200)
            default:
                XCTFail("Unexpected endpoint \(url)")
                response = ("{}", 400)
            }
            return (HTTPURLResponse(url: url, statusCode: response.1, httpVersion: nil, headerFields: nil)!, Data(response.0.utf8))
        }
        let client = ProviderAPIKeyClient(session: session) { _ in "test-key" }
        for provider in [SettingsProvider.openAIAPI, .anthropicAPI, .googleGeminiAPI, .xAI, .openRouter, .mistral, .groq, .together] {
            guard case .success = await client.validateStoredKey(for: provider) else {
                return XCTFail("Expected \(provider.title) key validation")
            }
        }

        let suite = "ProviderPersistence." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let monitor = Monitor(defaults: defaults, database: db)
        XCTAssertTrue(monitor.addedSettingsProviders.isEmpty)
        XCTAssertTrue(monitor.hiddenSettingsProviders.isEmpty)
        XCTAssertFalse(monitor.showsSettingsProvider(.openRouter, detected: []))
        monitor.addSettingsProvider(.openRouter)
        XCTAssertTrue(monitor.showsSettingsProvider(.openRouter, detected: []))
        monitor.addSettingsProvider(.openRouter)
        monitor.openSettings(provider: .openRouter)
        let restored = Monitor(defaults: defaults, database: db)
        XCTAssertEqual(restored.addedSettingsProviders, [.openRouter])
        XCTAssertEqual(restored.settingsProvider, nil)
        restored.openSettings(provider: .openRouter)
        restored.removeSettingsProvider(.openRouter)
        XCTAssertTrue(restored.addedSettingsProviders.isEmpty)
        XCTAssertEqual(restored.hiddenSettingsProviders, [.openRouter])
        XCTAssertNil(restored.settingsProvider)
        XCTAssertFalse(restored.showsSettingsProvider(.openRouter, detected: [.openRouter]))

        let hidden = Monitor(defaults: defaults, database: db)
        XCTAssertFalse(hidden.addedSettingsProviders.contains(.openRouter))
        XCTAssertEqual(hidden.hiddenSettingsProviders, [.openRouter])
        XCTAssertFalse(hidden.showsSettingsProvider(.openRouter, detected: [.openRouter]))
        hidden.addSettingsProvider(.openRouter)
        XCTAssertTrue(hidden.hiddenSettingsProviders.isEmpty)
        XCTAssertTrue(hidden.showsSettingsProvider(.openRouter, detected: []))

        hidden.removeSettingsProvider(.codex)
        XCTAssertTrue(hidden.hiddenSettingsProviders.contains(.codex))
        XCTAssertFalse(hidden.showsSettingsProvider(.codex, detected: [.codex, .claudeCode]))
        XCTAssertTrue(hidden.showsSettingsProvider(.claudeCode, detected: [.codex, .claudeCode]))
        hidden.addSettingsProvider(.codex)
        XCTAssertFalse(hidden.hiddenSettingsProviders.contains(.codex))
        XCTAssertTrue(hidden.showsSettingsProvider(.codex, detected: []))
        let final = Monitor(defaults: defaults, database: db)
        XCTAssertTrue(final.hiddenSettingsProviders.isEmpty)
        XCTAssertTrue(final.addedSettingsProviders.contains(.codex))
    }

    @MainActor func testProxyConfigurationManualParametersAndValidation() throws {
        XCTAssertEqual(ProxyConfiguration.Mode.automatic.title, L10n.text("自动识别"))
        XCTAssertEqual(ProxyConfiguration.Mode.loopback.title, L10n.text("手动配置"))
        XCTAssertEqual(ProxyConfiguration.Mode.automatic.rawValue, "automatic")
        XCTAssertEqual(ProxyConfiguration.Mode.loopback.rawValue, "loopback")
        XCTAssertEqual(ProxyConfiguration.Scheme.allCases, [.http, .https])
        XCTAssertEqual(ProxyConfiguration.Scheme.https.title, "HTTPS")
        XCTAssertEqual(ProxyConfiguration.normalizedHost(" 127.0.0.1 "), "127.0.0.1")
        XCTAssertEqual(ProxyConfiguration.normalizedHost("localhost"), "localhost")
        XCTAssertEqual(ProxyConfiguration.normalizedHost("[::1]"), "::1")
        XCTAssertNil(ProxyConfiguration.normalizedHost(""))
        XCTAssertNil(ProxyConfiguration.normalizedHost("http://127.0.0.1"))
        XCTAssertNil(ProxyConfiguration.normalizedHost("127.0.0.1:9090"))
        XCTAssertNil(ProxyConfiguration.normalizedHost("bad host"))
        XCTAssertNil(ProxyConfiguration.normalizedHost("host/path"))

        let suite = "ProxyConfiguration." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("automatic", forKey: "proxyMode")
        defaults.set("https", forKey: "proxyScheme")
        defaults.set(" proxy.local ", forKey: "proxyHost")
        defaults.set(9443, forKey: "proxyPort")
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let restored = Monitor(defaults: defaults, database: db)
        XCTAssertEqual(restored.proxy.mode, .automatic)
        XCTAssertEqual(restored.proxy.scheme, .https)
        XCTAssertEqual(restored.proxy.host, "proxy.local")
        XCTAssertEqual(restored.proxy.port, 9443)
        XCTAssertEqual(restored.proxy.secret, "")

        let invalidSuite = "ProxyConfiguration." + UUID().uuidString + ".invalid"
        let invalidDefaults = try XCTUnwrap(UserDefaults(suiteName: invalidSuite))
        defer { invalidDefaults.removePersistentDomain(forName: invalidSuite) }
        let invalid = Monitor(defaults: invalidDefaults, database: db)
        XCTAssertEqual(invalid.proxy.scheme, .http)
        XCTAssertEqual(invalid.proxy.host, ProxyConfiguration.defaultHost)
        XCTAssertEqual(invalid.proxy.port, ProxyConfiguration.defaultPort)
        XCTAssertThrowsError(try invalid.changeProxy(mode: .loopback, scheme: .http,
                                                     host: "127.0.0.1/connections", port: 9090, secret: ""))
    }

    @MainActor func testNonSubscriptionProviderFiltering() async throws {
        XCTAssertTrue(AIProvider.openAI.hasSubscriptionQuota)
        XCTAssertTrue(AIProvider.anthropic.hasSubscriptionQuota)
        XCTAssertTrue(AIProvider.antigravity.hasSubscriptionQuota)
        for provider in [AIProvider.deepSeek, .openRouter, .google, .xAI, .mistral, .groq, .together, .unrecorded, .custom("artsapi")] {
            XCTAssertFalse(provider.hasSubscriptionQuota, "Expected \(provider.id) to omit subscription quota")
        }
        XCTAssertEqual(AIAgentDiscovery.Agent.codex.quotaProbeProvider, .openAI)
        XCTAssertEqual(AIAgentDiscovery.Agent.claude.quotaProbeProvider, .anthropic)
        XCTAssertEqual(AIAgentDiscovery.Agent.antigravity.quotaProbeProvider, .antigravity)
        for agent in [AIAgentDiscovery.Agent.pi, .gemini, .cursor, .opencode, .copilot, .kimi, .qwen] {
            XCTAssertNil(agent.quotaProbeProvider, "Expected \(agent.rawValue) to probe no subscription provider")
        }

        let now = Date.now
        let reset = now.addingTimeInterval(3_600)
        let quota = AIUsageSnapshot(providers: [
            .init(id: "codex", name: "Codex", provider: .openAI, observed: now, windows: [
                .init(id: "5h", label: "5h", minutes: 300, remaining: 82, resets: reset)
            ], cards: 1, cardExpiry: now.addingTimeInterval(3 * 86_400), hasError: false)
        ])
        let report = AIAgentDiscovery.Report(findings: [
            .init(agent: .codex, presence: .installed, quota: .ready, session: .ready),
            .init(agent: .pi, presence: .localRecords, quota: .notSupported, session: .ready),
            .init(agent: .opencode, presence: .localRecords, quota: .notSupported, session: .notSupported)
        ], snapshot: quota, sessions: [], refreshedAt: now)

        XCTAssertEqual(report.subscriptionQuotaFindings.map(\.agent), [.codex])
        XCTAssertEqual(report.subscriptionQuotaGroups.map(\.provider), [.openAI])
        XCTAssertEqual(report.subscriptionQuotaProviders.map(\.id), ["codex"])

        let suite = "NonSubFilterTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let monitor = Monitor(defaults: defaults, database: db)
        monitor.updateAIQuotaReport(report)
        let view = AIAllowancePanel(compact: true, monitor: monitor)
            .padding(12)
            .defaultAppStorage(defaults)
            .background(Color(nsColor: .windowBackgroundColor))
        let controller = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable]
        window.setContentSize(CGSize(width: 420, height: 240))
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.alphaValue = 0
        window.orderBack(nil)
        window.display()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(500))
        let observed = try capture(controller.view, name: "Quota-NonSub-Filtered", recognitionLanguages: ["zh-Hans", "en-US"])
        let normalized = observed.filter { !$0.isWhitespace }.lowercased()
        XCTAssertTrue(normalized.contains("codex"), observed)
        XCTAssertFalse(normalized.contains("仅本机用量统计"), observed)
        XCTAssertFalse(normalized.contains("localusageonly"), observed)
        XCTAssertFalse(normalized.contains("opencode"), observed)
        XCTAssertNil(observed.range(of: #"\bpi\b"#, options: [.regularExpression, .caseInsensitive]), observed)
    }

    func testQuotaPaceDisplayAndRelativeUpdatedText() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let ahead = AIUsageSnapshot.Window(
            id: "w-ahead", label: "7d", minutes: 10_080, remaining: 40,
            resets: now.addingTimeInterval(3.5 * 86_400)
        )
        let aheadPace = try XCTUnwrap(AIQuotaFormatting.paceDisplay(for: ahead, now: now))
        XCTAssertEqual(aheadPace.expectedRemainingFraction, 0.5, accuracy: 0.001)
        XCTAssertTrue(aheadPace.isExhaustingEarly)

        let under = AIUsageSnapshot.Window(
            id: "w-under", label: "7d", minutes: 10_080, remaining: 75,
            resets: now.addingTimeInterval(3.5 * 86_400)
        )
        let underPace = try XCTUnwrap(AIQuotaFormatting.paceDisplay(for: under, now: now))
        XCTAssertFalse(underPace.isExhaustingEarly)

        let onPace = AIUsageSnapshot.Window(
            id: "w-on", label: "7d", minutes: 10_080, remaining: 50,
            resets: now.addingTimeInterval(3.5 * 86_400)
        )
        let balanced = try XCTUnwrap(AIQuotaFormatting.paceDisplay(for: onPace, now: now))
        XCTAssertFalse(balanced.isExhaustingEarly)

        let short5h = AIUsageSnapshot.Window(id: "5h", label: "5h", minutes: 300, remaining: 20, resets: now.addingTimeInterval(7_200))
        XCTAssertNil(AIQuotaFormatting.paceDisplay(for: short5h, now: now))
        XCTAssertNil(AIQuotaFormatting.paceDisplay(for: .init(id: "z", label: "7d", minutes: 10_080, remaining: 0, resets: now.addingTimeInterval(3 * 86_400)), now: now))
        XCTAssertNil(AIQuotaFormatting.paceDisplay(for: .init(id: "f", label: "7d", minutes: 10_080, remaining: 100, resets: now.addingTimeInterval(3 * 86_400)), now: now))
        XCTAssertNil(AIQuotaFormatting.paceDisplay(for: .init(id: "e", label: "7d", minutes: 10_080, remaining: 50, resets: now.addingTimeInterval(-60)), now: now))

        XCTAssertFalse(AIQuotaFormatting.resetCountdownHeader(for: short5h, now: now).isEmpty)
        XCTAssertFalse(AIQuotaFormatting.updatedRelativeText(from: now.addingTimeInterval(-20), now: now, calendar: calendar).isEmpty)
        XCTAssertTrue(AIQuotaFormatting.updatedRelativeText(from: now.addingTimeInterval(-300), now: now, calendar: calendar).contains("5"))
        XCTAssertTrue(AIQuotaFormatting.updatedRelativeText(from: now.addingTimeInterval(-7_200), now: now, calendar: calendar).contains("2"))
    }

    func testAICostBucketsKeepRepeatedHoursSeparateAndExcludeUnpricedCosts() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let first = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-01T08:00:00Z"))
        let second = first.addingTimeInterval(3600)
        let rows: [AIUsageAnalytics.Record] = [
            .init(id: "a", at: second.addingTimeInterval(-1), agent: "Pi", provider: "OpenAI", model: "A", sessionID: "one",
                  counts: .init(input: 3), sourceEstimatedUSD: 0.25),
            .init(id: "b", at: second, agent: "Pi", provider: "OpenAI", model: "B", sessionID: "one", counts: .init(input: 5)),
            .init(id: "old", at: first.addingTimeInterval(-7200), agent: "Pi", provider: "OpenAI", sessionID: "old",
                  counts: .init(input: 7), sourceEstimatedUSD: 2)
        ]
        let report = AIUsageAnalytics.makeReport(rows + [rows[0]], days: 1, now: second, calendar: calendar)
        XCTAssertEqual(report.hourly.map(\.interval.start), [first, second])
        XCTAssertEqual(report.hourly.map(\.totals.estimatedUSD), [0.25, nil])
        XCTAssertEqual(report.hourly.map(\.totals.tokens), [3, 5])
        XCTAssertEqual(report.quarterHourly.map(\.interval.start), [second.addingTimeInterval(-900), second])
        XCTAssertEqual(report.fiveMinute.map(\.interval.start), [second.addingTimeInterval(-300), second])
        XCTAssertEqual(report.hourly.map { report.modelBreakdown(in: $0.interval).first?.model }, ["A", "B"])
        XCTAssertEqual(report.daily.map(\.totals.tokens), [8])
        XCTAssertEqual(report.daily.first?.interval.duration, 25 * 3600)
        XCTAssertEqual(report.priorSummary.tokens, 7)
    }

    func testCostPointsUseHalfOpenIntervalsAndBreakAtMissingOrUnpricedSlots() throws {
        let start = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let rows = [0, 299, 300, 600, 900, 1500, 1800].map { second in
            AIUsageAnalytics.Record(id: String(second), at: start.addingTimeInterval(Double(second)),
                                    agent: "Pi", provider: "OpenAI", model: "Test", sessionID: "fixture",
                                    counts: .init(input: 5), sourceEstimatedUSD: second == 600 ? nil : 0.25)
        }
        let report = AIUsageAnalytics.makeReport(rows + [rows[0]], days: 1, now: start.addingTimeInterval(1800))
        XCTAssertEqual(report.fiveMinute.map(\.totals.estimatedUSD), [0.5, 0.25, nil, 0.25, 0.25, 0.25])
        XCTAssertEqual(report.fiveMinute.filter { $0.totals.estimatedUSD != nil }.map(\.segment), [1, 1, 2, 3, 3])
        XCTAssertEqual(report.quarterHourly.map(\.totals.tokens), [20, 10, 5])
        XCTAssertEqual(report.hourly.first?.totals.tokens, 35)
        for point in report.fiveMinute + report.quarterHourly {
            XCTAssertEqual(report.costBucket(for: point.interval)?.totals.tokens, point.totals.tokens)
            XCTAssertEqual(report.modelBreakdown(in: point.interval).first?.totals.tokens, point.totals.tokens)
        }
    }

    func testUnifiedAnalyticsTodayDailyModelsAndRecentQuotaWindows() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let dayStart = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let now = dayStart.addingTimeInterval(12 * 3600)

        let records: [AIUsageAnalytics.Record] = [
            .init(id: "t1", at: now.addingTimeInterval(-3600), agent: "Codex", provider: "OpenAI",
                  model: "gpt-6.3-astra", sessionID: "s-today",
                  counts: .init(input: 1_000, cached: 500, write: 0, output: 200), listPriceUSD: 1.25),
            .init(id: "t2", at: now.addingTimeInterval(-1800), agent: "Codex", provider: "OpenAI",
                  model: "gpt-6.2-sol", sessionID: "s-today",
                  counts: .init(input: 2_000, cached: 0, write: 0, output: 300), listPriceUSD: 0.40),
            .init(id: "w1", at: now.addingTimeInterval(-5 * 86_400), agent: "Codex", provider: "OpenAI",
                  model: "gpt-6.3-astra", sessionID: "s-w1",
                  counts: .init(input: 5_000, cached: 0, write: 0, output: 1_000), listPriceUSD: 3.00),
            .init(id: "w2", at: now.addingTimeInterval(-12 * 86_400), agent: "Codex", provider: "OpenAI",
                  model: "gpt-6.3-astra", sessionID: "s-w2",
                  counts: .init(input: 8_000, cached: 0, write: 0, output: 2_000), listPriceUSD: nil),
            .init(id: "old", at: now.addingTimeInterval(-26 * 86_400), agent: "Codex", provider: "OpenAI",
                  model: "gpt-6.3-astra", sessionID: "s-old",
                  counts: .init(input: 9_000, cached: 0, write: 0, output: 1_000), listPriceUSD: 4.00)
        ]

        let report = AIUsageAnalytics.makeReport(records, days: 7, now: now, calendar: calendar)
        let today = report.todayTotals(calendar: calendar)
        XCTAssertEqual(today.recordCount, 2)
        XCTAssertEqual(today.tokens, 4_000)
        XCTAssertEqual(today.estimatedUSD ?? -1, 1.65, accuracy: 0.0001)

        let models = report.modelBreakdown(in: try XCTUnwrap(calendar.dateInterval(of: .day, for: now)))
        XCTAssertEqual(models.map(\.model), ["gpt-6.3-astra", "gpt-6.2-sol"])

        let quota = AIUsageSnapshot(providers: [
            .init(id: "codex", name: "Codex", observed: now, windows: [
                .init(id: "week", label: "7d", minutes: 10_080, remaining: 60, resets: now.addingTimeInterval(3 * 86_400))
            ], cards: 1, cardExpiry: now.addingTimeInterval(2 * 86_400), hasError: false),
            .init(id: "antigravity:gemini", name: "Antigravity · Gemini Models", observed: now, windows: [
                .init(id: "week", label: "7d", minutes: 10_080, remaining: 80, resets: now.addingTimeInterval(3 * 86_400))
            ], cards: nil, cardExpiry: nil, hasError: false)
        ])
        let discovery = AIAgentDiscovery.Report(findings: [
            .init(agent: .codex, presence: .installed, quota: .ready, session: .ready),
            .init(agent: .antigravity, presence: .installed, quota: .ready, session: .notSupported),
            .init(agent: .pi, presence: .localRecords, quota: .notSupported, session: .ready)
        ], snapshot: quota, sessions: [], refreshedAt: now)

        let histories = report.recentQuotaWindows(using: discovery, windowCount: 3)
        XCTAssertEqual(histories.count, 1)
        let codexHistory = try XCTUnwrap(histories.first)
        XCTAssertEqual(codexHistory.provider, .openAI)
        XCTAssertEqual(codexHistory.providerName, "OpenAI")
        XCTAssertEqual(codexHistory.contributingAgents, ["Codex"])
        XCTAssertEqual(codexHistory.periods.count, 3)
        XCTAssertEqual(codexHistory.periods[0].offset, 0)
        let current = try XCTUnwrap(codexHistory.periods[0].currentQuota)
        XCTAssertTrue(try XCTUnwrap(AIQuotaFormatting.usedText(for: current, now: now)).contains("40%"))
        XCTAssertTrue(codexHistory.periods.dropFirst().allSatisfy { $0.currentQuota == nil })
        XCTAssertEqual(codexHistory.periods[0].totals.recordCount, 2)
        XCTAssertEqual(codexHistory.periods[1].offset, 1)
        XCTAssertEqual(codexHistory.periods[1].totals.recordCount, 1)
        XCTAssertEqual(codexHistory.periods[2].offset, 2)
        XCTAssertEqual(codexHistory.periods[2].totals.recordCount, 1)
        XCTAssertTrue(codexHistory.periods[2].isPartial)
    }

    func testCanonicalProviderNormalizationAndBillingModes() {
        XCTAssertEqual(AIProvider.normalized("openai"), .openAI)
        XCTAssertEqual(AIProvider.normalized("OpenAI"), .openAI)
        XCTAssertEqual(AIProvider.normalized("openai-codex"), .openAI)
        XCTAssertEqual(AIProvider.normalized("chatgpt"), .openAI)
        XCTAssertEqual(AIProvider.normalized("anthropic"), .anthropic)
        XCTAssertEqual(AIProvider.normalized("Anthropic"), .anthropic)
        XCTAssertEqual(AIProvider.normalized("antigravity"), .antigravity)
        XCTAssertEqual(AIProvider.normalized("google-antigravity"), .antigravity)
        XCTAssertEqual(AIProvider.normalized("deepseek"), .deepSeek)
        XCTAssertEqual(AIProvider.normalized("openrouter"), .openRouter)
        XCTAssertEqual(AIProvider.normalized("google"), .google)
        XCTAssertEqual(AIProvider.normalized("gemini"), .google)
        XCTAssertEqual(AIProvider.normalized("xai"), .xAI)
        XCTAssertEqual(AIProvider.normalized("grok"), .xAI)
        XCTAssertEqual(AIProvider.normalized("mistral"), .mistral)
        XCTAssertEqual(AIProvider.normalized("groq"), .groq)
        XCTAssertEqual(AIProvider.normalized("together-ai"), .together)
        XCTAssertEqual(AIProvider.normalized(nil), .unrecorded)
        XCTAssertEqual(AIProvider.normalized("未记录服务商"), .unrecorded)
        XCTAssertEqual(AIProvider.normalized("artsapi"), .custom("artsapi"))
        XCTAssertEqual(AIProvider.custom("artsapi").displayName, "artsapi")

        XCTAssertEqual(AIProvider.billingMode(agent: "Codex", rawProvider: "openai"), .subscription)
        XCTAssertEqual(AIProvider.billingMode(agent: "Codex", rawProvider: "custom-proxy"), .api)
        XCTAssertEqual(AIProvider.billingMode(agent: "Claude Code", rawProvider: "anthropic"), .subscription)
        XCTAssertEqual(AIProvider.billingMode(agent: "Pi", rawProvider: "openai-codex"), .subscription)
        XCTAssertEqual(AIProvider.billingMode(agent: "Pi", rawProvider: "antigravity"), .subscription)
        XCTAssertEqual(AIProvider.billingMode(agent: "Pi", rawProvider: "openai"), .api)
        XCTAssertEqual(AIProvider.billingMode(agent: "Pi", rawProvider: "deepseek"), .api)
        XCTAssertEqual(AIProvider.billingMode(agent: "Pi", rawProvider: "openrouter"), .api)
        XCTAssertEqual(AIProvider.billingMode(agent: "Pi", rawProvider: "anthropic"), .unknown)
        XCTAssertEqual(AIProvider.billingMode(agent: "Pi", rawProvider: nil), .unknown)
    }

    func testProviderOwnedSubscriptionQuotaAndBucketResolution() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(3_600)
        XCTAssertEqual(AIUsageSnapshot.Provider.resolveProvider(forBucketID: "codex"), .openAI)
        XCTAssertEqual(AIUsageSnapshot.Provider.resolveProvider(forBucketID: "codex_other"), .openAI)
        XCTAssertEqual(AIUsageSnapshot.Provider.resolveProvider(forBucketID: "claude-code"), .anthropic)
        XCTAssertEqual(AIUsageSnapshot.Provider.resolveProvider(forBucketID: "antigravity:Gemini Models"), .antigravity)
        XCTAssertEqual(AIUsageSnapshot.Provider.resolveProvider(forBucketID: "deepseek"), .deepSeek)

        let snapshot = AIUsageSnapshot(providers: [
            .init(id: "codex", name: "Codex", observed: now, windows: [
                .init(id: "5h", label: "5h", minutes: 300, remaining: 70, resets: reset)
            ], cards: 1, cardExpiry: nil, hasError: false),
            .init(id: "claude-code", name: "Claude Code", observed: now, windows: [
                .init(id: "7d", label: "7d", minutes: 10_080, remaining: 55, resets: reset)
            ], cards: nil, cardExpiry: nil, hasError: false),
            .init(id: "antigravity:gemini", name: "Antigravity · Gemini Models", observed: now, windows: [
                .init(id: "5h", label: "5h", minutes: 300, remaining: 40, resets: reset)
            ], cards: nil, cardExpiry: nil, hasError: false),
            .init(id: "deepseek", name: "DeepSeek", observed: now, windows: [], cards: nil, cardExpiry: nil, hasError: false)
        ])
        let report = AIAgentDiscovery.Report(findings: [
            .init(agent: .codex, presence: .installed, quota: .ready, session: .ready),
            .init(agent: .claude, presence: .localRecords, quota: .lastKnown, session: .ready),
            .init(agent: .antigravity, presence: .installed, quota: .ready, session: .notSupported),
            .init(agent: .pi, presence: .localRecords, quota: .notSupported, session: .ready)
        ], snapshot: snapshot, sessions: [], refreshedAt: now)

        XCTAssertEqual(report.providers(for: .openAI).map(\.id), ["codex"])
        XCTAssertEqual(report.providers(for: .anthropic).map(\.id), ["claude-code"])
        XCTAssertEqual(report.providers(for: AIProvider.antigravity).map(\.id), ["antigravity:gemini"])
        XCTAssertEqual(report.providers(for: .deepSeek).count, 1)
        XCTAssertEqual(report.subscriptionQuotaProviders.map(\.id), ["codex", "claude-code", "antigravity:gemini"])
        XCTAssertEqual(report.subscriptionQuotaGroups.map(\.provider), [.openAI, .anthropic, .antigravity])
    }

    func testCrossAgentRecentQuotaWindowsAttribution() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let dayStart = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let now = dayStart.addingTimeInterval(12 * 3600)

        let records: [AIUsageAnalytics.Record] = [
            // Codex CLI OpenAI subscription record
            .init(id: "cx-1", at: now.addingTimeInterval(-3_600), agent: "Codex", provider: "openai",
                  model: "gpt-6.3-astra", sessionID: "cx-s1",
                  counts: .init(input: 1_000, cached: 0, write: 0, output: 200),
                  listPriceUSD: 1.00, nativeIdentity: "openai:resp_shared"),
            // Duplicate Pi openai-codex record colliding on nativeIdentity (must dedup cleanly)
            .init(id: "pi-dup", at: now.addingTimeInterval(-3_500), agent: "Pi", provider: "openai-codex",
                  model: "gpt-6.3-astra", sessionID: "pi-s1",
                  counts: .init(input: 1_000, cached: 0, write: 0, output: 200),
                  sourceEstimatedUSD: 1.10, nativeIdentity: "openai:resp_shared"),
            // Unique Pi openai-codex subscription record (MUST be included in OpenAI window!)
            .init(id: "pi-sub", at: now.addingTimeInterval(-1_800), agent: "Pi", provider: "openai-codex",
                  model: "gpt-6.1-sol", sessionID: "pi-s1",
                  counts: .init(input: 2_000, cached: 0, write: 0, output: 500),
                  sourceEstimatedUSD: 0.50, nativeIdentity: "openai:resp_pi_only"),
            // Pi openai API record (MUST be EXCLUDED from OpenAI subscription window!)
            .init(id: "pi-api", at: now.addingTimeInterval(-900), agent: "Pi", provider: "openai",
                  model: "gpt-6.3-astra", sessionID: "pi-s2",
                  counts: .init(input: 5_000, cached: 0, write: 0, output: 1_000),
                  sourceEstimatedUSD: 9.99, nativeIdentity: "openai:resp_api_only"),
            // Codex custom API provider record (MUST be EXCLUDED from OpenAI subscription window!)
            .init(id: "cx-api", at: now.addingTimeInterval(-600), agent: "Codex", provider: "custom-gateway",
                  model: "custom-m", sessionID: "cx-s2",
                  counts: .init(input: 4_000, cached: 0, write: 0, output: 1_000),
                  listPriceUSD: 4.00)
        ]

        let report = AIUsageAnalytics.makeReport(records, days: 7, now: now, calendar: calendar)
        let quota = AIUsageSnapshot(providers: [
            .init(id: "codex", name: "Codex", provider: .openAI, observed: now, windows: [
                .init(id: "week", label: "7d", minutes: 10_080, remaining: 60, resets: now.addingTimeInterval(3 * 86_400))
            ], cards: 1, cardExpiry: nil, hasError: false)
        ])
        let discovery = AIAgentDiscovery.Report(findings: [
            .init(agent: .codex, presence: .installed, quota: .ready, session: .ready),
            .init(agent: .pi, presence: .localRecords, quota: .notSupported, session: .ready)
        ], snapshot: quota, sessions: [], refreshedAt: now)

        let histories = report.recentQuotaWindows(using: discovery, windowCount: 3)
        let openAIHistory = try XCTUnwrap(histories.first)
        XCTAssertEqual(openAIHistory.provider, .openAI)
        XCTAssertEqual(openAIHistory.contributingAgents, ["Codex", "Pi"])
        let current = try XCTUnwrap(openAIHistory.periods.first(where: { $0.offset == 0 }))
        XCTAssertEqual(current.totals.recordCount, 2)
        XCTAssertEqual(current.totals.tokens, 3_700)
        XCTAssertEqual(current.totals.estimatedUSD ?? -1, 1.50, accuracy: 0.0001)
    }

    func testCanonicalProviderGroupingAndMultiAgentBreakdown() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let records: [AIUsageAnalytics.Record] = [
            .init(id: "r1", at: now.addingTimeInterval(-3_600), agent: "Codex", provider: "openai",
                  model: "gpt-6.3-astra", sessionID: "s1",
                  counts: .init(input: 1_000, cached: 0, write: 0, output: 100), listPriceUSD: 1.00),
            .init(id: "r2", at: now.addingTimeInterval(-2_400), agent: "Pi", provider: "openai-codex",
                  model: "gpt-6.1-sol", sessionID: "s2",
                  counts: .init(input: 2_000, cached: 0, write: 0, output: 200), sourceEstimatedUSD: 0.40),
            .init(id: "r3", at: now.addingTimeInterval(-1_200), agent: "Pi", provider: "openai",
                  model: "gpt-6.2-sol", sessionID: "s3",
                  counts: .init(input: 3_000, cached: 0, write: 0, output: 300), sourceEstimatedUSD: 0.80),
            .init(id: "r4", at: now.addingTimeInterval(-600), agent: "Claude Code", provider: "Anthropic",
                  model: "claude-opus-4-6", sessionID: "s4",
                  counts: .init(input: 500, cached: 0, write: 0, output: 100), listPriceUSD: 0.50),
            .init(id: "r5", at: now.addingTimeInterval(-300), agent: "Pi", provider: "anthropic",
                  model: "claude-sonnet-4-6", sessionID: "s5",
                  counts: .init(input: 600, cached: 0, write: 0, output: 100), sourceEstimatedUSD: 0.30)
        ]

        let report = AIUsageAnalytics.makeReport(records, days: 7, now: now, calendar: calendar)
        XCTAssertEqual(report.byProvider.count, 2)

        let openAI = try XCTUnwrap(report.byProvider.first(where: { $0.canonicalProvider == .openAI }))
        XCTAssertEqual(openAI.provider, "OpenAI")
        XCTAssertEqual(openAI.agents, ["Codex", "Pi"])
        XCTAssertEqual(openAI.billingModes, [.subscription, .api])
        XCTAssertEqual(openAI.totals.tokens, 6_600)
        XCTAssertEqual(openAI.totals.estimatedUSD ?? -1, 2.20, accuracy: 0.0001)

        let openAIAgents = report.byAgent.filter { $0.canonicalProvider == .openAI }
        XCTAssertEqual(openAIAgents.count, 3)

        let anthropic = try XCTUnwrap(report.byProvider.first(where: { $0.canonicalProvider == .anthropic }))
        XCTAssertEqual(anthropic.agents, ["Claude Code", "Pi"])
        XCTAssertEqual(anthropic.totals.recordCount, 2)
    }

    func testAISessionStatSeparatesAgentAndProvider() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("session-split-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let piURL = dir.appendingPathComponent("2026-12-19_pi-split.jsonl")
        let piData = [
            #"{"type":"session","version":3,"id":"pi-split"}"#,
            #"{"type":"message","id":"m1","timestamp":"2026-12-19T01:00:00Z","message":{"role":"assistant","provider":"openai-codex","model":"gpt-6.1-sol","usage":{"input":10,"output":5,"cacheRead":0,"cacheWrite":0,"totalTokens":15,"cost":{"total":0.02}}}}"#,
            ""
        ].joined(separator: "\n")
        try Data(piData.utf8).write(to: piURL)
        let piStat = try XCTUnwrap(UsageSessions.read(from: piURL).first)
        XCTAssertEqual(piStat.agent, "Pi")
        XCTAssertEqual(piStat.provider, "OpenAI")
        XCTAssertEqual(piStat.canonicalProvider, .openAI)
        XCTAssertEqual(piStat.id, "Pi:openai:pi-split")

        let multiURL = dir.appendingPathComponent("2026-12-19_pi-multi.jsonl")
        let multiData = [
            #"{"type":"session","version":3,"id":"pi-multi"}"#,
            #"{"type":"message","id":"m1","timestamp":"2026-12-19T01:00:00Z","message":{"role":"assistant","provider":"openai-codex","model":"gpt-6.1-sol","usage":{"totalTokens":10,"cost":{"total":0.01}}}}"#,
            #"{"type":"message","id":"m2","timestamp":"2026-12-19T01:01:00Z","message":{"role":"assistant","provider":"deepseek","model":"deepseek-flash","usage":{"totalTokens":20,"cost":{"total":0.02}}}}"#,
            ""
        ].joined(separator: "\n")
        try Data(multiData.utf8).write(to: multiURL)
        let multiStat = try XCTUnwrap(UsageSessions.read(from: multiURL).first)
        XCTAssertEqual(multiStat.agent, "Pi")
        XCTAssertEqual(multiStat.provider, "DeepSeek, OpenAI")
        XCTAssertEqual(multiStat.totalTokens, 30)
    }

    func testQuotaFormattingRemainingBarsResetTimesAndResetCards() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let soon = now.addingTimeInterval(2 * 3600 + 15 * 60)
        let later = now.addingTimeInterval(4 * 86_400 + 6 * 3600)
        let past = now.addingTimeInterval(-600)

        let healthy = AIUsageSnapshot.Window(id: "5h", label: "5h", minutes: 300, remaining: 72, resets: soon)
        XCTAssertEqual(AIQuotaFormatting.remainingFraction(for: healthy, now: now) ?? -1, 0.72, accuracy: 0.0001)
        XCTAssertEqual(AIQuotaFormatting.severity(for: healthy, now: now), .healthy)
        XCTAssertEqual(AIQuotaFormatting.shortWindowLabel(for: healthy), "5h")

        let warning = AIUsageSnapshot.Window(id: "w", label: "7d", minutes: 10_080, remaining: 28, resets: later)
        XCTAssertEqual(AIQuotaFormatting.severity(for: warning, now: now), .warning)
        XCTAssertEqual(AIQuotaFormatting.shortWindowLabel(for: warning), "7d")

        let critical = AIUsageSnapshot.Window(id: "c", label: "5h", minutes: 300, remaining: 10, resets: soon)
        XCTAssertEqual(AIQuotaFormatting.severity(for: critical, now: now), .critical)

        let overRange = AIUsageSnapshot.Window(id: "o", label: "5h", minutes: 300, remaining: 140, resets: soon)
        XCTAssertEqual(AIQuotaFormatting.remainingFraction(for: overRange, now: now), 1.0)
        let negative = AIUsageSnapshot.Window(id: "n", label: "5h", minutes: 300, remaining: -5, resets: soon)
        XCTAssertEqual(AIQuotaFormatting.remainingFraction(for: negative, now: now), 0.0)

        let expired = AIUsageSnapshot.Window(id: "e", label: "5h", minutes: 300, remaining: 40, resets: past)
        XCTAssertNil(AIQuotaFormatting.remainingFraction(for: expired, now: now))
        XCTAssertEqual(AIQuotaFormatting.severity(for: expired, now: now), .unavailable)

        let missing = AIUsageSnapshot.Window(id: "m", label: "5h", minutes: 300, remaining: nil, resets: nil)
        XCTAssertNil(AIQuotaFormatting.remainingFraction(for: missing, now: now))
        XCTAssertTrue(try XCTUnwrap(AIQuotaFormatting.usedText(for: healthy, now: now)).contains("28%"))
        for invalid in [missing, expired, overRange, negative] {
            XCTAssertNil(AIQuotaFormatting.usedText(for: invalid, now: now))
        }
        XCTAssertEqual(AIQuotaFormatting.severity(for: missing, now: now), .unavailable)

        XCTAssertFalse(AIQuotaFormatting.countdownText(until: now.addingTimeInterval(30), now: now).isEmpty)
        XCTAssertTrue(AIQuotaFormatting.countdownText(until: now.addingTimeInterval(15 * 60), now: now).contains("15"))
        XCTAssertTrue(AIQuotaFormatting.countdownText(until: soon, now: now).contains("2"))
        XCTAssertTrue(AIQuotaFormatting.countdownText(until: soon, now: now).contains("15"))
        XCTAssertTrue(AIQuotaFormatting.countdownText(until: later, now: now).contains("4"))
        XCTAssertEqual(AIQuotaFormatting.countdownText(until: past, now: now), "")

        let soonCard = try XCTUnwrap(AIQuotaFormatting.resetCardDisplay(
            cards: 2, expiry: now.addingTimeInterval(18 * 3600),
            now: now, calendar: calendar, locale: Locale(identifier: "en_US")
        ))
        XCTAssertTrue(soonCard.isAvailable)
        XCTAssertTrue(soonCard.isExpiringSoon)
        XCTAssertTrue(soonCard.countText.contains("2"))

        let futureCard = try XCTUnwrap(AIQuotaFormatting.resetCardDisplay(
            cards: 1, expiry: later,
            now: now, calendar: calendar, locale: Locale(identifier: "en_US")
        ))
        XCTAssertTrue(futureCard.isAvailable)
        XCTAssertFalse(futureCard.isExpiringSoon)

        let noExpiry = try XCTUnwrap(AIQuotaFormatting.resetCardDisplay(
            cards: 1, expiry: nil,
            now: now, calendar: calendar, locale: Locale(identifier: "en_US")
        ))
        XCTAssertTrue(noExpiry.isAvailable)
        XCTAssertFalse(noExpiry.isExpiringSoon)

        let zeroCards = try XCTUnwrap(AIQuotaFormatting.resetCardDisplay(
            cards: 0, expiry: nil,
            now: now, calendar: calendar, locale: Locale(identifier: "en_US")
        ))
        XCTAssertFalse(zeroCards.isAvailable)
        XCTAssertFalse(zeroCards.isExpiringSoon)
        XCTAssertTrue(zeroCards.expiryText.contains("0"))

        XCTAssertNil(AIQuotaFormatting.resetCardDisplay(
            cards: nil, expiry: nil,
            now: now, calendar: calendar, locale: Locale(identifier: "en_US")
        ))

        let zeroReply = Data(#"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":4102444800}},"rateLimitResetCredits":{"availableCount":0,"credits":[]}}}"#.utf8)
        let zeroSnapshot = try CodexQuotaClient.decodeReply(zeroReply, observed: now)
        XCTAssertEqual(zeroSnapshot.providers.first?.cards, 0)
        XCTAssertNil(zeroSnapshot.providers.first?.cardExpiry)

        let omittedReply = Data(#"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":4102444800}}}}"#.utf8)
        let omittedSnapshot = try CodexQuotaClient.decodeReply(omittedReply, observed: now)
        XCTAssertNil(omittedSnapshot.providers.first?.cards)
        XCTAssertNil(omittedSnapshot.providers.first?.cardExpiry)
    }

    @MainActor func testResetCardsHiddenForUnsupportedProvidersAndShownForCodex() async throws {
        let suite = "ResetCardVisibilityTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let now = Date.now
        let reset = now.addingTimeInterval(3_600)
        let unsupportedQuota = AIUsageSnapshot(providers: [
            .init(id: "antigravity:gemini", name: "Antigravity · Gemini Models", observed: now, windows: [
                .init(id: "5h", label: "5h", minutes: 300, remaining: 55, resets: reset)
            ], cards: nil, cardExpiry: nil, hasError: false),
            .init(id: "claude-code", name: "Claude Code", observed: now, windows: [
                .init(id: "week", label: "7d", minutes: 10_080, remaining: 40, resets: reset)
            ], cards: nil, cardExpiry: nil, hasError: false)
        ])
        let unsupportedReport = AIAgentDiscovery.Report(findings: [
            .init(agent: .antigravity, presence: .installed, quota: .ready, session: .notSupported),
            .init(agent: .claude, presence: .localRecords, quota: .lastKnown, session: .ready)
        ], snapshot: unsupportedQuota, sessions: [], refreshedAt: now)

        let codexZeroQuota = AIUsageSnapshot(providers: [
            .init(id: "codex", name: "Codex", observed: now, windows: [
                .init(id: "5h", label: "5h", minutes: 300, remaining: 70, resets: reset)
            ], cards: 0, cardExpiry: nil, hasError: false)
        ])
        let codexZeroReport = AIAgentDiscovery.Report(findings: [
            .init(agent: .codex, presence: .installed, quota: .ready, session: .ready)
        ], snapshot: codexZeroQuota, sessions: [], refreshedAt: now)

        func renderAndRead(_ report: AIAgentDiscovery.Report, name: String) async throws -> String {
            let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
            let monitor = Monitor(defaults: defaults, database: db)
            monitor.updateAIQuotaReport(report)
            let view = AIAllowancePanel(compact: true, monitor: monitor)
                .padding(12)
                .defaultAppStorage(defaults)
                .background(Color(nsColor: .windowBackgroundColor))
            let controller = NSHostingController(rootView: view)
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable]
            window.setContentSize(CGSize(width: 420, height: 340))
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            window.alphaValue = 0
            window.orderBack(nil)
            window.display()
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(500))
            return try capture(controller.view, name: name, recognitionLanguages: ["zh-Hans", "en-US"])
                .filter { !$0.isWhitespace }.lowercased()
        }

        let unsupportedText = try await renderAndRead(unsupportedReport, name: "ResetCards-Hidden")
        XCTAssertTrue(unsupportedText.contains("antigravity") && unsupportedText.contains("claude"), unsupportedText)
        XCTAssertFalse(unsupportedText.contains("resetcard"), unsupportedText)
        XCTAssertFalse(unsupportedText.contains("重置卡"), unsupportedText)
        XCTAssertFalse(unsupportedText.contains("notprovidedbysource"), unsupportedText)
        XCTAssertFalse(unsupportedText.contains("当前来源未提供"), unsupportedText)

        let codexText = try await renderAndRead(codexZeroReport, name: "ResetCards-CodexZero")
        XCTAssertTrue(codexText.contains("codex"), codexText)
        XCTAssertTrue(codexText.contains("resetcard") || codexText.contains("重置卡"), codexText)
        XCTAssertTrue(codexText.contains("0"), codexText)
    }

    func testFXRateParsingValidationAndSchedulePersistence() throws {
        let fetchedAt = Date(timeIntervalSince1970: 1_797_660_000)
        let validJSON = Data(#"[{"date":"2026-12-20","base":"USD","quote":"CNY","rate":6.7015},{"date":"2026-12-20","base":"USD","quote":"EUR","rate":0.93365},{"date":"2026-12-20","base":"USD","quote":"GBP","rate":0.78147},{"date":"2026-12-20","base":"USD","quote":"JPY","rate":161.66}]"#.utf8)
        let snapshot = try FXRateService.parseFrankfurterV2(validJSON, fetchedAt: fetchedAt)
        XCTAssertEqual(snapshot.base, "USD")
        XCTAssertEqual(snapshot.source, "Frankfurter")
        XCTAssertEqual(snapshot.rateDate, "2026-12-20")
        XCTAssertEqual(snapshot.fetchedAt, fetchedAt)
        XCTAssertFalse(snapshot.isStaticFallback)
        XCTAssertEqual(snapshot.rate(for: .usd), 1.0)
        XCTAssertEqual(snapshot.rate(for: .cny) ?? -1, 6.7015, accuracy: 0.000_01)
        XCTAssertEqual(snapshot.rate(for: .eur) ?? -1, 0.93365, accuracy: 0.000_01)
        XCTAssertEqual(snapshot.rate(for: .gbp) ?? -1, 0.78147, accuracy: 0.000_01)
        XCTAssertEqual(snapshot.rate(for: .jpy) ?? -1, 161.66, accuracy: 0.000_01)

        XCTAssertEqual(AICurrency.cny.convert(usd: 10, using: snapshot), 67.015, accuracy: 0.000_1)
        XCTAssertEqual(AICurrency.cny.rateText(in: snapshot), "6.7015")
        XCTAssertEqual(AICurrency.eur.rateText(in: snapshot), "0.9336")
        XCTAssertEqual(AICurrency.jpy.rateText(in: snapshot), "161.66")
        XCTAssertEqual(AICurrency.cny.rateText(in: .staticFallback), "7.25")
        XCTAssertEqual(AICurrency.jpy.rateText(in: .staticFallback), "154")
        XCTAssertTrue(AICurrency.cny.format(usd: 10, using: snapshot, locale: Locale(identifier: "en_US")).contains("67.02"))
        XCTAssertTrue(AICurrency.cny.format(usd: 10, using: .staticFallback, locale: Locale(identifier: "en_US")).contains("72.50"))

        let invalidPayloads = [
            Data(#"[]"#.utf8),
            Data(#"not-json"#.utf8),
            Data(#"[{"date":"2026-12-20","base":"USD","quote":"CNY","rate":6.7}]"#.utf8),
            Data(#"[{"date":"2026-12-20","base":"EUR","quote":"CNY","rate":6.7},{"date":"2026-12-20","base":"USD","quote":"EUR","rate":0.93},{"date":"2026-12-20","base":"USD","quote":"GBP","rate":0.78},{"date":"2026-12-20","base":"USD","quote":"JPY","rate":161.66}]"#.utf8),
            Data(#"[{"date":"2026-12-20","base":"USD","quote":"CNY","rate":0},{"date":"2026-12-20","base":"USD","quote":"EUR","rate":0.93},{"date":"2026-12-20","base":"USD","quote":"GBP","rate":0.78},{"date":"2026-12-20","base":"USD","quote":"JPY","rate":161.66}]"#.utf8)
        ]
        for payload in invalidPayloads {
            XCTAssertThrowsError(try FXRateService.parseFrankfurterV2(payload, fetchedAt: fetchedAt))
        }

        let suite = "FXScheduleTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(FXRefreshSchedule.restored(from: defaults), .daily)
        XCTAssertEqual(FXRefreshSchedule.daily.ttl, 86_400)
        XCTAssertEqual(FXRefreshSchedule.weekly.ttl, 7 * 86_400)
        FXRefreshSchedule.weekly.persist(to: defaults)
        XCTAssertEqual(FXRefreshSchedule.restored(from: defaults), .weekly)
        defaults.set("monthly", forKey: FXRefreshSchedule.storageKey)
        XCTAssertEqual(FXRefreshSchedule.restored(from: defaults), .daily)
    }

    func testFXRateServiceDailyWeeklyTTLFallbackAndAntiSpam() async throws {
        let testID = "FXServiceTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: testID))
        defer {
            defaults.removePersistentDomain(forName: testID)
            MockFXURLProtocol.unregister(id: testID)
        }

        let clock = Mutex(Date(timeIntervalSince1970: 1_797_660_000))
        let requestCount = Mutex(0)
        let responseMode = Mutex<MockFXMode>(.success(cny: 6.7015, date: "2026-12-20"))

        MockFXURLProtocol.register(id: testID) { request in
            requestCount.withLock { $0 += 1 }
            let mode = responseMode.withLock { $0 }
            let url = request.url ?? FXRateService.endpoint
            switch mode {
            case .success(let cny, let date):
                try? Thread.sleep(forTimeInterval: 0.05)
                let body = """
                [{"date":"\(date)","base":"USD","quote":"CNY","rate":\(cny)},\
                {"date":"\(date)","base":"USD","quote":"EUR","rate":0.93365},\
                {"date":"\(date)","base":"USD","quote":"GBP","rate":0.78147},\
                {"date":"\(date)","base":"USD","quote":"JPY","rate":161.66}]
                """
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (response, Data(body.utf8))
            case .httpError(let code):
                let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (response, Data("error".utf8))
            }
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockFXURLProtocol.self]
        configuration.httpAdditionalHeaders = [MockFXURLProtocol.headerName: testID]
        let session = URLSession(configuration: configuration)
        let service = FXRateService(
            session: session,
            defaultsSuiteName: testID,
            failureCooldown: 300,
            now: { clock.withLock { $0 } }
        )

        // 1. USD makes zero network requests.
        let usdStatus = await service.refreshIfNeeded(currency: .usd, schedule: .daily)
        XCTAssertEqual(requestCount.withLock { $0 }, 0)
        XCTAssertTrue(usdStatus.snapshot.isStaticFallback)

        // 2. First non-USD fetch populates persisted cache.
        let first = await service.refreshIfNeeded(currency: .cny, schedule: .daily)
        XCTAssertEqual(requestCount.withLock { $0 }, 1)
        XCTAssertFalse(first.snapshot.isStaticFallback)
        XCTAssertFalse(first.lastFetchFailed)
        XCTAssertEqual(first.snapshot.rate(for: .cny) ?? -1, 6.7015, accuracy: 0.000_01)
        XCTAssertNotNil(FXRateCache.load(from: defaults).snapshot)

        // 3. Switching currency within TTL reuses cached snapshot without fetching.
        let eur = await service.refreshIfNeeded(currency: .eur, schedule: .daily)
        XCTAssertEqual(requestCount.withLock { $0 }, 1)
        XCTAssertEqual(eur.snapshot.rate(for: .eur) ?? -1, 0.93365, accuracy: 0.000_01)

        // 4. Advance +25h: weekly stays fresh, daily refreshes.
        clock.withLock { $0 = $0.addingTimeInterval(25 * 3600) }
        let weeklyFresh = await service.refreshIfNeeded(currency: .cny, schedule: .weekly)
        XCTAssertEqual(requestCount.withLock { $0 }, 1)
        XCTAssertFalse(weeklyFresh.isStaleCache)

        responseMode.withLock { $0 = .success(cny: 6.81, date: "2026-12-21") }
        let dailyRefreshed = await service.refreshIfNeeded(currency: .cny, schedule: .daily)
        XCTAssertEqual(requestCount.withLock { $0 }, 2)
        XCTAssertEqual(dailyRefreshed.snapshot.rate(for: .cny) ?? -1, 6.81, accuracy: 0.000_01)

        // 5. Advance +8d: weekly expires and refreshes.
        clock.withLock { $0 = $0.addingTimeInterval(8 * 86_400) }
        responseMode.withLock { $0 = .success(cny: 6.92, date: "2026-12-29") }
        let weeklyExpired = await service.refreshIfNeeded(currency: .cny, schedule: .weekly)
        XCTAssertEqual(requestCount.withLock { $0 }, 3)
        XCTAssertEqual(weeklyExpired.snapshot.rate(for: .cny) ?? -1, 6.92, accuracy: 0.000_01)

        // 6. Concurrent calls coalesce into a single network request.
        clock.withLock { $0 = $0.addingTimeInterval(2 * 86_400) }
        responseMode.withLock { $0 = .success(cny: 6.95, date: "2026-12-31") }
        async let concurrentA = service.refreshIfNeeded(currency: .cny, schedule: .daily)
        async let concurrentB = service.refreshIfNeeded(currency: .eur, schedule: .daily)
        let (resultA, resultB) = await (concurrentA, concurrentB)
        XCTAssertEqual(requestCount.withLock { $0 }, 4)
        XCTAssertEqual(resultA.snapshot.rate(for: .cny) ?? -1, 6.95, accuracy: 0.000_01)
        XCTAssertEqual(resultB.snapshot.rate(for: .cny) ?? -1, 6.95, accuracy: 0.000_01)

        // 7. Offline failure on expired cache keeps prior cached snapshot and marks stale.
        clock.withLock { $0 = $0.addingTimeInterval(2 * 86_400) }
        let beforeRefresh = await service.cachedStatus(schedule: .daily)
        XCTAssertTrue(beforeRefresh.isStaleCache)
        XCTAssertEqual(beforeRefresh.snapshot, resultA.snapshot)
        XCTAssertEqual(requestCount.withLock { $0 }, 4)
        responseMode.withLock { $0 = .httpError(503) }
        let staleFallback = await service.refreshIfNeeded(currency: .cny, schedule: .daily)
        XCTAssertEqual(requestCount.withLock { $0 }, 5)
        XCTAssertFalse(staleFallback.snapshot.isStaticFallback)
        XCTAssertTrue(staleFallback.isStaleCache)
        XCTAssertTrue(staleFallback.lastFetchFailed)
        XCTAssertEqual(staleFallback.snapshot.rate(for: .cny) ?? -1, 6.95, accuracy: 0.000_01)

        // Immediate retry within failure cooldown makes zero requests.
        let cooledDown = await service.refreshIfNeeded(currency: .cny, schedule: .daily)
        XCTAssertEqual(requestCount.withLock { $0 }, 5)
        XCTAssertTrue(cooledDown.lastFetchFailed)
        XCTAssertTrue(cooledDown.isStaleCache)

        // Manual force refresh bypasses cooldown.
        responseMode.withLock { $0 = .success(cny: 7.01, date: "2027-01-02") }
        let forced = await service.refreshIfNeeded(currency: .cny, schedule: .daily, force: true)
        XCTAssertEqual(requestCount.withLock { $0 }, 6)
        XCTAssertFalse(forced.lastFetchFailed)
        XCTAssertFalse(forced.isStaleCache)
        XCTAssertEqual(forced.snapshot.rate(for: .cny) ?? -1, 7.01, accuracy: 0.000_01)

        // 8. Corrupt cache falls back cleanly to static reference on offline error.
        defaults.set(Data("{corrupt".utf8), forKey: FXRateCache.storageKey)
        XCTAssertNil(FXRateCache.load(from: defaults).snapshot)
        responseMode.withLock { $0 = .httpError(503) }
        let staticFallback = await service.refreshIfNeeded(currency: .cny, schedule: .daily)
        XCTAssertEqual(requestCount.withLock { $0 }, 7)
        XCTAssertTrue(staticFallback.snapshot.isStaticFallback)
        XCTAssertTrue(staticFallback.lastFetchFailed)
        XCTAssertFalse(staticFallback.isStaleCache)
        XCTAssertEqual(staticFallback.snapshot.rateDate, AICurrency.referenceRateDate)
    }

    func testCurrencyConversionFormattingAndPersistence() throws {
        XCTAssertEqual(AICurrency.defaultCurrency, .usd)
        XCTAssertEqual(AICurrency.usd.symbol, "$")
        XCTAssertEqual(AICurrency.usd.convert(usd: 10), 10, accuracy: 0.0001)
        XCTAssertEqual(AICurrency.cny.convert(usd: 10), 72.5, accuracy: 0.0001)
        XCTAssertEqual(AICurrency.eur.convert(usd: 10), 9.2, accuracy: 0.0001)
        XCTAssertEqual(AICurrency.jpy.convert(usd: 10), 1540, accuracy: 0.0001)
        XCTAssertEqual(AICurrency.gbp.convert(usd: 10), 7.9, accuracy: 0.0001)
        XCTAssertEqual(AICurrency.usd.format(usd: nil, locale: Locale(identifier: "en_US")), "—")
        XCTAssertEqual(AICurrency.cny.format(usd: nil, locale: Locale(identifier: "en_US")), "—")
        XCTAssertTrue(AICurrency.usd.format(usd: 25.0, locale: Locale(identifier: "en_US")).contains("25.00"))
        XCTAssertTrue(AICurrency.cny.format(usd: 10.0, locale: Locale(identifier: "en_US")).contains("72.50"))
        XCTAssertTrue(AICurrency.jpy.format(usd: 10.0, locale: Locale(identifier: "en_US")).contains("1,540"))

        let suite = "CurrencyPersistenceTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AICurrency.restored(from: defaults), .usd)
        AICurrency.eur.persist(to: defaults)
        XCTAssertEqual(AICurrency.restored(from: defaults), .eur)
        defaults.set("INVALID", forKey: AICurrency.storageKey)
        XCTAssertEqual(AICurrency.restored(from: defaults), .usd)
    }

    func testAnalyticsPerProviderAndPerSessionBreakdownAndSorting() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let records: [AIUsageAnalytics.Record] = [
            .init(id: "r1", at: now.addingTimeInterval(-3600), agent: "Codex", provider: "OpenAI",
                  model: "gpt-6.3-astra", project: "Coronagraph", projectID: "p1", sessionID: "shared-id",
                  tier: "fast", counts: .init(input: 1000, cached: 500, write: 0, output: 200, reasoning: 80),
                  listPriceUSD: 0.42),
            .init(id: "r2", at: now.addingTimeInterval(-1800), agent: "Codex", provider: "OpenAI",
                  model: "gpt-6.2-sol", project: "Coronagraph", projectID: "p1", sessionID: "shared-id",
                  tier: "standard", counts: .init(input: 400, cached: 100, write: 0, output: 100, reasoning: 0),
                  listPriceUSD: 0.08),
            .init(id: "r3", at: now.addingTimeInterval(-900), agent: "Claude Code", provider: "Anthropic",
                  model: "claude-opus-4-6", project: "WebApp", projectID: "p2", sessionID: "shared-id",
                  tier: "standard", counts: .init(input: 300, cached: 200, write: 50, output: 150, reasoning: 0),
                  listPriceUSD: 0.75),
            .init(id: "r4", at: now.addingTimeInterval(-300), agent: "Pi", provider: "openrouter",
                  model: "unknown-model", project: "Scratch", projectID: "p3", sessionID: "pi-session",
                  tier: nil, counts: .init(input: 5000, cached: 0, write: 0, output: 1000, reasoning: 0),
                  sourceEstimatedUSD: nil)
        ]
        let report = AIUsageAnalytics.makeReport(records, days: 7, now: now, calendar: calendar)
        XCTAssertEqual(report.byProvider.count, 3)
        // Identical session IDs under different providers remain distinct.
        XCTAssertEqual(report.bySession.count, 3)

        let openAISession = report.bySession.first { $0.provider == "OpenAI" && $0.sessionID == "shared-id" }
        XCTAssertEqual(openAISession?.project, "Coronagraph")
        XCTAssertNil(openAISession?.model)
        XCTAssertEqual(openAISession?.models, ["gpt-6.2-sol", "gpt-6.3-astra"])
        XCTAssertEqual(openAISession?.lastActiveAt, now.addingTimeInterval(-1800))
        XCTAssertEqual(openAISession?.totals.reasoningTokens, 80)

        let anthropicSession = report.bySession.first { $0.provider == "Anthropic" }
        XCTAssertEqual(anthropicSession?.model, "claude-opus-4-6")
        XCTAssertEqual(anthropicSession?.totals.cacheWriteTokens, 50)

        let piSession = report.bySession.first { $0.canonicalProvider == .openRouter }
        XCTAssertEqual(piSession?.provider, "OpenRouter")
        XCTAssertNil(piSession?.totals.estimatedUSD)
        XCTAssertEqual(piSession?.totals.unpricedRecords, 1)

        XCTAssertEqual(AIUsageSortOrder.tokens.sort(report.bySession).first?.provider, "OpenRouter")
        XCTAssertEqual(AIUsageSortOrder.cost.sort(report.bySession).first?.provider, "Anthropic")
        XCTAssertEqual(AIUsageSortOrder.recent.sort(report.bySession).first?.provider, "OpenRouter")
    }

    func testAIMenuBarFormattingSlotsCountdownsAndFallbacks() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(AIMenuBarFormatting.compactCountdown(until: nil, now: now), "--")
        XCTAssertEqual(AIMenuBarFormatting.compactCountdown(until: now.addingTimeInterval(-10), now: now), "--")
        XCTAssertEqual(AIMenuBarFormatting.compactCountdown(until: now, now: now), "--")
        XCTAssertEqual(AIMenuBarFormatting.compactCountdown(until: now.addingTimeInterval(30), now: now), "<1m")
        XCTAssertEqual(AIMenuBarFormatting.compactCountdown(until: now.addingTimeInterval(44 * 60), now: now), "44m")
        XCTAssertEqual(AIMenuBarFormatting.compactCountdown(until: now.addingTimeInterval(2 * 3600), now: now), "2h")
        XCTAssertEqual(AIMenuBarFormatting.compactCountdown(until: now.addingTimeInterval(2 * 3600 + 34 * 60), now: now), "2h34m")
        XCTAssertEqual(AIMenuBarFormatting.compactCountdown(until: now.addingTimeInterval(2 * 86_400), now: now), "2d")
        XCTAssertEqual(AIMenuBarFormatting.compactCountdown(until: now.addingTimeInterval(3 * 86_400 + 11 * 3600), now: now), "3d11h")

        let disabled = AIMenuBarFormatting.readout(from: nil, configuration: .init(), enabled: false, now: now)
        XCTAssertNil(disabled.provider)
        XCTAssertEqual(disabled.topText, "--")
        XCTAssertEqual(disabled.bottomText, "--")
        XCTAssertFalse(disabled.hasData)

        let loading = AIMenuBarFormatting.readout(from: nil, configuration: .init(), enabled: true, now: now)
        XCTAssertNil(loading.provider)
        XCTAssertEqual(loading.topText, "--")
        XCTAssertEqual(loading.bottomText, "--")
        XCTAssertFalse(loading.hasData)

        XCTAssertEqual(AIProviderGlyph.forProvider(.openAI), .openAI)
        XCTAssertEqual(AIProviderGlyph.forProvider(.anthropic), .anthropic)
        XCTAssertEqual(AIProviderGlyph.forProvider(.antigravity), .antigravity)
        XCTAssertEqual(AIProviderGlyph.forProvider(.openCodeGo), .openCodeGo)
        XCTAssertEqual(AIProviderGlyph.forProvider(.deepSeek), .deepSeek)
        XCTAssertEqual(AIProviderGlyph.forProvider(.google), .google)
        XCTAssertEqual(AIProviderGlyph.forProvider(.xAI), .xAI)
        XCTAssertEqual(AIProviderGlyph.forProvider(.mistral), .mistral)
        XCTAssertEqual(AIProviderGlyph.forProvider(.groq), .groq)
        XCTAssertEqual(AIProviderGlyph.forProvider(.openRouter), .openRouter)
        XCTAssertEqual(AIProviderGlyph.forProvider(.together), .together)
        XCTAssertEqual(AIProviderGlyph.forProvider(nil), .fallback)
        XCTAssertEqual(AIProviderGlyph.forProvider(.custom("provider")), .fallback)

        let snapshot = AIUsageSnapshot(providers: [
            .init(id: "codex", name: "Codex", provider: .openAI, observed: now, windows: [
                .init(id: "5h", label: "5h", minutes: 300, remaining: 72, resets: now.addingTimeInterval(2 * 3600 + 34 * 60)),
                .init(id: "week", label: "7d", minutes: 10_080, remaining: 42, resets: now.addingTimeInterval(3 * 86_400 + 11 * 3600))
            ], cards: 1, cardExpiry: nil, hasError: false),
            .init(id: "claude-code", name: "Claude Code", provider: .anthropic, observed: now, windows: [
                .init(id: "5h", label: "5h", minutes: 300, remaining: 25, resets: now.addingTimeInterval(44 * 60)),
                .init(id: "week", label: "7d", minutes: 10_080, remaining: 60, resets: now.addingTimeInterval(4 * 86_400))
            ], cards: nil, cardExpiry: nil, hasError: false),
            .init(id: "antigravity:gemini", name: "Antigravity · Gemini Models", provider: .antigravity, observed: now, windows: [
                .init(id: "expired", label: "5h", minutes: 300, remaining: 5, resets: now.addingTimeInterval(-60))
            ], cards: nil, cardExpiry: nil, hasError: false),
            .init(id: "deepseek", name: "DeepSeek", provider: .deepSeek, observed: now, windows: [
                .init(id: "5h", label: "5h", minutes: 300, remaining: 1, resets: now.addingTimeInterval(300))
            ], cards: nil, cardExpiry: nil, hasError: false)
        ])
        let report = AIAgentDiscovery.Report(findings: [
            .init(agent: .codex, presence: .installed, quota: .ready, session: .ready),
            .init(agent: .claude, presence: .localRecords, quota: .lastKnown, session: .ready),
            .init(agent: .antigravity, presence: .installed, quota: .ready, session: .notSupported),
            .init(agent: .pi, presence: .localRecords, quota: .notSupported, session: .ready)
        ], snapshot: snapshot, sessions: [], refreshedAt: now)

        // Auto picks lowest remaining active subscription window (Anthropic 5h 25%, skipping expired AGY and non-sub DeepSeek).
        let auto = AIMenuBarFormatting.readout(from: report, configuration: .init(), enabled: true, now: now)
        XCTAssertEqual(auto.provider, .anthropic)
        XCTAssertEqual(auto.topText, "25%")
        XCTAssertEqual(auto.bottomText, "44m")
        XCTAssertTrue(auto.hasData)

        let openAIWeekly = AIMenuBarFormatting.readout(
            from: report,
            configuration: .init(provider: .openAI, window: .weekly, topSlot: .remainingPercent, bottomSlot: .resetTime),
            enabled: true,
            now: now
        )
        XCTAssertEqual(openAIWeekly.provider, .openAI)
        XCTAssertEqual(openAIWeekly.topText, "42%")
        XCTAssertEqual(openAIWeekly.bottomText, "3d11h")

        let dualWindows = AIMenuBarFormatting.readout(
            from: report,
            configuration: .init(provider: .openAI, window: .automatic, topSlot: .fiveHourPercent, bottomSlot: .weeklyPercent),
            enabled: true,
            now: now
        )
        XCTAssertEqual(dualWindows.provider, .openAI)
        XCTAssertEqual(dualWindows.topText, "5h 72%")
        XCTAssertEqual(dualWindows.bottomText, "7d 42%")

        let nameAndWindow = AIMenuBarFormatting.readout(
            from: report,
            configuration: .init(provider: .anthropic, window: .fiveHour, topSlot: .providerName, bottomSlot: .windowLabel),
            enabled: true,
            now: now
        )
        XCTAssertEqual(nameAndWindow.provider, .anthropic)
        XCTAssertEqual(nameAndWindow.topText, "Claude")
        XCTAssertEqual(nameAndWindow.bottomText, "5h")

        let expiredOnly = AIMenuBarFormatting.readout(
            from: report,
            configuration: .init(provider: .antigravity, window: .fiveHour, topSlot: .remainingPercent, bottomSlot: .resetTime),
            enabled: true,
            now: now
        )
        XCTAssertNil(expiredOnly.provider)
        XCTAssertEqual(expiredOnly.topText, "--")
        XCTAssertEqual(expiredOnly.bottomText, "--")
        XCTAssertFalse(expiredOnly.hasData)

        // When Antigravity has the lowest active remaining window, .automatic and explicit mode both resolve .antigravity.
        let agySnapshot = AIUsageSnapshot(providers: [
            .init(id: "codex", name: "Codex", provider: .openAI, observed: now, windows: [
                .init(id: "5h", label: "5h", minutes: 300, remaining: 60, resets: now.addingTimeInterval(2 * 3600))
            ], cards: nil, cardExpiry: nil, hasError: false),
            .init(id: "antigravity:gemini", name: "Antigravity · Gemini Models", provider: .antigravity, observed: now, windows: [
                .init(id: "5h", label: "5h", minutes: 300, remaining: 18, resets: now.addingTimeInterval(71 * 60))
            ], cards: nil, cardExpiry: nil, hasError: false)
        ])
        let agyReport = AIAgentDiscovery.Report(findings: [
            .init(agent: .codex, presence: .installed, quota: .ready, session: .ready),
            .init(agent: .antigravity, presence: .installed, quota: .ready, session: .notSupported)
        ], snapshot: agySnapshot, sessions: [], refreshedAt: now)
        let agyAuto = AIMenuBarFormatting.readout(from: agyReport, configuration: .init(), enabled: true, now: now)
        XCTAssertEqual(agyAuto.provider, .antigravity)
        XCTAssertEqual(agyAuto.topText, "18%")
        XCTAssertEqual(agyAuto.bottomText, "1h11m")
        let agyExplicit = AIMenuBarFormatting.readout(
            from: agyReport,
            configuration: .init(provider: .antigravity, window: .fiveHour, topSlot: .remainingPercent, bottomSlot: .resetTime),
            enabled: true,
            now: now
        )
        XCTAssertEqual(agyExplicit.provider, .antigravity)
        XCTAssertEqual(agyExplicit.topText, "18%")
    }

    func testAIMenuBarExplicitWeeklyWindowIsConsistentAcrossPinnedProviders() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func bucket(_ id: String, _ name: String, _ provider: AIProvider,
                    weekly: Double, fiveHour: Double) -> AIUsageSnapshot.Provider {
            .init(id: id, name: name, provider: provider, observed: now, windows: [
                .init(id: "weekly", label: "7d", minutes: 10_080, remaining: weekly,
                      resets: now.addingTimeInterval(4 * 86_400)),
                .init(id: "5h", label: "5h", minutes: 300, remaining: fiveHour,
                      resets: now.addingTimeInterval(5 * 3600))
            ], cards: nil, cardExpiry: nil, hasError: false)
        }
        let go = AIUsageSnapshot.Provider(id: "opencode-go", name: "OpenCode Go", provider: .openCodeGo,
            observed: now, windows: [
                .init(id: "rolling", label: "rolling", minutes: 300, remaining: 75,
                      resets: now.addingTimeInterval(5 * 3600)),
                .init(id: "weekly", label: "weekly", minutes: 10_080, remaining: 62,
                      resets: now.addingTimeInterval(4 * 86_400)),
                .init(id: "monthly", label: "monthly", minutes: nil, remaining: 90,
                      resets: now.addingTimeInterval(20 * 86_400))
            ], cards: nil, cardExpiry: nil, hasError: false)
        let report = AIAgentDiscovery.Report(findings: [], snapshot: .init(providers: [
            bucket("antigravity:Gemini Models", "Antigravity · Gemini Models", .antigravity, weekly: 96, fiveHour: 50),
            bucket("antigravity:Claude and GPT models", "Antigravity · Claude and GPT models", .antigravity,
                   weekly: 52, fiveHour: 100),
            bucket("codex", "Codex", .openAI, weekly: 70, fiveHour: 90)
        ]), sessions: [], refreshedAt: now, accounts: .init(openCodeGo: .success(go), deepSeek: nil))

        let configurations: [(AIMenuBarConfiguration, String)] = [
            (.init(provider: .antigravity, window: .weekly, topSlot: .remainingPercent, bottomSlot: .resetTime,
                   bucketID: "antigravity:Gemini Models"), "96%"),
            (.init(provider: .antigravity, window: .weekly, topSlot: .remainingPercent, bottomSlot: .resetTime,
                   bucketID: "antigravity:Claude and GPT models"), "52%"),
            (.init(provider: .openCodeGo, window: .weekly, topSlot: .remainingPercent, bottomSlot: .resetTime), "62%"),
            (.init(provider: .openAI, window: .weekly, topSlot: .remainingPercent, bottomSlot: .resetTime), "70%")
        ]
        for (configuration, percent) in configurations {
            let readout = AIMenuBarFormatting.readout(from: report, configuration: configuration,
                                                      enabled: true, now: now)
            XCTAssertEqual(readout.topText, percent)
            XCTAssertEqual(readout.bottomText, "4d")
            XCTAssertTrue(readout.accessibilitySummary.contains("7d"), readout.accessibilitySummary)
        }

        let auto = AIMenuBarFormatting.readout(
            from: report,
            configuration: .init(provider: .antigravity, window: .automatic,
                                 topSlot: .remainingPercent, bottomSlot: .resetTime,
                                 bucketID: "antigravity:Gemini Models"),
            enabled: true, now: now
        )
        XCTAssertEqual(auto.topText, "50%")
        XCTAssertEqual(auto.bottomText, "5h")
    }

    private func quotaFixture(at now: Date, codex: Double = 72) -> AIAgentDiscovery.Report {
        func bucket(_ id: String, _ name: String, _ remaining: Double, _ minutes: Int) -> AIUsageSnapshot.Provider {
            let observed = now.addingTimeInterval(id == "claude-code" ? -3_900 : -120)
            let window = AIUsageSnapshot.Window(id: "5h", label: "5h", minutes: 300, remaining: remaining,
                                                resets: now.addingTimeInterval(Double(minutes * 60)))
            return .init(id: id, name: name, observed: observed, windows: [window],
                         cards: id == "codex" ? 2 : nil, cardExpiry: id == "codex" ? now.addingTimeInterval(86_400) : nil,
                         hasError: false)
        }
        return .init(findings: [
            .init(agent: .codex, presence: .installed, quota: .ready, session: .ready),
            .init(agent: .antigravity, presence: .installed, quota: .ready, session: .notSupported),
            .init(agent: .claude, presence: .localRecords, quota: .lastKnown, session: .ready)
        ], snapshot: .init(providers: [
            bucket("codex", "Codex", codex, 155),
            bucket("antigravity:Gemini Models", "Antigravity · Gemini Models", 28, 72),
            bucket("antigravity:Claude Models", "Antigravity · Claude Models", 16, 97),
            bucket("claude-code", "Claude Code", 11, 45)
        ]), sessions: [], refreshedAt: now)
    }

    @MainActor func testQuotaCacheContainsOnlyQuotaFieldsAndSurvivesTransientFailure() throws {
        let suite = "QuotaCache." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let now = Date.now
        let report = quotaFixture(at: now)
        let session = AISessionStat(agent: "Codex", provider: "OpenAI", sessionID: "private-session", totalTokens: 987654321,
                                    updatedAt: now, model: "private-model", tokenMetricLabel: "private-text", estimatedSessionCostUSD: 123)
        let other = AIUsageSnapshot.Provider(id: "private-api", name: "private-key", provider: .custom("private-provider"),
                                             observed: now, windows: [], cards: nil, cardExpiry: nil, hasError: false)
        let monitor = Monitor(defaults: defaults, database: db)
        monitor.updateAIQuotaReport(.init(findings: report.findings, snapshot: .init(providers: report.snapshot.providers + [other]),
                                          sessions: [session], refreshedAt: now))
        let bytes = try XCTUnwrap(defaults.data(forKey: AIQuotaSnapshotCache.defaultsKey))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["refreshedAt", "groups"])
        let groups = try XCTUnwrap(json["groups"] as? [[String: Any]])
        XCTAssertEqual(groups.count, 3)
        for group in groups {
            XCTAssertEqual(Set(group.keys), ["agent", "state", "buckets"])
            for bucket in try XCTUnwrap(group["buckets"] as? [[String: Any]]) {
                XCTAssertTrue(Set(bucket.keys).isSubset(of: ["id", "name", "observed", "windows", "cards", "cardExpiry", "hasError"]))
                for window in try XCTUnwrap(bucket["windows"] as? [[String: Any]]) {
                    XCTAssertEqual(Set(window.keys), ["id", "label", "minutes", "remaining", "resets"])
                }
            }
        }
        let payload = String(decoding: bytes, as: UTF8.self)
        XCTAssertFalse(payload.contains("private-"))
        XCTAssertFalse(payload.contains("987654321"))
        let restored = Monitor(defaults: defaults, database: db)
        let cached = try XCTUnwrap(restored.aiQuotaReport)
        XCTAssertTrue(cached.sessions.isEmpty)
        XCTAssertEqual(cached.refreshedAt, now)
        XCTAssertEqual(cached.subscriptionQuotaProviders.map(\.id), report.snapshot.providers.map(\.id))
        XCTAssertEqual(cached.snapshot.providers.first?.cards, 2)
        XCTAssertEqual(cached.snapshot.providers.first?.cardExpiry, now.addingTimeInterval(86_400))
        XCTAssertEqual(restored.aiMenuBarReadout(now: now), monitor.aiMenuBarReadout(now: now))

        for state in [AIAgentDiscovery.QuotaState.timedOut, .unavailable, .signInRequired] {
            restored.updateAIQuotaReport(.init(findings: [.init(agent: .codex, presence: .installed, quota: state, session: .ready)],
                                               snapshot: .init(providers: []), sessions: [], refreshedAt: .now))
            XCTAssertEqual(restored.aiQuotaReport?.subscriptionQuotaGroups.first?.state, state)
            if state == .signInRequired {
                XCTAssertTrue(restored.aiQuotaReport?.snapshot.providers.isEmpty == true)
                XCTAssertNil(defaults.data(forKey: AIQuotaSnapshotCache.defaultsKey))
            } else {
                XCTAssertEqual(restored.aiQuotaReport?.snapshot.providers.first?.observed, now.addingTimeInterval(-120))
            }
        }
        defaults.set(Data("bad cache".utf8), forKey: AIQuotaSnapshotCache.defaultsKey)
        XCTAssertNil(Monitor(defaults: defaults, database: db).aiQuotaReport)
    }

    @MainActor func testQuotaPrewarmHiddenMetricAndSilentRefresh() async throws {
        let suite = "QuotaPrewarm." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("off", forKey: "proxyMode")
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let now = Date.now
        AIQuotaSnapshotCache.store(quotaFixture(at: now.addingTimeInterval(-90)), in: defaults)
        let fresh = quotaFixture(at: now, codex: 51)
        let calls = Mutex<[Bool]>([])
        let started = XCTestExpectation(description: "Quota load started")
        let gate = AsyncStream<Void>.makeStream()
        let monitor = Monitor(defaults: defaults, database: db) { enabled, rescan in
            XCTAssertTrue(enabled)
            calls.withLock { $0.append(rescan) }
            if !rescan {
                started.fulfill()
                for await _ in gate.stream {}
            }
            return fresh
        }
        monitor.showMetric(.ai, enabled: false)
        monitor.aiMenuBarProvider = .openAI
        monitor.resume()
        let result = await XCTWaiter.fulfillment(of: [started], timeout: 3)
        XCTAssertEqual(result, .completed)
        XCTAssertFalse(monitor.aiQuotaManualRefreshInProgress)
        XCTAssertEqual(monitor.aiMenuBarReadout(now: now).topText, "72%")
        let join = Task { await monitor.refreshAIQuotaIfStale(now: now) }
        await Task.yield()
        gate.continuation.finish()
        await join.value
        XCTAssertEqual(monitor.aiMenuBarReadout(now: now).topText, "51%")
        await monitor.refreshAIQuotaIfStale(now: now.addingTimeInterval(59))
        XCTAssertEqual(calls.withLock { $0 }, [false])
        await monitor.refreshAIQuota(rescan: true)
        XCTAssertEqual(calls.withLock { $0 }, [false, true])
        monitor.automaticAIUsageEnabled = false
        await monitor.refreshAIQuotaIfStale()
        XCTAssertNil(monitor.aiQuotaReport)
        XCTAssertNil(defaults.data(forKey: AIQuotaSnapshotCache.defaultsKey))
        XCTAssertEqual(calls.withLock { $0 }, [false, true])
        await monitor.finish()
    }

    @MainActor func testQuotaCardSelectionPersistsAndDrivesSettingsAndMenuBar() throws {
        let suite = "QuotaSelection." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let now = Date.now
        let report = quotaFixture(at: now)
        let monitor = Monitor(defaults: defaults, database: db)
        monitor.updateAIQuotaReport(report)
        let buckets = report.snapshot.providers
        func selected(_ kind: SubscriptionQuotaCard.Selection) -> [String] {
            let readout = monitor.aiMenuBarReadout(now: now)
            return buckets.filter { monitor.aiMenuBarConfiguration.selection(for: $0, readout: readout) == kind }.map(\.id)
        }
        XCTAssertEqual(selected(.active), ["claude-code"])
        var updates: [AIMenuBarReadout] = []
        monitor.updatePlacement = { [weak monitor] in
            if let monitor { updates.append(monitor.aiMenuBarReadout(now: now)) }
        }
        let cases: [(Int, AIMenuBarProviderSource, AIProviderGlyph, String, String)] = [
            (3, .anthropic, .anthropic, "11%", "45m"),
            (0, .openAI, .openAI, "72%", "2h35m"),
            (1, .antigravity, .antigravity, "28%", "1h12m"),
            (2, .antigravity, .antigravity, "16%", "1h37m")
        ]
        for (index, provider, glyph, top, bottom) in cases {
            updates.removeAll()
            let bucket = buckets[index]
            monitor.selectAIMenuBarBucket(bucket)
            XCTAssertEqual(monitor.aiMenuBarProvider, provider)
            XCTAssertEqual(monitor.aiMenuBarConfiguration.bucketID, bucket.id)
            let preview = monitor.aiMenuBarReadout(now: now)
            XCTAssertEqual(updates, [preview])
            XCTAssertEqual(preview.provider, bucket.provider)
            XCTAssertEqual(preview.topText, top)
            XCTAssertEqual(preview.bottomText, bottom)
            XCTAssertEqual(AIProviderGlyph.forProvider(preview.provider), glyph)
            XCTAssertEqual(selected(.pinned), [bucket.id])
            let restored = Monitor(defaults: defaults, database: db)
            XCTAssertEqual(restored.aiMenuBarConfiguration, monitor.aiMenuBarConfiguration)
            XCTAssertEqual(restored.aiMenuBarReadout(now: now), preview)
        }
        let missingGroup = AIAgentDiscovery.Report(findings: report.findings, snapshot: .init(providers: buckets.filter {
            $0.id != buckets[2].id
        }), sessions: [], refreshedAt: now)
        monitor.updateAIQuotaReport(missingGroup)
        XCTAssertFalse(monitor.aiMenuBarReadout(now: now).hasData)
        XCTAssertNil(monitor.aiMenuBarReadout(now: now).bucketID)
        monitor.updateAIQuotaReport(report)
        XCTAssertEqual(monitor.aiMenuBarReadout(now: now).bucketID, buckets[2].id)
        monitor.aiMenuBarProvider = .automatic
        monitor.aiMenuBarWindow = .weekly
        monitor.aiMenuBarTopSlot = .providerName
        monitor.aiMenuBarBottomSlot = .fiveHourPercent
        XCTAssertEqual(monitor.aiMenuBarReadout(now: now).topText, "Claude")
        XCTAssertEqual(monitor.aiMenuBarReadout(now: now).bottomText, "5h 11%")
        XCTAssertEqual(selected(.active), ["claude-code"])
        monitor.aiMenuBarTopSlot = .fiveHourPercent
        monitor.aiMenuBarBottomSlot = .weeklyPercent
        monitor.selectAIMenuBarBucket(buckets[1])
        XCTAssertEqual(monitor.aiMenuBarReadout(now: now).topText, "5h 28%")
        XCTAssertEqual(monitor.aiMenuBarReadout(now: now).bottomText, "7d --")
        XCTAssertEqual(selected(.pinned), [buckets[1].id])
        monitor.aiMenuBarProvider = .openAI
        XCTAssertNil(monitor.aiMenuBarConfiguration.bucketID)
        XCTAssertEqual(selected(.pinned), ["codex"])
        monitor.aiMenuBarWindow = .automatic
        monitor.aiMenuBarProvider = .antigravity
        XCTAssertEqual(selected(.pinned), [buckets[2].id])
        monitor.selectAIMenuBarBucket(buckets[1])
        monitor.aiMenuBarProvider = .automatic
        XCTAssertNil(defaults.string(forKey: "aiMenuBarBucket"))
        XCTAssertEqual(selected(.active), ["claude-code"])
        XCTAssertTrue(selected(.pinned).isEmpty)
    }

    @MainActor func testWarmQuotaPopoverFirstFrameAndCardActivation() async throws {
        let suite = "QuotaFirstFrame." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let report = quotaFixture(at: .now)
        AIQuotaSnapshotCache.store(report, in: defaults)
        let monitor = Monitor(defaults: defaults, database: db) { _, _ in
            XCTFail("A warm panel must not start detection")
            return report
        }
        XCTAssertNotNil(monitor.aiQuotaReport)
        let export = ProcessInfo.processInfo.environment["CORONAGRAPH_EXPORT_QUOTA_DIR"]
        func elements(_ node: NSView) -> [NSView] {
            [node] + node.subviews.flatMap(elements)
        }
        func mount(_ appearance: NSAppearance.Name) -> NSWindow {
            monitor.monitorPopoverVisible = true
            monitor.selectPopoverTab(.ai)
            let readout = monitor.aiMenuBarReadout()
            let strip = StatusMetrics(values: [
                StatusValue(metric: .download, text: "1.4 MB/s", battery: nil),
                StatusValue(metric: .upload, text: "320 KB/s", battery: nil),
                StatusValue(metric: .cpu, text: "18%", battery: nil),
                StatusValue(metric: .memory, text: "69%", battery: nil),
                StatusValue(metric: .ai, text: readout.topText, battery: nil, aiReadout: readout)
            ], isNotch: false)
            let view = VStack(spacing: 0) {
                strip.frame(height: 30)
                Divider()
                Dashboard(monitor: monitor, showStatistics: {}, showSettings: {}, quit: {})
            }
            .background(Color(nsColor: .windowBackgroundColor))
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.setContentSize(CGSize(width: Dashboard.size.width, height: Dashboard.size.height + 31))
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.alphaValue = 0
            window.orderBack(nil)
            window.display()
            return window
        }

        monitor.openSettings(.ai)
        let settings = NSWindow(contentViewController: NSHostingController(rootView: StatisticsWindow(monitor: monitor)))
        settings.isReleasedWhenClosed = false
        settings.setContentSize(CGSize(width: 960, height: 760))
        settings.appearance = NSAppearance(named: .aqua)
        settings.alphaValue = 0
        settings.orderBack(nil)
        settings.display()
        defer { settings.close() }

        for (index, slug) in [(0, "openai"), (1, "antigravity"), (2, "antigravity-claude"), (3, "anthropic")] {
            let bucket = report.snapshot.providers[index]
            let window = mount(.aqua)
            defer { window.close() }
            let host = try XCTUnwrap(window.contentView)
            // Vision occasionally reads Codex's leading C as o.
            let text = try capture(host, name: "Warm-" + slug, recognitionLanguages: ["zh-Hans", "en-US"])
                .replacingOccurrences(of: "coaex", with: "codex", options: .caseInsensitive)
            XCTAssertTrue(text.lowercased().contains("codex"), text)
            XCTAssertFalse(text.contains("正在检测") || text.lowercased().contains("detecting"), text)
            let nodes = elements(host)
            XCTAssertFalse(nodes.contains { $0 is NSProgressIndicator })
            // Use the rendered focus areas to target the cards without fixed click coordinates.
            let cardWidth = Dashboard.size.width - 2 * Dashboard.contentInset
            let areas = Set(nodes.filter { $0.bounds.width == cardWidth }
                .map { $0.convert($0.bounds, to: nil).midY }).sorted(by: >)
            XCTAssertEqual(areas.count, 4)
            let point = NSPoint(x: host.bounds.midX, y: try XCTUnwrap(areas.dropFirst(index).first))
            if index == 0 {
                for node in nodes where node.bounds.width == cardWidth && node.convert(node.bounds, to: nil).midY == point.y {
                    guard window.makeFirstResponder(node) else { continue }
                    await Task.yield()
                    window.displayIfNeeded()
                    for key in [NSEvent.EventType.keyDown, .keyUp] {
                        let space = try XCTUnwrap(NSEvent.keyEvent(with: key, location: .zero, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
                        window.sendEvent(space)
                    }
                    await Task.yield()
                    if monitor.aiMenuBarProvider == .openAI { break }
                }
                XCTAssertEqual(monitor.aiMenuBarConfiguration.bucketID, bucket.id)
                monitor.aiMenuBarProvider = .automatic
            }
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let click = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(click)
            }
            await Task.yield()
            let readout = monitor.aiMenuBarReadout()
            XCTAssertEqual(readout.bucketID, bucket.id)
            settings.displayIfNeeded()
            // Vision otherwise reads the capital I in OpenAI as a lowercase L.
            let names = AIMenuBarProviderSource.allCases.compactMap { $0.canonicalProvider?.displayName }
            let preview = try capture(XCTUnwrap(settings.contentView), name: "Preview-" + slug, customWords: names)
                .filter { !$0.isWhitespace }.lowercased()
                .replacingOccurrences(of: "openal", with: "openai")
            XCTAssertTrue(preview.contains(monitor.aiMenuBarProvider.title.lowercased()), preview)
            XCTAssertTrue(preview.contains(readout.topText), preview)
            monitor.selectPopoverTab(.memory)
            monitor.monitorPopoverVisible = false
            guard let export, !export.isEmpty else { continue }
            let directory = URL(fileURLWithPath: export, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (mode, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                let reopened = mount(mode)
                defer { reopened.close() }
                let view = try XCTUnwrap(reopened.contentView)
                let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                reopened.effectiveAppearance.performAsCurrentDrawingAppearance {
                    view.cacheDisplay(in: view.bounds, to: rep)
                }
                let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("\(slug)-\(name).png"))
            }
        }
    }

    @MainActor func testAIMenuBarSettingsPersistenceMigrationAndInWindowSettingsRouting() throws {
        let suite = "AIMenuBarSettingsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))

        // Fresh install defaults include .ai and default top/bottom slots.
        let fresh = Monitor(defaults: defaults, database: db)
        XCTAssertTrue(fresh.visibleMetrics.contains(.ai))
        XCTAssertTrue(fresh.automaticAIUsageEnabled)
        XCTAssertEqual(fresh.aiMenuBarProvider, .automatic)
        XCTAssertEqual(fresh.aiMenuBarWindow, .automatic)
        XCTAssertEqual(fresh.aiMenuBarTopSlot, .remainingPercent)
        XCTAssertEqual(fresh.aiMenuBarBottomSlot, .resetTime)

        var placementUpdates = 0
        fresh.updatePlacement = { placementUpdates += 1 }
        fresh.aiMenuBarProvider = .openAI
        fresh.aiMenuBarWindow = .fiveHour
        fresh.aiMenuBarTopSlot = .fiveHourPercent
        fresh.aiMenuBarBottomSlot = .weeklyPercent
        fresh.automaticAIUsageEnabled = false
        XCTAssertGreaterThanOrEqual(placementUpdates, 5)

        let restored = Monitor(defaults: defaults, database: db)
        XCTAssertEqual(restored.aiMenuBarProvider, .openAI)
        XCTAssertEqual(restored.aiMenuBarWindow, .fiveHour)
        XCTAssertEqual(restored.aiMenuBarTopSlot, .fiveHourPercent)
        XCTAssertEqual(restored.aiMenuBarBottomSlot, .weeklyPercent)
        XCTAssertFalse(restored.automaticAIUsageEnabled)

        restored.openSettings()
        XCTAssertEqual(restored.utilitiesPage, .settings)
        restored.openSettings(.display)
        XCTAssertEqual(restored.utilitiesPage, .settings)
        XCTAssertEqual(restored.settingsPage, .display)
        restored.openSettings(.ai)
        XCTAssertEqual(restored.utilitiesPage, .settings)
        XCTAssertEqual(restored.settingsPage, .ai)
        XCTAssertNil(restored.settingsProvider)
        restored.openSettings(provider: .codex)
        XCTAssertEqual(restored.utilitiesPage, .settings)
        XCTAssertEqual(restored.settingsProvider, .codex)
        restored.openSettings(provider: .openCodeGo)
        XCTAssertEqual(restored.utilitiesPage, .settings)
        XCTAssertEqual(restored.settingsProvider, .openCodeGo)
        restored.openSettings(.display)
        XCTAssertEqual(restored.settingsPage, .display)
        XCTAssertNil(restored.settingsProvider)
        XCTAssertEqual(SettingsPage.allCases, [.general, .display, .ai, .network, .liveActivity])

        // Invalid persisted values fall back cleanly.
        for key in ["aiMenuBarProvider", "aiMenuBarWindow", "aiMenuBarTopSlot", "aiMenuBarBottomSlot"] {
            defaults.set("invalid", forKey: key)
        }
        let fallback = Monitor(defaults: defaults, database: db)
        XCTAssertEqual(fallback.aiMenuBarProvider, .automatic)
        XCTAssertEqual(fallback.aiMenuBarWindow, .automatic)
        XCTAssertEqual(fallback.aiMenuBarTopSlot, .remainingPercent)
        XCTAssertEqual(fallback.aiMenuBarBottomSlot, .resetTime)

        // One-time migration adds .ai for legacy saved visibleMetrics, then respects later disable.
        let legacySuite = "AIMenuBarMigrationTests." + UUID().uuidString
        let legacyDefaults = try XCTUnwrap(UserDefaults(suiteName: legacySuite))
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        legacyDefaults.set(["cpu", "memory"], forKey: "visibleMetrics")
        let migrated = Monitor(defaults: legacyDefaults, database: db)
        XCTAssertTrue(migrated.visibleMetrics.contains(.ai))
        XCTAssertTrue(migrated.visibleMetrics.contains(.cpu))
        migrated.showMetric(.ai, enabled: false)
        let afterDisable = Monitor(defaults: legacyDefaults, database: db)
        XCTAssertFalse(afterDisable.visibleMetrics.contains(.ai))
    }

    @MainActor func testMainWindowConfigurationUsesNormalSpaceAndFocusAttributes() {
        XCTAssertEqual(WindowLayout.allCases, [.statistics, .overview])
        XCTAssertEqual(MainWindowConfiguration.level, .normal)
        XCTAssertTrue(MainWindowConfiguration.collectionBehavior.contains(.managed))
        XCTAssertTrue(MainWindowConfiguration.collectionBehavior.contains(.participatesInCycle))
        XCTAssertTrue(MainWindowConfiguration.collectionBehavior.contains(.fullScreenPrimary))
        XCTAssertTrue(MainWindowConfiguration.collectionBehavior.contains(.fullScreenAllowsTiling))
        XCTAssertFalse(MainWindowConfiguration.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertFalse(MainWindowConfiguration.collectionBehavior.contains(.moveToActiveSpace))
        XCTAssertFalse(MainWindowConfiguration.collectionBehavior.contains(.fullScreenAuxiliary))

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: WindowLayout.statistics.contentSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = true
        MainWindowConfiguration.apply(to: window)

        XCTAssertEqual(window.level, .normal)
        XCTAssertEqual(window.styleMask, [.titled, .closable, .miniaturizable, .resizable])
        XCTAssertEqual(window.collectionBehavior, MainWindowConfiguration.collectionBehavior)
        XCTAssertFalse(window.hidesOnDeactivate)
        XCTAssertFalse(window.isReleasedWhenClosed)
        XCTAssertEqual(window.contentMinSize, WindowLayout.statistics.minimumContentSize)
        XCTAssertEqual(window.title, "Coronagraph")
    }

    @MainActor func testStatusMetricsIncludesAIMenuBarComponent() {
        let samples: [AIMenuBarReadout] = [
            AIMenuBarReadout(provider: .openAI, topText: "72%", bottomText: "2h34m", accessibilitySummary: "OpenAI", hasData: true),
            AIMenuBarReadout(provider: .anthropic, topText: "11%", bottomText: "45m", accessibilitySummary: "Anthropic", hasData: true),
            AIMenuBarReadout(provider: .antigravity, topText: "28%", bottomText: "1h11m", accessibilitySummary: "Antigravity", hasData: true),
            AIMenuBarReadout(provider: nil, topText: "--", bottomText: "--", accessibilitySummary: "AI", hasData: false)
        ]
        for ai in samples {
            let values = [
                StatusValue(metric: .download, text: "1.2 MB/s", battery: nil),
                StatusValue(metric: .upload, text: "320 KB/s", battery: nil),
                StatusValue(metric: .cpu, text: "18%", battery: nil),
                StatusValue(metric: .memory, text: "64%", battery: nil),
                StatusValue(metric: .battery, text: "86%", battery: .init(percent: 86, powerSource: .battery, isCharging: false, isFull: false, minutesToFull: nil, minutesToEmpty: 240)),
                StatusValue(metric: .ai, text: ai.topText, battery: nil, aiReadout: ai)
            ]
            for isNotch in [false, true] {
                let hosting = NSHostingView(rootView: StatusMetrics(values: values, isNotch: isNotch))
                let size = hosting.fittingSize
                XCTAssertGreaterThan(size.width, 180)
                XCTAssertLessThanOrEqual(size.height, 34)
            }
        }
        XCTAssertEqual(StatusBarConfiguration.statusItemCount, 1)
        XCTAssertFalse(StatusBarConfiguration.includesSeparateAIStatusItem)
    }

    @MainActor func testPopoverFooterOmitsDuplicateStripAndInWindowSettingsRenders() async throws {
        let suite = "PopoverAndSettingsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date.now
        let quota = AIUsageSnapshot(providers: [
            .init(id: "codex", name: "Codex", provider: .openAI, observed: now, windows: [
                .init(id: "5h", label: "5h", minutes: 300, remaining: 72, resets: now.addingTimeInterval(2 * 3600 + 34 * 60)),
                .init(id: "week", label: "7d", minutes: 10_080, remaining: 42, resets: now.addingTimeInterval(3 * 86_400 + 11 * 3600))
            ], cards: 1, cardExpiry: now.addingTimeInterval(2 * 86_400), hasError: false)
        ])
        let report = AIAgentDiscovery.Report(findings: [
            .init(agent: .codex, presence: .installed, quota: .ready, session: .ready)
        ], snapshot: quota, sessions: [], refreshedAt: now)
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let monitor = Monitor(defaults: defaults, database: db)
        monitor.monitorPopoverVisible = true
        monitor.mainWindowVisible = true
        monitor.updateAIQuotaReport(report)

        func renderText<V: View>(_ view: V, size: CGSize, name: String) async throws -> String {
            let controller = NSHostingController(rootView: view.defaultAppStorage(defaults)
                .background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable, .resizable]
            window.setContentSize(size)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            window.alphaValue = 0
            window.orderBack(nil)
            window.display()
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(500))
            return try capture(controller.view, name: name, recognitionLanguages: ["zh-Hans", "en-US"])
                .filter { !$0.isWhitespace }.lowercased()
        }

        monitor.popoverTab = .ai
        let aiPopover = try await renderText(Dashboard(monitor: monitor, showStatistics: {}, showSettings: {}, quit: {}),
                                             size: Dashboard.size, name: "Popover-AI-CleanFooter")
        XCTAssertTrue(aiPopover.contains("codex"), aiPopover)
        XCTAssertFalse(aiPopover.contains("ai用量详情"), aiPopover)
        XCTAssertFalse(aiPopover.contains("查看工具和会话明细"), aiPopover)
        XCTAssertFalse(aiPopover.contains("aiusagedetails"), aiPopover)

        monitor.popoverTab = .memory
        let memPopover = try await renderText(Dashboard(monitor: monitor, showStatistics: {}, showSettings: {}, quit: {}),
                                              size: Dashboard.size, name: "Popover-Memory-CleanFooter")
        XCTAssertFalse(memPopover.contains("codex"), memPopover)
        XCTAssertFalse(memPopover.contains("72%"), memPopover)
        XCTAssertFalse(memPopover.contains("ai用量详情"), memPopover)

        monitor.openSettings(.ai)
        let settingsText = try await renderText(StatisticsWindow(monitor: monitor),
                                                size: CGSize(width: 960, height: 760), name: "InWindow-Settings-AI")
        XCTAssertTrue(settingsText.contains("返回监控") || settingsText.contains("通用") || settingsText.contains("backtomonitor"), settingsText)
        XCTAssertTrue(settingsText.contains("ai额度") || settingsText.contains("aiquota"), settingsText)
        XCTAssertTrue(settingsText.contains("42%"), settingsText)
        XCTAssertTrue(settingsText.contains("3d10h") || settingsText.contains("3d11h"), settingsText)
    }

    @MainActor func testExportUnifiedUIScreenshots() async throws {
        guard let exportPath = ProcessInfo.processInfo.environment["CORONAGRAPH_EXPORT_SCREENSHOTS_DIR"],
              !exportPath.isEmpty else { return }
        let exportURL = URL(fileURLWithPath: exportPath, isDirectory: true)
        try FileManager.default.createDirectory(at: exportURL, withIntermediateDirectories: true)

        let suite = "ExportScreenshots." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let now = Date.now
        let quota = AIUsageSnapshot(providers: [
            .init(id: "codex", name: "Codex", observed: now.addingTimeInterval(-120), windows: [
                .init(id: "5h", label: "5h", minutes: 300, remaining: 72, resets: now.addingTimeInterval(2 * 3600 + 35 * 60)),
                .init(id: "week", label: "7d", minutes: 10_080, remaining: 42, resets: now.addingTimeInterval(3.5 * 86_400))
            ], cards: 2, cardExpiry: now.addingTimeInterval(18 * 3600), hasError: false),
            .init(id: "antigravity:gemini", name: "Antigravity · Gemini Models", observed: now.addingTimeInterval(-60), windows: [
                .init(id: "5h", label: "5h", minutes: 300, remaining: 28, resets: now.addingTimeInterval(72 * 60)),
                .init(id: "week", label: "7d", minutes: 10_080, remaining: 78, resets: now.addingTimeInterval(4.5 * 86_400))
            ], cards: nil, cardExpiry: nil, hasError: false),
            .init(id: "claude-code", name: "Claude Code", observed: now.addingTimeInterval(-3_900), windows: [
                .init(id: "5h", label: "5h", minutes: 300, remaining: 11, resets: now.addingTimeInterval(45 * 60)),
                .init(id: "week", label: "7d", minutes: 10_080, remaining: 64, resets: now.addingTimeInterval(4 * 86_400 + 2 * 3600))
            ], cards: nil, cardExpiry: nil, hasError: false)
        ])
        let go = Self.goReply
            .replacingOccurrences(of: "2031-01-02T05:00:00.000Z", with: now.addingTimeInterval(7_200).ISO8601Format())
            .replacingOccurrences(of: "2031-01-07T00:00:00Z", with: now.addingTimeInterval(3 * 86_400).ISO8601Format())
            .replacingOccurrences(of: "2031-02-01T00:00:00.123Z", with: now.addingTimeInterval(14 * 86_400).ISO8601Format())
        let quotaReport = AIAgentDiscovery.Report(findings: [
            .init(agent: .codex, presence: .installed, quota: .ready, session: .ready),
            .init(agent: .antigravity, presence: .installed, quota: .ready, session: .notSupported),
            .init(agent: .claude, presence: .localRecords, quota: .lastKnown, session: .ready),
            .init(agent: .pi, presence: .localRecords, quota: .notSupported, session: .ready)
        ], snapshot: quota, sessions: [], refreshedAt: now, accounts: .init(
            openCodeGo: .success(try AIAccountClient.decodeGo(Data(go.utf8), observed: now)),
            deepSeek: .success(try AIAccountClient.decodeBalance(Data(Self.balanceReply.utf8), observed: now))))

        let day = Calendar.current.startOfDay(for: now)
        let currentBase = min(now.addingTimeInterval(-1_200), day.addingTimeInterval(10 * 3600))
        var records: [AIUsageAnalytics.Record] = []
        let weights: [Double] = [1.0, 2.4, 0.7, 3.1, 1.5, 0.4, 2.8, 1.9, 0.9, 2.2, 3.6, 1.1, 0.6, 2.5, 1.8, 3.0, 1.2, 2.1]
        for offset in 0..<18 {
            let at = offset == 0 ? currentBase : day.addingTimeInterval(-Double(offset) * 86_400 + 10 * 3600)
            let w = weights[offset]
            let bucket = offset / 5
            records.append(.init(id: "cx-a-\(offset)", at: at, agent: "Codex", provider: "openai",
                                 model: "gpt-6.3-astra", project: "Coronagraph", projectID: "coro",
                                 sessionID: "rollout-astra-\(bucket + 1)", tier: offset % 2 == 0 ? "fast" : "standard",
                                 counts: .init(input: Int64(180_000 * w), cached: Int64(420_000 * w), write: 0, output: Int64(36_000 * w), reasoning: Int64(14_000 * w)),
                                 listPriceUSD: 2.15 * w, nativeIdentity: "openai:resp_cx_\(offset)"))
            if offset < 6 {
                records.append(.init(id: "pi-cx-\(offset)", at: at.addingTimeInterval(240), agent: "Pi", provider: "openai-codex",
                                     model: "gpt-6.1-sol", project: "Coronagraph", projectID: "coro",
                                     sessionID: "pi-codex-\(offset / 3 + 1)", tier: nil,
                                     counts: .init(input: Int64(110_000 * w), cached: Int64(190_000 * w), write: 0, output: Int64(24_000 * w), reasoning: 0),
                                     sourceEstimatedUSD: 0.72 * w, nativeIdentity: "openai:resp_pi_sub_\(offset)"))
            }
            if offset < 4 {
                records.append(.init(id: "pi-oai-api-\(offset)", at: at.addingTimeInterval(420), agent: "Pi", provider: "openai",
                                     model: "gpt-6.2-sol", project: "ScratchLab", projectID: "lab",
                                     sessionID: "pi-api-\(offset / 2 + 1)", tier: nil,
                                     counts: .init(input: Int64(85_000 * w), cached: Int64(140_000 * w), write: 0, output: Int64(18_000 * w), reasoning: 0),
                                     sourceEstimatedUSD: 0.48 * w, nativeIdentity: "openai:resp_pi_api_\(offset)"))
            }
            records.append(.init(id: "cl-\(offset)", at: at.addingTimeInterval(600), agent: "Claude Code", provider: "Anthropic",
                                 model: "claude-opus-4-6", project: "DocsSite", projectID: "docs",
                                 sessionID: "claude-sess-\(bucket + 1)", tier: "standard",
                                 counts: .init(input: Int64(95_000 * w), cached: Int64(210_000 * w), write: Int64(24_000 * w), output: Int64(28_000 * w), reasoning: 0),
                                 listPriceUSD: 1.32 * w))
            if offset < 4 {
                records.append(.init(id: "pi-ds-\(offset)", at: at.addingTimeInterval(840), agent: "Pi", provider: "deepseek",
                                     model: "deepseek-flash", project: "ScratchLab", projectID: "lab",
                                     sessionID: "pi-ds-\(offset + 1)", tier: nil,
                                     counts: .init(input: 164_000, cached: 48_000, write: 0, output: 29_000, reasoning: 0),
                                     sourceEstimatedUSD: 0.14 * w))
            }
            if offset < 2 {
                records.append(.init(id: "pi-ag-\(offset)", at: at.addingTimeInterval(960), agent: "Pi", provider: "antigravity",
                                     model: "gemini-4-neon", project: "ScratchLab", projectID: "lab",
                                     sessionID: "pi-ag-\(offset + 1)", tier: nil,
                                     counts: .init(input: 44_000, cached: 12_000, write: 0, output: 9_000, reasoning: 0),
                                     sourceEstimatedUSD: nil))
            }
        }
        let analyticsReport = AIUsageAnalytics.makeReport(records, days: 30, now: now, partial: false)

        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let monitor = Monitor(defaults: defaults, database: db)
        monitor.mainWindowVisible = true
        monitor.monitorPopoverVisible = true
        monitor.updateAIQuotaReport(quotaReport)
        monitor.hardware = Hardware(
            cpu: 18,
            memoryUsed: 11_000_000_000,
            memoryTotal: 16_000_000_000,
            memoryPressure: .normal,
            swapUsed: 0,
            gpu: 12,
            battery: Battery(percent: 86, powerSource: .battery, isCharging: false, isFull: false, minutesToFull: nil, minutesToEmpty: 240)
        )

        func findScrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView,
               let docHeight = scroll.documentView?.bounds.height,
               docHeight > scroll.contentView.bounds.height + 20 {
                return scroll
            }
            for sub in view.subviews {
                if let found = findScrollView(in: sub) { return found }
            }
            return nil
        }

        func render<V: View>(_ view: V, size: CGSize, appearance: NSAppearance.Name, filename: String,
                             scrollToBottom: Bool = false) async throws {
            let nsAppearance = try XCTUnwrap(NSAppearance(named: appearance))
            let controller = NSHostingController(rootView: view.defaultAppStorage(defaults)
                .environment(\.loadAIAnalytics, { _, _ in analyticsReport })
                .environment(\.loadFXRates, { _, _, _ in .initialFallback })
                .background(Color(nsColor: .windowBackgroundColor)))
            let host = controller.view
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable, .resizable]
            window.setContentSize(size)
            window.isReleasedWhenClosed = false
            window.appearance = nsAppearance
            window.alphaValue = 0
            window.orderBack(nil)
            window.display()
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(700))
            host.layoutSubtreeIfNeeded()
            if scrollToBottom, let scroll = findScrollView(in: host), let doc = scroll.documentView {
                let targetY: CGFloat = doc.isFlipped ? max(0, doc.bounds.height - scroll.contentView.bounds.height) : 0
                scroll.contentView.scroll(to: NSPoint(x: 0, y: targetY))
                scroll.reflectScrolledClipView(scroll.contentView)
                try await Task.sleep(for: .milliseconds(200))
                host.layoutSubtreeIfNeeded()
            }
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            nsAppearance.performAsCurrentDrawingAppearance {
                host.cacheDisplay(in: host.bounds, to: rep)
            }
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: exportURL.appendingPathComponent(filename))
        }

        func makeStripValues(ai: AIMenuBarReadout) -> [StatusValue] {
            [
                StatusValue(metric: .upload, text: "320 KB/s", battery: nil),
                StatusValue(metric: .download, text: "1.4 MB/s", battery: nil),
                StatusValue(metric: .cpu, text: "18%", battery: nil),
                StatusValue(metric: .memory, text: "69%", battery: nil),
                StatusValue(metric: .battery, text: "86%", battery: monitor.hardware.battery),
                StatusValue(metric: .ai, text: ai.topText, battery: nil, aiReadout: ai)
            ]
        }

        try await render(AIAllowancePanel(compact: true, monitor: monitor).padding(),
                         size: CGSize(width: 420, height: 960), appearance: .aqua, filename: "ai-accounts.png")
        monitor.openAIUsageAnalytics()
        try await render(StatisticsWindow(monitor: monitor),
                         size: CGSize(width: 1020, height: 960), appearance: .darkAqua, filename: "ai-accounts-main.png")

        let providerStrips: [(String, AIMenuBarReadout)] = [
            ("openai", AIMenuBarReadout(provider: .openAI, topText: "72%", bottomText: "2h34m", accessibilitySummary: "OpenAI", hasData: true)),
            ("anthropic", AIMenuBarReadout(provider: .anthropic, topText: "11%", bottomText: "45m", accessibilitySummary: "Anthropic", hasData: true)),
            ("antigravity", AIMenuBarReadout(provider: .antigravity, topText: "28%", bottomText: "1h11m", accessibilitySummary: "Antigravity", hasData: true)),
            ("fallback", AIMenuBarReadout(provider: nil, topText: "--", bottomText: "--", accessibilitySummary: "AI", hasData: false))
        ]
        for (slug, readout) in providerStrips {
            let values = makeStripValues(ai: readout)
            try await render(
                StatusMetrics(values: values, isNotch: false)
                    .frame(height: 26)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6),
                size: CGSize(width: 390, height: 38),
                appearance: .aqua,
                filename: "menubar-\(slug)-light.png"
            )
            try await render(
                StatusMetrics(values: values, isNotch: false)
                    .frame(height: 26)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6),
                size: CGSize(width: 390, height: 38),
                appearance: .darkAqua,
                filename: "menubar-\(slug)-dark.png"
            )
            if slug != "fallback" {
                try await render(
                    StatusMetrics(values: values, isNotch: true)
                        .frame(height: 28),
                    size: CGSize(width: 390, height: 36),
                    appearance: .darkAqua,
                    filename: "menubar-\(slug)-notch.png"
                )
            }
        }

        let zoomSheet = HStack(spacing: 32) {
            ForEach([("OpenAI", AIProvider?.some(.openAI)), ("Anthropic", .some(.anthropic)),
                     ("Antigravity", .some(.antigravity)), ("Fallback", nil)], id: \.0) { label, prov in
                VStack(spacing: 12) {
                    AIProviderIconView(provider: prov, size: 48)
                    AIProviderIconView(provider: prov, size: 14)
                    Text(verbatim: label).font(.caption)
                }
            }
        }
        .padding(24)
        try await render(zoomSheet, size: CGSize(width: 420, height: 150),
                         appearance: .aqua, filename: "provider-icons-zoom-light.png")
        try await render(zoomSheet, size: CGSize(width: 420, height: 150),
                         appearance: .darkAqua, filename: "provider-icons-zoom-dark.png")

        monitor.aiMenuBarProvider = .openAI
        monitor.aiMenuBarWindow = .fiveHour
        monitor.openSettings(.display)
        try await render(StatisticsWindow(monitor: monitor),
                         size: CGSize(width: 1020, height: 760), appearance: .aqua, filename: "main-settings-display-light.png")
        try await render(StatisticsWindow(monitor: monitor),
                         size: CGSize(width: 1020, height: 760), appearance: .darkAqua, filename: "main-settings-display-dark.png",
                         scrollToBottom: true)
        monitor.openSettings(.ai)
        try await render(StatisticsWindow(monitor: monitor),
                         size: CGSize(width: 1020, height: 760), appearance: .aqua, filename: "main-settings-ai-light.png")
        try await render(StatisticsWindow(monitor: monitor),
                         size: CGSize(width: 1020, height: 760), appearance: .darkAqua, filename: "main-settings-ai-dark.png",
                         scrollToBottom: true)
        monitor.addSettingsProvider(.openCodeGo)
        monitor.openSettings(provider: .openCodeGo)
        try await render(StatisticsWindow(monitor: monitor),
                         size: CGSize(width: 1020, height: 760), appearance: .aqua, filename: "main-settings-provider-light.png")
        try await render(StatisticsWindow(monitor: monitor),
                         size: CGSize(width: 1020, height: 760), appearance: .darkAqua, filename: "main-settings-provider-dark.png")
        for (provider, slug, appearance) in [
            (SettingsProvider.codex, "codex-light", NSAppearance.Name.aqua),
            (SettingsProvider.codex, "codex-dark", .darkAqua),
            (SettingsProvider.openAIAPI, "openai-api-light", .aqua),
            (SettingsProvider.anthropicAPI, "anthropic-api-light", .aqua),
            (SettingsProvider.googleGeminiAPI, "gemini-api-light", .aqua),
            (SettingsProvider.openRouter, "openrouter-light", .aqua),
            (SettingsProvider.antigravity, "antigravity-light", .aqua),
            (SettingsProvider.claudeCode, "claude-code-light", .aqua)
        ] {
            monitor.addSettingsProvider(provider)
            monitor.openSettings(provider: provider)
            try await render(StatisticsWindow(monitor: monitor),
                             size: CGSize(width: 1020, height: 760), appearance: appearance,
                             filename: "main-settings-\(slug).png")
        }
        monitor.openSettings(.network)
        try await render(StatisticsWindow(monitor: monitor),
                         size: CGSize(width: 1020, height: 760), appearance: .aqua,
                         filename: "main-settings-network-light.png")
        try await render(StatisticsWindow(monitor: monitor),
                         size: CGSize(width: 1020, height: 760), appearance: .darkAqua,
                         filename: "main-settings-network-dark.png")

        monitor.monitorPopoverVisible = true
        for (tab, slug) in [(PopoverTab.ai, "ai"), (.memory, "memory")] {
            monitor.selectPopoverTab(tab)
            let dashboard = Dashboard(monitor: monitor, showStatistics: {}, showSettings: {},
                                      openAIUsage: {}, quit: {}, inlineControls: true)
            for (appearance, mode) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                try await render(dashboard, size: Dashboard.size, appearance: appearance,
                                 filename: "live-details-\(slug)-\(mode).png")
            }
        }
        let compactControls = DashboardControls(monitor: monitor, tabSelection: .constant(.ai),
                                                showStatistics: {}, showSettings: {}, compact: true)
            .frame(width: Dashboard.size.width - 112)
        try await render(compactControls, size: CGSize(width: Dashboard.size.width - 112, height: 30),
                         appearance: .darkAqua, filename: "live-details-titlebar-dark.png")

        let storageDir = FileManager.default.temporaryDirectory.appendingPathComponent("CoronagraphStorage-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storageDir) }
        let storageFile = storageDir.appendingPathComponent("HistoryFixture.sqlite3")
        let storageDB = try HistoryDatabase(path: storageFile.path, dates: HistoryCalendar(timeZone: .gmt))
        let backupFile = storageDir.appendingPathComponent("HistoryFixture.sqlite3.resource-upgrade-DEMO.sqlite3")
        try Data(count: 2_400_000).write(to: backupFile)
        let storageView = StorageSpacePanel(database: storageDB).padding(18)
        try await render(storageView, size: CGSize(width: 660, height: 760), appearance: .aqua,
                         filename: "main-storage-light.png")
        try await render(storageView, size: CGSize(width: 660, height: 760), appearance: .darkAqua,
                         filename: "main-storage-dark.png")
    }

}

private enum MockFXMode: Sendable {
    case success(cny: Double, date: String)
    case httpError(Int)
}

private final class MockFXURLProtocol: URLProtocol, @unchecked Sendable {
    static let headerName = "X-FX-Test-ID"
    private static let handlers = Mutex<[String: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)]>([:])

    static func register(id: String, handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)) {
        handlers.withLock { $0[id] = handler }
    }

    static func unregister(id: String) {
        handlers.withLock { $0.removeValue(forKey: id) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: headerName) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: Self.headerName),
              let handler = Self.handlers.withLock({ $0[id] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
