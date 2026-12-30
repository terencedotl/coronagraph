import AppKit
import Foundation
import ServiceManagement

enum ReadingState: Equatable {
    case waiting, live, unavailable, authentication, off

    var title: String {
        switch self {
        case .waiting: L10n.text("等待采样")
        case .live: L10n.text("正在采集")
        case .unavailable: L10n.text("数据源暂不可用")
        case .authentication: L10n.text("控制器密钥有误")
        case .off: L10n.text("已关闭")
        }
    }
}

struct CurrentReading {
    var state: ReadingState = .waiting
    var rows: [TrafficRow] = []

    var bytesPerSecond: Bytes? {
        guard state == .live else { return nil }
        return rows.reduce(Bytes()) { $0 + $1.bytes }
    }
}

enum DisplayPlacement: String, CaseIterable, Identifiable {
    case menuBar, notch

    var id: Self { self }
    var title: String { L10n.text(self == .menuBar ? "菜单栏" : "屏幕顶部中央") }
}

enum DashboardPage: String, CaseIterable, Identifiable {
    case memory = "内存"
    case cpu = "CPU"
    case gpu = "GPU"
    case battery = "电池"
    case traffic = "流量"

    var id: Self { self }
    var title: String { L10n.text(rawValue) }

    var symbol: String {
        switch self {
        case .memory: "memorychip"
        case .cpu: "cpu"
        case .gpu: "display"
        case .battery: "battery.100percent"
        case .traffic: "arrow.up.arrow.down"
        }
    }
}

/// Tabs shown inside the unified menu bar popover and standalone overview window.
enum PopoverTab: String, CaseIterable, Identifiable, Sendable {
    case memory, cpu, gpu, battery, traffic, ai

    var id: Self { self }

    init(dashboardPage: DashboardPage) {
        switch dashboardPage {
        case .memory: self = .memory
        case .cpu: self = .cpu
        case .gpu: self = .gpu
        case .battery: self = .battery
        case .traffic: self = .traffic
        }
    }

    var dashboardPage: DashboardPage? {
        switch self {
        case .memory: .memory
        case .cpu: .cpu
        case .gpu: .gpu
        case .battery: .battery
        case .traffic: .traffic
        case .ai: nil
        }
    }

    var title: String {
        dashboardPage?.title ?? "AI"
    }

    var accessibilityTitle: String {
        dashboardPage?.title ?? L10n.text("AI 额度")
    }

    var symbol: String {
        dashboardPage?.symbol ?? "gauge.with.dots.needle.67percent"
    }

    /// Restores a saved tab order and appends tabs missing from the saved list.
    ///
    /// - Parameter saved: Raw values in their saved order.
    /// - Returns: A complete order containing every tab exactly once.
    static func restoredOrder(_ saved: [String]) -> [Self] {
        var seen: Set<Self> = []
        return (saved.compactMap(Self.init(rawValue:)) + allCases).filter { seen.insert($0).inserted }
    }

    /// Moves one tab to a new zero-based position while preserving the other tabs.
    ///
    /// - Parameters:
    ///   - order: The current tab order.
    ///   - tab: The tab to move.
    ///   - destination: The target index in `order`.
    /// - Returns: The reordered tabs, or `order` when there is nothing to change.
    static func reordered(_ order: [Self], moving tab: Self, to destination: Int) -> [Self] {
        guard order.indices.contains(destination), let source = order.firstIndex(of: tab),
              source != destination else { return order }
        var result = order
        result.remove(at: source)
        result.insert(tab, at: destination)
        return result
    }
}

/// Single-status-item configuration for Coronagraph's unified menu bar entry.
enum StatusBarConfiguration {
    static let primaryAutosaveName = "PulseAtlas.Monitor"
    static let statusItemCount = 1
    static let includesSeparateAIStatusItem = false
}

enum MonitorViewMode: Hashable {
    case live, history
}

enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "通用"
    case display = "显示"
    case ai = "AI"
    case network = "网络"
    case liveActivity = "实时活动"

    var id: Self { self }
    var title: String { L10n.text(rawValue) }
}

enum SettingsSelection: Hashable {
    case page(SettingsPage)
    case provider(SettingsProvider)
}

/// A provider connection shown in Settings, including automatic CLI connections and API keys.
enum SettingsProvider: String, CaseIterable, Identifiable, Hashable, Sendable {
    case codex
    case claudeCode = "claude-code"
    case antigravity
    case openAIAPI = "openai-api"
    case anthropicAPI = "anthropic-api"
    case googleGeminiAPI = "google-gemini-api"
    case xAI = "xai"
    case deepSeek
    case openRouter
    case mistral
    case groq
    case together
    case openCodeGo = "opencode-go"

    var id: Self { self }

    var title: String {
        switch self {
        case .codex: "Codex"
        case .claudeCode: "Claude Code"
        case .antigravity: "Antigravity"
        case .openAIAPI: "OpenAI API"
        case .anthropicAPI: "Anthropic API"
        case .googleGeminiAPI: "Google Gemini API"
        case .xAI: "xAI API"
        case .deepSeek: "DeepSeek"
        case .openRouter: "OpenRouter API"
        case .mistral: "Mistral API"
        case .groq: "Groq API"
        case .together: "Together API"
        case .openCodeGo: "OpenCode Go"
        }
    }

    var iconProvider: AIProvider {
        switch self {
        case .codex, .openAIAPI: .openAI
        case .claudeCode, .anthropicAPI: .anthropic
        case .antigravity: .antigravity
        case .googleGeminiAPI: .google
        case .xAI: .xAI
        case .deepSeek: .deepSeek
        case .openRouter: .openRouter
        case .mistral: .mistral
        case .groq: .groq
        case .together: .together
        case .openCodeGo: .openCodeGo
        }
    }

    var accountService: AIAccountService? {
        switch self {
        case .openCodeGo: .openCodeGo
        case .deepSeek: .deepSeek
        default: nil
        }
    }

    /// Automatic connections discovered from local agent configuration, not added manually.
    var isAutomatic: Bool {
        switch self {
        case .codex, .claudeCode, .antigravity: true
        default: false
        }
    }

    var loginCommand: String? {
        switch self {
        case .codex: "codex login"
        case .antigravity: "agy login"
        default: nil
        }
    }

    /// Finds local agent configurations without reading agent credentials.
    static func detectedLocalProviders() -> Set<SettingsProvider> {
        var providers = Set<SettingsProvider>()
        let agents = Set(AIAgentDiscovery.detect().map(\.agent))
        if agents.contains(.codex) { providers.insert(.codex) }
        if agents.contains(.claude) { providers.insert(.claudeCode) }
        if agents.contains(.antigravity) { providers.insert(.antigravity) }

        let home = FileManager.default.homeDirectoryForCurrentUser
        let fileManager = FileManager.default
        func exists(_ path: String) -> Bool {
            fileManager.fileExists(atPath: home.appendingPathComponent(path).path)
        }
        if exists(".codex/config.toml") || exists(".codex/auth.json") { providers.insert(.codex) }
        if exists(".claude") || exists(".claude.json") { providers.insert(.claudeCode) }
        if exists(".gemini/antigravity-cli") { providers.insert(.antigravity) }
        return providers
    }
}

enum StartupDestination: String, CaseIterable, Identifiable {
    case menuBar, statistics, monitor

    var id: Self { self }
    var title: String {
        switch self {
        case .menuBar: L10n.text("仅菜单栏")
        case .statistics: L10n.text("主窗口")
        case .monitor: L10n.text("实时详情")
        }
    }

    static func explicit(_ host: String) -> Self? {
        guard let destination = Self(rawValue: host), destination != .menuBar else { return nil }
        return destination
    }
}

enum DockVisibility: String, CaseIterable, Identifiable {
    case windows, always

    var id: Self { self }
    var title: String {
        switch self {
        case .windows: L10n.text("独立窗口打开时")
        case .always: L10n.text("始终显示")
        }
    }

    func policy(openWindows: Set<WindowLayout>) -> NSApplication.ActivationPolicy {
        self == .always || !openWindows.isEmpty ? .regular : .accessory
    }
}

enum OverviewSpace: String, CaseIterable, Identifiable {
    case system, current, all

    var id: Self { self }
    var title: String {
        switch self {
        case .system: L10n.text("跟随系统")
        case .current: L10n.text("当前桌面空间")
        case .all: L10n.text("所有桌面空间")
        }
    }

    var behavior: NSWindow.CollectionBehavior {
        switch self {
        case .system: []
        case .current: .moveToActiveSpace
        case .all: .canJoinAllSpaces
        }
    }
}

/// Standard macOS window configuration ensuring normal desktop/Space and focus behavior.
enum MainWindowConfiguration {
    static let level: NSWindow.Level = .normal
    static let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
    static let collectionBehavior: NSWindow.CollectionBehavior = [
        .managed, .participatesInCycle, .fullScreenPrimary, .fullScreenAllowsTiling
    ]

    /// Applies standard application window attributes to the main window.
    ///
    /// - Parameter window: Main `NSWindow` instance to configure.
    @MainActor
    static func apply(to window: NSWindow) {
        window.title = "Coronagraph"
        window.styleMask = styleMask
        window.level = level
        window.collectionBehavior = collectionBehavior
        window.hidesOnDeactivate = false
        window.contentMinSize = WindowLayout.statistics.minimumContentSize
        window.isReleasedWhenClosed = false
    }
}

/// Builds shared application menus used by the menu bar surface.
@MainActor
enum AppMenuBuilder {
    /// Builds the standard Edit menu so text fields and secure fields accept paste and editing shortcuts.
    static func editMenu() -> NSMenu {
        let edit = NSMenu(title: L10n.text("编辑"))
        edit.addItem(withTitle: L10n.text("撤销"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: L10n.text("重做"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: L10n.text("剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: L10n.text("复制"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: L10n.text("粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: L10n.text("全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        return edit
    }
}

enum WindowLayout: String, CaseIterable {
    case statistics = "PulseAtlas.Statistics"
    case overview = "PulseAtlas.Overview"

    var contentSize: NSSize {
        switch self {
        case .statistics: NSSize(width: 960, height: 640)
        case .overview: NSSize(width: 488, height: 468)
        }
    }

    var minimumContentSize: NSSize {
        self == .statistics ? NSSize(width: 820, height: 460) : contentSize
    }

    var sizeBeforeFillKey: String { rawValue + ".SizeBeforeFill" }

    static func centeredFrame(size: NSSize, in screen: NSRect, minimumSize: NSSize) -> NSRect {
        let frame = NSRect(x: (screen.midX - size.width / 2).rounded(),
                           y: (screen.midY - size.height / 2).rounded(), width: size.width, height: size.height)
        return reachableFrame(frame, visibleFrames: [screen], minimumSize: minimumSize)
    }

    static func reachableFrame(_ frame: NSRect, visibleFrames: [NSRect], minimumSize: NSSize) -> NSRect {
        guard !(frame.width >= minimumSize.width && frame.height >= minimumSize.height &&
                visibleFrames.contains(where: { $0.contains(frame) })),
              let screen = visibleFrames.max(by: { intersectionArea(frame, $0) < intersectionArea(frame, $1) })
        else { return frame }
        let width = max(minimumSize.width, min(frame.width, screen.width))
        let height = max(minimumSize.height, min(frame.height, screen.height))
        let x = width > screen.width ? screen.minX : min(max(frame.minX, screen.minX), screen.maxX - width)
        let y = height > screen.height ? screen.maxY - height : min(max(frame.minY, screen.minY), screen.maxY - height)
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private static func intersectionArea(_ lhs: NSRect, _ rhs: NSRect) -> CGFloat {
        let overlap = lhs.intersection(rhs)
        return overlap.isNull ? 0 : overlap.width * overlap.height
    }
}

private actor HardwareReader {
    private var sampler = SystemSampler()
    private var generation = 0

    func read(generation requested: Int) -> (Hardware, CounterSnapshot?) {
        if requested != generation {
            sampler.reset()
            generation = requested
        }
        return sampler.read()
    }
}

@Observable @MainActor
final class Monitor {
    var utilitiesPage: UtilitiesPage?
    var page: DashboardPage {
        didSet {
            if popoverTab != .ai {
                let target = PopoverTab(dashboardPage: page)
                if popoverTab != target { popoverTab = target }
            }
        }
    }
    var popoverTab: PopoverTab {
        didSet {
            if let target = popoverTab.dashboardPage, page != target {
                page = target
            }
        }
    }
    var statisticsPage: DashboardPage
    var monitorViewMode: MonitorViewMode = .live
    var mainWindowVisible = false
    var overviewWindowVisible = false
    var monitorPopoverVisible = false
    var settingsPage: SettingsPage = .general
    var settingsProvider: SettingsProvider?
    private(set) var addedSettingsProviders: Set<SettingsProvider> = []
    private(set) var hiddenSettingsProviders: Set<SettingsProvider> = []
    var appLanguage: AppLanguage {
        didSet {
            guard oldValue != appLanguage else { return }
            if appLanguage == .system {
                defaults.removeObject(forKey: "appLanguage")
            } else {
                defaults.set(appLanguage.rawValue, forKey: "appLanguage")
            }
            updateLanguage?(appLanguage)
        }
    }
    var startupDestination: StartupDestination {
        didSet { defaults.set(startupDestination.rawValue, forKey: "startupDestination") }
    }
    var dockVisibility: DockVisibility {
        didSet {
            defaults.set(dockVisibility.rawValue, forKey: "dockVisibility")
            updateWindowPreferences?()
        }
    }
    var fillOnTitlebarDoubleClick: Bool {
        didSet { defaults.set(fillOnTitlebarDoubleClick, forKey: "fillOnTitlebarDoubleClick") }
    }
    var overviewFloats: Bool {
        didSet {
            defaults.set(overviewFloats, forKey: "overviewFloats")
            updateWindowPreferences?()
        }
    }
    var overviewSpace: OverviewSpace {
        didSet {
            defaults.set(overviewSpace.rawValue, forKey: "overviewSpace")
            updateWindowPreferences?()
        }
    }
    var defaultOverviewPage: DashboardPage {
        didSet { defaults.set(defaultOverviewPage.rawValue, forKey: "defaultOverviewPage") }
    }
    var defaultStatisticsPage: DashboardPage {
        didSet { defaults.set(defaultStatisticsPage.rawValue, forKey: "defaultStatisticsPage") }
    }
    var defaultStatisticsRange: HistoryRangeSelection.Preset {
        didSet { defaults.set(defaultStatisticsRange.rawValue, forKey: "defaultStatisticsRange") }
    }
    private(set) var loginItemStatus: SMAppService.Status = .notRegistered
    private(set) var loginItemError: String?
    var loginItemRegistered: Bool { loginItemStatus == .enabled || loginItemStatus == .requiresApproval }
    var hardware = Hardware()
    private var latestUtilizationSample: Date?
    private var latestBatterySample: BatterySample?
    private var latestMemoryMinute: Date?
    var readings: [TrafficSource: CurrentReading] = [:]
    var sampledAt: Date?
    var historyWarning: String? { historyWriter.warning }
    var lastSavedBatteryDate: Date? { historyWriter.lastSavedBatteryDate }
    var lastSavedUtilizationDate: Date? { historyWriter.lastSavedUtilizationDate }
    var lastSavedInterfaceDate: Date? { historyWriter.lastSavedInterfaceDate }
    var notchAvailable = false
    let liveActivity = LiveActivity()
    let trafficAlerts: TrafficAlerts
    private let resourceReader = ApplicationResourceReader()
    private(set) var applicationResources: ResourceReading?
    private(set) var resourcesUnavailable = false
    @ObservationIgnored private var resourceTask: Task<Void, Never>?
    let dates: HistoryCalendar

    var placement: DisplayPlacement {
        didSet {
            defaults.set(placement.rawValue, forKey: "placement")
            updatePlacement?()
        }
    }

    private(set) var visibleMetrics: Set<DisplayMetric> {
        didSet {
            defaults.set(DisplayMetric.allCases.filter { visibleMetrics.contains($0) }.map(\.rawValue),
                         forKey: "visibleMetrics")
            updatePlacement?()
        }
    }

    private(set) var metricOrder: [DisplayMetric] {
        didSet {
            defaults.set(metricOrder.map(\.rawValue), forKey: "metricOrder")
            updatePlacement?()
        }
    }

    private(set) var popoverTabOrder: [PopoverTab] {
        didSet {
            defaults.set(popoverTabOrder.map(\.rawValue), forKey: "popoverTabOrder")
        }
    }

    var automaticAIUsageEnabled: Bool {
        didSet {
            if (defaults.object(forKey: "automaticAIUsageEnabled") as? Bool ?? true) != automaticAIUsageEnabled {
                defaults.set(automaticAIUsageEnabled, forKey: "automaticAIUsageEnabled")
            }
            if !automaticAIUsageEnabled {
                clearQuotaEffects()
                aiQuotaReport = nil
                AIQuotaSnapshotCache.store(nil, in: defaults)
            }
            refreshAIQuotaPolling()
            updatePlacement?()
        }
    }

    // Publish the source and bucket together so the menu bar never renders an intermediate selection.
    private var aiMenuBarSelection: (provider: AIMenuBarProviderSource, bucketID: String?) {
        didSet {
            defaults.set(aiMenuBarSelection.provider.rawValue, forKey: "aiMenuBarProvider")
            defaults.set(aiMenuBarSelection.bucketID, forKey: "aiMenuBarBucket")
            updatePlacement?()
        }
    }

    var aiMenuBarProvider: AIMenuBarProviderSource {
        get { aiMenuBarSelection.provider }
        set { aiMenuBarSelection = (newValue, nil) }
    }

    var aiMenuBarWindow: AIMenuBarWindowPreference {
        didSet {
            defaults.set(aiMenuBarWindow.rawValue, forKey: "aiMenuBarWindow")
            updatePlacement?()
        }
    }

    var aiMenuBarTopSlot: AIMenuBarSlotContent {
        didSet {
            defaults.set(aiMenuBarTopSlot.rawValue, forKey: "aiMenuBarTopSlot")
            updatePlacement?()
        }
    }

    var aiMenuBarBottomSlot: AIMenuBarSlotContent {
        didSet {
            defaults.set(aiMenuBarBottomSlot.rawValue, forKey: "aiMenuBarBottomSlot")
            updatePlacement?()
        }
    }

    var aiMenuBarConfiguration: AIMenuBarConfiguration {
        AIMenuBarConfiguration(
            provider: aiMenuBarProvider,
            window: aiMenuBarWindow,
            topSlot: aiMenuBarTopSlot,
            bottomSlot: aiMenuBarBottomSlot,
            bucketID: aiMenuBarSelection.bucketID
        )
    }

    var quotaEffectTrigger: QuotaEffectTrigger {
        didSet {
            defaults.set(quotaEffectTrigger.rawValue, forKey: "quotaEffectTrigger")
            if quotaEffectTrigger == .off { showQuotaEffect?(nil) }
        }
    }
    var quotaEffect: QuotaEffect? {
        didSet { defaults.set(quotaEffect?.rawValue ?? "random", forKey: "quotaEffect") }
    }
    @ObservationIgnored var showQuotaEffect: ((QuotaEffect?) -> Void)?
    @ObservationIgnored private var quotaResets = QuotaResetTracker()
    private(set) var aiQuotaReport: AIAgentDiscovery.Report?
    private(set) var aiQuotaManualRefreshInProgress = false
    private(set) var aiQuotaNextRefresh: Date?
    private static let aiQuotaInterval: TimeInterval = 60
    private static let addedSettingsProvidersKey = "addedSettingsProviders"
    private static let hiddenSettingsProvidersKey = "hiddenSettingsProviders"

    private(set) var proxy: ProxyConfiguration
    var database: HistoryDatabase? { historyWriter.database }
    @ObservationIgnored var updatePlacement: (() -> Void)?
    @ObservationIgnored var updateStatus: (() -> Void)?
    @ObservationIgnored var updateWindowPreferences: (() -> Void)?
    @ObservationIgnored var updateLanguage: ((AppLanguage) -> Void)?

    private let defaults: UserDefaults
    private let historyWriter: HistoryWriter
    private let loadAIUsage: @Sendable (Bool, Bool) async -> AIAgentDiscovery.Report
    private let reader = HardwareReader()
    private var trackers: [TrafficSource: CounterTracker] = [:]
    @ObservationIgnored private var tasks: [TrafficSource: Task<Void, Never>] = [:]
    @ObservationIgnored private var processTask: Task<Void, Never>?
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private var aiQuotaTask: Task<Void, Never>?
    @ObservationIgnored private var aiQuotaInFlight: Task<Void, Never>?
    @ObservationIgnored private var defaultsObserver: (any NSObjectProtocol)?
    private var isMonitoring = false
    private var generation = 0

    init(defaults: UserDefaults = .standard,
         database: HistoryDatabase? = nil,
         loadAIUsage: @escaping @Sendable (Bool, Bool) async -> AIAgentDiscovery.Report = { readAccount, rescan in
             async let local = AIAgentRefresh.shared.refresh(accountReadsEnabled: readAccount, rescan: rescan)
             let accounts = readAccount ? await AIAccountClient.shared.readings() : AIAccountReadings()
             var report = await local
             report.accounts = accounts
             return report
         }) {
        self.defaults = defaults
        self.loadAIUsage = loadAIUsage
        appLanguage = defaults.string(forKey: "appLanguage").flatMap(AppLanguage.init(rawValue:)) ?? .system
        startupDestination = defaults.string(forKey: "startupDestination").flatMap(StartupDestination.init(rawValue:)) ?? .statistics
        let savedDockVisibility = defaults.string(forKey: "dockVisibility")
        let restoredDockVisibility = savedDockVisibility.flatMap(DockVisibility.init(rawValue:)) ?? .windows
        dockVisibility = restoredDockVisibility
        if let savedDockVisibility, savedDockVisibility != restoredDockVisibility.rawValue {
            defaults.set(restoredDockVisibility.rawValue, forKey: "dockVisibility")
        }
        fillOnTitlebarDoubleClick = defaults.object(forKey: "fillOnTitlebarDoubleClick") as? Bool ?? true
        overviewFloats = defaults.bool(forKey: "overviewFloats")
        overviewSpace = defaults.string(forKey: "overviewSpace").flatMap(OverviewSpace.init(rawValue:)) ?? .system
        let overviewPage = defaults.string(forKey: "defaultOverviewPage").flatMap(DashboardPage.init(rawValue:)) ?? .memory
        let statisticsPage = defaults.string(forKey: "defaultStatisticsPage").flatMap(DashboardPage.init(rawValue:)) ?? .traffic
        defaultOverviewPage = overviewPage
        defaultStatisticsPage = statisticsPage
        page = overviewPage
        popoverTab = PopoverTab(dashboardPage: overviewPage)
        self.statisticsPage = statisticsPage
        defaultStatisticsRange = defaults.string(forKey: "defaultStatisticsRange").flatMap(HistoryRangeSelection.Preset.init(rawValue:)) ?? .lastDay
        trafficAlerts = TrafficAlerts(defaults: defaults)
        let key = "historyTimeZone"
        let zone = defaults.string(forKey: key).flatMap(TimeZone.init(identifier:)) ?? .current
        defaults.set(zone.identifier, forKey: key)
        dates = HistoryCalendar(timeZone: zone)
        placement = defaults.string(forKey: "placement").flatMap(DisplayPlacement.init(rawValue:)) ?? .menuBar
        let savedMetrics = defaults.stringArray(forKey: "visibleMetrics")
        var initialMetrics = Set(savedMetrics?.compactMap(DisplayMetric.init(rawValue:)) ?? DisplayMetric.allCases)
        let migrationKey = "migratedAIMenuBarMetric"
        if savedMetrics == nil {
            defaults.set(true, forKey: migrationKey)
        } else if !defaults.bool(forKey: migrationKey) {
            initialMetrics.insert(.ai)
            defaults.set(DisplayMetric.allCases.filter { initialMetrics.contains($0) }.map(\.rawValue),
                         forKey: "visibleMetrics")
            defaults.set(true, forKey: migrationKey)
        }
        visibleMetrics = initialMetrics
        metricOrder = DisplayMetric.restoredOrder(defaults.stringArray(forKey: "metricOrder") ?? [])
        popoverTabOrder = PopoverTab.restoredOrder(defaults.stringArray(forKey: "popoverTabOrder") ?? [])
        let aiUsageEnabled = defaults.object(forKey: "automaticAIUsageEnabled") as? Bool ?? true
        automaticAIUsageEnabled = aiUsageEnabled
        quotaEffectTrigger = defaults.string(forKey: "quotaEffectTrigger").flatMap(QuotaEffectTrigger.init(rawValue:)) ?? .off
        let savedEffect = defaults.string(forKey: "quotaEffect")
        quotaEffect = savedEffect == "random" ? nil : (savedEffect.flatMap(QuotaEffect.init(rawValue:)) ?? .corona)
        let provider = defaults.string(forKey: "aiMenuBarProvider").flatMap(AIMenuBarProviderSource.init(rawValue:)) ?? .automatic
        aiMenuBarWindow = defaults.string(forKey: "aiMenuBarWindow").flatMap(AIMenuBarWindowPreference.init(rawValue:)) ?? .automatic
        aiMenuBarTopSlot = defaults.string(forKey: "aiMenuBarTopSlot").flatMap(AIMenuBarSlotContent.init(rawValue:)) ?? .remainingPercent
        aiMenuBarBottomSlot = defaults.string(forKey: "aiMenuBarBottomSlot").flatMap(AIMenuBarSlotContent.init(rawValue:)) ?? .resetTime
        aiMenuBarSelection = (provider, provider == .automatic ? nil : defaults.string(forKey: "aiMenuBarBucket"))
        aiQuotaReport = aiUsageEnabled ? AIQuotaSnapshotCache.restore(from: defaults) : nil
        addedSettingsProviders = Set((defaults.stringArray(forKey: Self.addedSettingsProvidersKey) ?? [])
            .compactMap(SettingsProvider.init(rawValue:)))
        hiddenSettingsProviders = Set((defaults.stringArray(forKey: Self.hiddenSettingsProvidersKey) ?? [])
            .compactMap(SettingsProvider.init(rawValue:)))
        let mode = defaults.string(forKey: "proxyMode").flatMap(ProxyConfiguration.Mode.init(rawValue:)) ?? .automatic
        let scheme = defaults.string(forKey: "proxyScheme").flatMap(ProxyConfiguration.Scheme.init(rawValue:)) ?? .http
        let host = defaults.string(forKey: "proxyHost").flatMap(ProxyConfiguration.normalizedHost) ?? ProxyConfiguration.defaultHost
        let port = defaults.object(forKey: "proxyPort") as? Int ?? ProxyConfiguration.defaultPort
        proxy = ProxyConfiguration(mode: mode, scheme: scheme, host: host, port: port,
                                   secret: mode == .loopback ? ((try? KeychainSecret.proxy.read()) ?? "") : "")
        if let database {
            historyWriter = HistoryWriter(database: database)
        } else {
            do {
                let directory = try FileManager.default.url(for: .applicationSupportDirectory,
                    in: .userDomainMask, appropriateFor: nil, create: true).appending(path: "PulseAtlas", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                historyWriter = HistoryWriter(database: try HistoryDatabase(
                    path: directory.appending(path: "traffic.sqlite3").path, dates: dates))
            } catch {
                historyWriter = HistoryWriter(database: nil)
            }
        }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let stored = self.defaults.object(forKey: "automaticAIUsageEnabled") as? Bool ?? true
                if stored != self.automaticAIUsageEnabled {
                    self.automaticAIUsageEnabled = stored
                }
            }
        }
    }

    func handleTitlebarDoubleClick(_ event: NSEvent, layout: WindowLayout) -> Bool {
        guard event.type == .leftMouseDown, event.clickCount == 2, fillOnTitlebarDoubleClick,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              let window = event.window, let screen = window.screen?.visibleFrame,
              !window.styleMask.contains(.fullScreen), !window.isMiniaturized, window.attachedSheet == nil
        else { return false }

        let point = event.locationInWindow
        guard point.y >= window.contentLayoutRect.maxY, point.y < window.frame.height,
              point.x >= 0, point.x < window.frame.width else { return false }
        for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            if let button = window.standardWindowButton(type), button.convert(button.bounds, to: nil).contains(point) {
                return false
            }
        }
        for accessory in window.titlebarAccessoryViewControllers {
            if accessory.view.convert(accessory.view.bounds, to: nil).contains(point) { return false }
        }

        // AppKit autosaves the filled frame, so keep the pre-fill size separately for each window.
        let key = layout.sizeBeforeFillKey
        let minimum = window.minSize
        let filled = WindowLayout.reachableFrame(screen, visibleFrames: [screen], minimumSize: minimum)
        let target: NSRect
        if window.frame == filled {
            let saved = defaults.string(forKey: key).map(NSSizeFromString) ?? .zero
            let standard = window.frameRect(forContentRect: NSRect(origin: .zero, size: layout.contentSize)).size
            let size = [saved, standard].first {
                $0.width >= minimum.width && $0.height >= minimum.height &&
                $0.width <= screen.width && $0.height <= screen.height && $0 != screen.size
            } ?? minimum
            target = WindowLayout.centeredFrame(size: size, in: screen, minimumSize: minimum)
        } else {
            defaults.set(NSStringFromSize(window.frame.size), forKey: key)
            target = filled
        }
        window.setFrame(target, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        return true
    }

    func refreshLoginItemStatus() {
        let status = SMAppService.mainApp.status
        if status != loginItemStatus { loginItemError = nil }
        loginItemStatus = status
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        loginItemError = nil
        refreshLoginItemStatus()
        guard enabled != loginItemRegistered else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            loginItemError = L10n.text("无法更新登录项。请检查系统设置并重试。")
        }
        refreshLoginItemStatus()
    }

    isolated deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        resourceTask?.cancel()
        aiQuotaTask?.cancel()
        aiQuotaInFlight?.cancel()
        for task in tasks.values { task.cancel() }
        processTask?.cancel()
        saving?.cancel()
    }

    func selectPopoverTab(_ tab: PopoverTab) {
        popoverTab = tab
    }

    /// Switches the main window directly to the unified AI usage view.
    func openAIUsageAnalytics() {
        utilitiesPage = .ai
    }

    /// Switches the main window directly to the embedded Settings view.
    ///
    /// - Parameter page: Optional settings tab to select.
    func openSettings(_ page: SettingsPage? = nil) {
        if let page {
            settingsPage = page
            settingsProvider = nil
        }
        utilitiesPage = .settings
    }

    /// Switches the main window to a provider's Settings page.
    ///
    /// - Parameter provider: Provider connection to configure.
    func openSettings(provider: SettingsProvider) {
        settingsProvider = provider
        utilitiesPage = .settings
    }

    /// Adds a provider to the persisted Settings provider list.
    ///
    /// - Parameter provider: Provider connection to keep visible in Settings.
    func addSettingsProvider(_ provider: SettingsProvider) {
        let inserted = addedSettingsProviders.insert(provider).inserted
        let restored = hiddenSettingsProviders.remove(provider) != nil
        guard inserted || restored else { return }
        persistSettingsProviders()
    }

    /// Removes a provider from the Settings list without deleting its stored key or local login.
    ///
    /// The provider stays hidden from detection and automatic key imports until it is added again.
    ///
    /// - Parameter provider: Provider connection to remove from the Settings list.
    func removeSettingsProvider(_ provider: SettingsProvider) {
        let removed = addedSettingsProviders.remove(provider) != nil
        let hidden = hiddenSettingsProviders.insert(provider).inserted
        guard removed || hidden else { return }
        persistSettingsProviders()
        if settingsProvider == provider { settingsProvider = nil }
    }

    /// Returns whether a provider belongs in the Settings provider list.
    ///
    /// - Parameters:
    ///   - provider: Provider connection to test.
    ///   - detected: Automatic providers currently discovered on this Mac.
    /// - Returns: `true` when the provider is not hidden and was detected or explicitly added.
    func showsSettingsProvider(_ provider: SettingsProvider, detected: Set<SettingsProvider>) -> Bool {
        !hiddenSettingsProviders.contains(provider) &&
            (detected.contains(provider) || addedSettingsProviders.contains(provider))
    }

    private func persistSettingsProviders() {
        defaults.set(addedSettingsProviders.map(\.rawValue).sorted(), forKey: Self.addedSettingsProvidersKey)
        defaults.set(hiddenSettingsProviders.map(\.rawValue).sorted(), forKey: Self.hiddenSettingsProvidersKey)
    }

    /// Imports API-key providers already configured in Keychain into the persisted provider list.
    func importKeyConfiguredProviders() async {
        let accounts = await Task.detached(priority: .utility) {
            KeychainSecret.accounts(service: KeychainSecret.aiService)
        }.value
        var inserted = false
        for provider in SettingsProvider.allCases where !provider.isAutomatic {
            guard !addedSettingsProviders.contains(provider), !hiddenSettingsProviders.contains(provider) else { continue }
            let account = provider.accountService?.rawValue ?? provider.apiKeyAccount
            guard let account, accounts.contains(account), addedSettingsProviders.insert(provider).inserted else { continue }
            inserted = true
        }
        if inserted {
            persistSettingsProviders()
        }
    }

    func playQuotaEffect() {
        showQuotaEffect?(quotaEffect ?? QuotaEffect.allCases.randomElement() ?? .corona)
    }

    private func clearQuotaEffects() {
        quotaResets = QuotaResetTracker()
        showQuotaEffect?(nil)
    }

    func updateAIQuotaReport(_ report: AIAgentDiscovery.Report?, now: Date = .now) {
        guard automaticAIUsageEnabled else { return }
        let play = quotaResets.accept(report, selection: aiMenuBarConfiguration, trigger: quotaEffectTrigger, now: now)
        aiQuotaReport = report?.carryingForwardQuota(from: aiQuotaReport)
        AIQuotaSnapshotCache.store(aiQuotaReport, in: defaults)
        updatePlacement?()
        if play { playQuotaEffect() }
    }

    func saveAIKey(_ key: String, for service: AIAccountService) async throws {
        try await AIAccountClient.shared.store(key, for: service)
        // Discard any response that was started under the previous key.
        aiQuotaInFlight?.cancel()
        aiQuotaInFlight = nil
        aiQuotaManualRefreshInProgress = false
        switch service {
        case .openCodeGo:
            quotaResets.forget(.openCodeGo)
            aiQuotaReport?.accounts.openCodeGo = nil
            aiQuotaReport?.accounts.cachedOpenCodeGo = nil
        case .deepSeek: aiQuotaReport?.accounts.deepSeek = nil
        }
        updatePlacement?()
        Task { await refreshAIQuota(rescan: true) }
    }

    // A tab closing must not cancel a refresh shared with the menu bar.
    func refreshAIQuota(rescan: Bool = false) async {
        guard automaticAIUsageEnabled else { return }
        if let running = aiQuotaInFlight {
            await running.value
            return
        }
        aiQuotaManualRefreshInProgress = rescan
        let task = Task { [weak self, loadAIUsage] in
            guard !Task.isCancelled else { return }
            let report = await loadAIUsage(true, rescan)
            guard !Task.isCancelled else { return }
            self?.updateAIQuotaReport(report)
            self?.aiQuotaInFlight = nil
            self?.aiQuotaManualRefreshInProgress = false
        }
        aiQuotaInFlight = task
        await task.value
    }

    func refreshAIQuotaIfStale(now: Date = .now) async {
        if let report = aiQuotaReport, now.timeIntervalSince(report.refreshedAt) < Self.aiQuotaInterval { return }
        await refreshAIQuota()
    }

    func selectAIMenuBarBucket(_ bucket: AIUsageSnapshot.Provider) {
        guard let source = AIMenuBarProviderSource(provider: bucket.provider) else { return }
        aiMenuBarSelection = (source, bucket.id)
    }

    /// Computes the formatted two-line AI menu bar readout using current settings.
    ///
    /// - Parameter now: Reference timestamp for countdown and expiration checks.
    /// - Returns: Formatted menu bar readout.
    func aiMenuBarReadout(now: Date = .now) -> AIMenuBarReadout {
        AIMenuBarFormatting.readout(
            from: aiQuotaReport,
            configuration: aiMenuBarConfiguration,
            enabled: automaticAIUsageEnabled,
            now: now
        )
    }

    private func refreshAIQuotaPolling() {
        guard isMonitoring, automaticAIUsageEnabled else {
            aiQuotaTask?.cancel()
            aiQuotaTask = nil
            aiQuotaInFlight?.cancel()
            aiQuotaInFlight = nil
            aiQuotaManualRefreshInProgress = false
            aiQuotaNextRefresh = nil
            return
        }
        guard aiQuotaTask == nil else { return }
        aiQuotaTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshAIQuota()
                guard !Task.isCancelled else { return }
                self?.aiQuotaNextRefresh = .now.addingTimeInterval(Self.aiQuotaInterval)
                do { try await Task.sleep(for: .seconds(Self.aiQuotaInterval)) } catch { return }
            }
        }
    }

    func showMetric(_ metric: DisplayMetric, enabled: Bool) {
        if enabled {
            visibleMetrics.insert(metric)
        } else {
            visibleMetrics.remove(metric)
        }
    }

    func moveMetric(_ metric: DisplayMetric, to position: Int) {
        let order = DisplayMetric.reordered(metricOrder, moving: metric, to: position)
        guard order != metricOrder else { return }
        metricOrder = order
    }

    /// Moves a tab to a new zero-based position in the popover and Live Details tab bar.
    ///
    /// - Parameters:
    ///   - tab: The tab to move.
    ///   - position: The target index in `popoverTabOrder`.
    func movePopoverTab(_ tab: PopoverTab, to position: Int) {
        let order = PopoverTab.reordered(popoverTabOrder, moving: tab, to: position)
        guard order != popoverTabOrder else { return }
        popoverTabOrder = order
    }

    func reading(_ source: TrafficSource) -> CurrentReading {
        guard source == .applications else { return readings[source] ?? CurrentReading() }
        let native = reading(.processes)
        let proxy = reading(.mihomo)
        guard native.state == .live || proxy.state == .live else { return native }
        let rows = ApplicationTraffic.merge(native: native.state == .live ? native.rows : [],
                                            proxy: proxy.state == .live ? proxy.rows : nil)
        return CurrentReading(state: .live, rows: rows)
    }

    func resume() {
        isMonitoring = true
        generation += 1
        for source in TrafficSource.collectors { launch(source) }
        refreshAIQuotaPolling()
        resourceTask?.cancel()
        resourceTask = Task { [weak self] in
            await self?.resourceReader.reset()
            while !Task.isCancelled {
                let next = ContinuousClock.now.advanced(by: .seconds(2))
                do {
                    guard let reader = self?.resourceReader else { return }
                    let reading = await reader.sample()
                    guard !Task.isCancelled, let self else { return }
                    self.applicationResources = reading
                    self.resourcesUnavailable = reading == nil
                    if let reading, reading.elapsed > 0 {
                        self.historyWriter.enqueue(reading, to: \.resources, rows: reading.rows.count)
                    }
                    if let reading {
                        let minute = HistoryCalendar.minuteStart(reading.timestamp)
                        if self.latestMemoryMinute != minute,
                           self.historyWriter.enqueue(reading, to: \.memory, rows: reading.rows.count) {
                            self.latestMemoryMinute = minute
                        }
                    }
                }
                do { try await ContinuousClock().sleep(until: next) } catch { break }
            }
        }
        if database != nil, saving == nil {
            saving = Task { [weak historyWriter] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { break }
                    await historyWriter?.flush()
                }
            }
        }
    }

    func suspend() {
        isMonitoring = false
        clearQuotaEffects()
        trafficAlerts.interrupt()
        refreshAIQuotaPolling()
        resourceTask?.cancel()
        resourceTask = nil
        applicationResources = nil
        resourcesUnavailable = false
        for task in tasks.values { task.cancel() }
        processTask?.cancel()
        tasks.removeAll()
        trackers.removeAll()
        readings.removeAll()
        hardware = Hardware()
        sampledAt = nil
        if proxy.mode == .off { readings[.mihomo] = CurrentReading(state: .off) }
        updateStatus?()
    }

    func finish() async {
        let currentTasks = Array(tasks.values)
        let currentProcessTask = processTask
        suspend()
        for task in currentTasks { await task.value }
        await currentProcessTask?.value
        processTask = nil
        let currentSave = saving
        currentSave?.cancel()
        saving = nil
        await currentSave?.value
        await historyWriter.flush()
        await liveActivity.stop()
    }

    func changeProxy(mode: ProxyConfiguration.Mode, scheme: ProxyConfiguration.Scheme,
                     host: String, port: Int, secret: String) throws {
        let hostValue: String
        let portValue: Int
        if mode == .loopback {
            guard let validHost = ProxyConfiguration.normalizedHost(host),
                  (1...65535).contains(port), !secret.contains(where: \.isNewline) else {
                throw CollectorError.invalidResponse
            }
            try KeychainSecret.proxy.store(secret)
            hostValue = validHost
            portValue = port
        } else {
            hostValue = ProxyConfiguration.normalizedHost(host) ?? self.proxy.host
            portValue = (1...65535).contains(port) ? port : self.proxy.port
        }
        proxy = ProxyConfiguration(mode: mode, scheme: scheme, host: hostValue, port: portValue,
                                   secret: mode == .loopback ? secret : "")
        defaults.set(mode.rawValue, forKey: "proxyMode")
        defaults.set(scheme.rawValue, forKey: "proxyScheme")
        defaults.set(hostValue, forKey: "proxyHost")
        defaults.set(portValue, forKey: "proxyPort")
        launch(.mihomo)
    }

    func activitySnapshot() -> ActivitySnapshot? {
        guard let date = sampledAt, Date.now.timeIntervalSince(date) < 4 else { return nil }
        let speed = reading(.interfaces).bytesPerSecond
        return ActivitySnapshot(cpu: hardware.cpu, memory: hardware.memoryPercent, battery: hardware.battery?.percent,
                                batterySymbol: hardware.battery?.symbol, download: MetricText.rate(speed?.down), upload: MetricText.rate(speed?.up), sampledAt: date)
    }

    private func launch(_ source: TrafficSource) {
        if source == .processes {
            launchProcessTraffic()
            return
        }
        tasks[source]?.cancel()
        tasks[source] = nil
        trackers[source] = CounterTracker(source: source)
        if source == .mihomo, proxy.mode == .off {
            readings[source] = CurrentReading(state: .off)
            return
        }
        readings[source] = CurrentReading()
        let config = proxy
        let epoch = generation
        tasks[source] = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                let next = ContinuousClock.now.advanced(by: .seconds(source.interval))
                await self?.sample(source, config: config, generation: epoch)
                do { try await ContinuousClock().sleep(until: next) } catch { break }
            }
        }
    }

    private func launchProcessTraffic() {
        trafficAlerts.interrupt()
        readings[.processes] = CurrentReading()
        let predecessor = processTask
        predecessor?.cancel()
        let epoch = generation
        processTask = Task { [weak self] in
            // A canceled session must finish reaping its child before a replacement can start.
            await predecessor?.value
            var delay: Double = 1
            while !Task.isCancelled, self != nil {
                let collector = NettopCollector()
                var healthyReports = 0
                do {
                    for try await interval in collector.intervals {
                        guard !Task.isCancelled, self?.generation == epoch else { break }
                        self?.publish(interval, source: .processes)
                        healthyReports += 1
                        if healthyReports >= 3 { delay = 1 }
                    }
                } catch {
                    // The bounded worker reports malformed, stalled or unhealthy streams here.
                }
                await collector.stop()
                guard !Task.isCancelled, self?.generation == epoch else { return }
                self?.trafficAlerts.interrupt()
                self?.readings[.processes] = CurrentReading(state: .unavailable)
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                delay = min(30, delay * 2)
            }
        }
    }

    private func sample(_ source: TrafficSource, config: ProxyConfiguration, generation: Int) async {
        do {
            let interval: TrafficInterval?
            switch source {
            case .interfaces:
                let (hardware, measured) = await reader.read(generation: generation)
                guard !Task.isCancelled else { return }
                self.hardware = hardware
                let now = Date.now
                sampledAt = now
                recordHardware(hardware, at: now)
                guard let measured else { throw CollectorError.unavailable }
                interval = trackers[source]?.accept(measured)
            case .processes, .applications:
                return
            case .mihomo:
                let snapshot = try await Mihomo.sample(config)
                guard !Task.isCancelled else { return }
                interval = trackers[source]?.accept(snapshot)
            }
            guard !Task.isCancelled else { return }
            publish(interval, source: source)
        } catch {
            guard !Task.isCancelled else { return }
            trackers[source]?.reset()
            if source == .processes { trafficAlerts.interrupt() }
            let failedAuth = (error as? CollectorError) == .authentication
            readings[source] = CurrentReading(state: failedAuth ? .authentication : .unavailable)
        }
        if source == .interfaces { updateStatus?() }
    }

    private func publish(_ interval: TrafficInterval?, source: TrafficSource) {
        guard let interval else {
            if source == .processes { trafficAlerts.interrupt() }
            readings[source] = CurrentReading()
            updateStatus?()
            return
        }
        let rows = interval.rows.map { row in
            TrafficRow(app: row.app, bytes: row.bytes.rate(over: interval.elapsed), destinations: row.destinations.map {
                DestinationTraffic(endpoint: $0.endpoint, bytes: $0.bytes.rate(over: interval.elapsed))
            }, direct: row.direct?.rate(over: interval.elapsed),
               initiators: row.initiators.mapValues { $0.rate(over: interval.elapsed) }.filter { $0.value.bytes != Bytes() })
        }
        readings[source] = CurrentReading(state: .live, rows: rows.sorted { $0.bytes.total > $1.bytes.total })
        if source == .processes { trafficAlerts.accept(interval) }
        historyWriter.enqueue((source, interval), to: \.traffic,
                              rows: interval.rows.reduce(0) { $0 + 1 + $1.destinations.count
                                  + ($1.direct.map { 1 + $0.targets.count } ?? 0)
                                  + $1.initiators.values.reduce(0) { $0 + 1 + $1.targets.count } })
    }

    private func recordHardware(_ hardware: Hardware, at now: Date) {
        guard database != nil else { return }
        let elapsed = latestUtilizationSample.map { now.timeIntervalSince($0) }
        if elapsed.map({ $0 < 0 || $0 >= UtilizationSample.interval }) ?? true {
            let sample = UtilizationSample(date: now, memory: hardware.memoryPercent, gpu: hardware.gpu, cpu: hardware.cpu)
            if historyWriter.enqueue(sample, to: \.utilization) { latestUtilizationSample = now }
        }

        if let battery = hardware.battery {
            let sample = BatterySample(date: now, percent: battery.percent,
                                       powerSource: battery.powerSource, state: battery.state)
            guard latestBatterySample.map(sample.shouldFollow) ?? true else { return }
            if historyWriter.enqueue(sample, to: \.battery) { latestBatterySample = sample }
        }
    }
}

enum MetricText {
    static func rate(_ bytes: UInt64?, compact: Bool = true) -> String {
        guard let bytes else { return "—" }
        return size(bytes, compact: compact) + "/s"
    }

    static func size(_ bytes: UInt64, compact: Bool = false) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB", "EB"]
        var value = Double(bytes)
        var unit = 0
        while value >= 1000, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        let digits = unit == 0 || value >= 100 ? 0 : value >= 10 ? 1 : 2
        return value.formatted(.number.locale(L10n.locale).precision(.fractionLength(0...digits)).grouping(.never))
            + (compact ? "" : " ") + units[unit]
    }

    static func memory(_ bytes: UInt64) -> String {
        let gibibyte: Double = 1_073_741_824
        if Double(bytes) >= gibibyte { return decimal(Double(bytes) / gibibyte, unit: "GiB") }
        return decimal(Double(bytes) / 1_048_576, unit: "MiB")
    }

    static func power(_ milliwatts: Double?) -> String {
        decimal(milliwatts, unit: "mW")
    }

    static func energy(_ joules: Double?) -> String {
        decimal(joules, unit: "J")
    }

    static func cpuTime(_ seconds: Double?) -> String {
        guard let seconds else { return "—" }
        if seconds < 1 { return decimal(seconds, unit: "s") }
        return Duration.seconds(seconds)
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated).locale(L10n.locale))
    }

    static func decimal(_ value: Double?, unit: String, space: Bool = true) -> String {
        guard let value else { return "—" }
        let format = FloatingPointFormatStyle<Double>.number.locale(L10n.locale)
        return value.formatted(format.precision(.fractionLength(0...2))) + (space ? " " : "") + unit
    }

    static func percent(_ value: Int?) -> String {
        value.map { "\($0)%" } ?? "—"
    }
}
