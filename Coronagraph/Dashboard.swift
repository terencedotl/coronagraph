import AppKit
import ServiceManagement
import SwiftUI

struct Dashboard: View {
    private static let controlsHeight: CGFloat = 44
    private static let footerHeight: CGFloat = 32
    static let size = CGSize(width: WindowLayout.overview.contentSize.width,
                             height: WindowLayout.overview.contentSize.height + controlsHeight)
    static let contentInset: CGFloat = 18
    static let sectionSpacing: CGFloat = 10
    static let iconButtonSize: CGFloat = 26
    static let valueFont: Font = .system(size: 23, weight: .medium).monospacedDigit()
    let monitor: Monitor
    var showStatistics: () -> Void
    var showSettings: () -> Void
    var openAIUsage: (() -> Void)? = nil
    var quit: (() -> Void)? = nil
    var inlineControls = true
    @State private var initialAI: Bool

    init(monitor: Monitor,
         showStatistics: @escaping () -> Void,
         showSettings: @escaping () -> Void,
         openAIUsage: (() -> Void)? = nil,
         quit: (() -> Void)? = nil,
         inlineControls: Bool = true,
         showsAI: Bool = false) {
        self.monitor = monitor
        self.showStatistics = showStatistics
        self.showSettings = showSettings
        self.openAIUsage = openAIUsage
        self.quit = quit
        self.inlineControls = inlineControls
        _initialAI = State(initialValue: showsAI)
    }

    private var activeTab: PopoverTab {
        initialAI ? .ai : monitor.popoverTab
    }

    private var tabBinding: Binding<PopoverTab> {
        Binding(
            get: { activeTab },
            set: { newTab in
                initialAI = false
                monitor.selectPopoverTab(newTab)
            }
        )
    }

    private var openAIUsageAction: () -> Void {
        if let openAIUsage { return openAIUsage }
        return {
            monitor.openAIUsageAnalytics()
            showStatistics()
        }
    }

    private var openStatisticsAction: () -> Void {
        if activeTab == .ai {
            return openAIUsageAction
        }
        return {
            monitor.utilitiesPage = nil
            showStatistics()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if inlineControls {
                DashboardControls(monitor: monitor, tabSelection: tabBinding,
                                  showStatistics: openStatisticsAction, showSettings: showSettings)
                    .frame(height: Self.controlsHeight)
                Divider()
            }
            if activeTab == .ai {
                ScrollView {
                    AIAllowancePanel(
                        compact: true,
                        monitor: monitor,
                        visible: inlineControls ? monitor.monitorPopoverVisible : monitor.overviewWindowVisible
                    )
                    .padding(.horizontal, Self.contentInset)
                    .padding(.vertical, 12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                StatisticsView(monitor: monitor, page: activeTab.dashboardPage ?? monitor.page)
                    .padding(.horizontal, Self.contentInset)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            if quit != nil {
                Divider()
                footer
            }
        }
        .environment(\.locale, L10n.locale)
        .frame(minWidth: Self.size.width, maxWidth: inlineControls ? Self.size.width : .infinity,
               minHeight: inlineControls ? Self.size.height : WindowLayout.overview.contentSize.height,
               maxHeight: inlineControls ? Self.size.height : .infinity)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 4)
            if let quit {
                Button("退出", action: quit)
                    .buttonStyle(.plain)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("退出 Coronagraph")
                    .help("退出 Coronagraph")
            }
        }
        .padding(.horizontal, Self.contentInset)
        .frame(height: Self.footerHeight)
    }
}

struct DashboardControls: View {
    @Bindable var monitor: Monitor
    var tabSelection: Binding<PopoverTab>? = nil
    var showStatistics: () -> Void
    var showSettings: () -> Void
    var compact = false

    private var activeSelection: Binding<PopoverTab> {
        tabSelection ?? $monitor.popoverTab
    }

    var body: some View {
        HStack(spacing: 8) {
            DashboardPageTabs(tabs: monitor.popoverTabOrder, selection: activeSelection, compact: compact)
                .id(monitor.appLanguage)
                .frame(maxWidth: .infinity)

            Divider().frame(height: 18)

            HStack(spacing: 2) {
                Button(action: {
                    if activeSelection.wrappedValue == .ai {
                        monitor.openAIUsageAnalytics()
                    } else {
                        monitor.utilitiesPage = nil
                    }
                    showStatistics()
                }) {
                    Image(systemName: "chart.bar.xaxis")
                        .frame(width: Dashboard.iconButtonSize, height: Dashboard.iconButtonSize)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("打开主窗口")
                .help("打开主窗口")

                Button(action: showSettings) {
                    Image(systemName: "gearshape")
                        .frame(width: Dashboard.iconButtonSize, height: Dashboard.iconButtonSize)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("设置")
                .help("设置")
            }
            .font(.system(size: 14, weight: .medium))
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, compact ? 10 : Dashboard.contentInset)
        .environment(\.locale, L10n.locale)
    }
}

private struct DashboardPageTabs: View {
    let tabs: [PopoverTab]
    @Binding var selection: PopoverTab
    let compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                DashboardPageTabButton(tab: tab, isSelected: selection == tab, compact: compact) {
                    selection = tab
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(compact ? 2 : 3)
        .background {
            RoundedRectangle(cornerRadius: compact ? 8 : 10, style: .continuous)
                .fill(Color.primary.opacity(0.055))
        }
        .overlay {
            RoundedRectangle(cornerRadius: compact ? 8 : 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: selection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("页面"))
    }
}

private struct DashboardPageTabButton: View {
    let tab: PopoverTab
    let isSelected: Bool
    let compact: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: compact ? 0 : 3) {
                if !compact {
                    Image(systemName: tab.symbol)
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 13)
                        .accessibilityHidden(true)
                }
                Text(tab.title)
                    .font(.system(size: compact ? 11.5 : 12.5, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, compact ? 4 : 5)
            .padding(.vertical, compact ? 3 : 4)
            .frame(maxWidth: .infinity)
            .background {
                RoundedRectangle(cornerRadius: compact ? 6 : 7, style: .continuous)
                    .fill(background)
            }
            .contentShape(RoundedRectangle(cornerRadius: compact ? 6 : 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(tab.accessibilityTitle)
        .accessibilityLabel(Text(verbatim: tab.accessibilityTitle))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var foreground: Color {
        if isSelected { return .white }
        return isHovering ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor)
    }

    private var background: Color {
        if isSelected { return .accentColor }
        return isHovering ? Color.primary.opacity(0.07) : .clear
    }
}

enum ResourceMetric: ResourceTableColumn {
    case memory, cpu, power, time, energy, averageMemory, averageCPU, peakMemory, gpuActivity, gpuShare

    var width: CGFloat {
        switch self {
        case .time: 164
        case .memory, .averageMemory, .peakMemory: 124
        case .cpu, .power, .energy, .averageCPU, .gpuActivity, .gpuShare: 100
        }
    }

    func value(_ row: ApplicationResourceUsage) -> Double? {
        switch self {
        case .memory, .averageMemory: row.memoryBytes.map(Double.init)
        case .peakMemory: row.memoryPeakBytes.map(Double.init)
        case .gpuActivity: row.gpuActivity
        case .gpuShare: row.gpuShare
        case .cpu, .averageCPU: row.cpuPercent
        case .power: row.cpuMilliwatts
        case .time: row.cpuSeconds
        case .energy: row.cpuJoules
        }
    }

    var title: String {
        switch self {
        case .memory: L10n.text("内存")
        case .cpu: L10n.text("CPU")
        case .averageMemory: L10n.text("平均内存")
        case .peakMemory: L10n.text("峰值内存")
        case .gpuActivity: L10n.text("GPU 活动计数")
        case .gpuShare: L10n.text("活动占比")
        case .averageCPU: L10n.text("平均 CPU")
        case .power: L10n.text("CPU 功耗")
        case .time: L10n.text("CPU 时间")
        case .energy: L10n.text("CPU 能耗")
        }
    }

    var help: LocalizedStringKey {
        switch self {
        case .memory, .time: ""
        case .peakMemory: "已保存的分钟快照中的最大值。"
        case .gpuActivity, .gpuShare: "仅统计驱动可观测的 GPU 活动；占比是已观测应用间的相对占比，不是整机 GPU 利用率。"
        case .averageMemory: "平均值基于 App 有采样的时段。"
        case .averageCPU: "按已记录的采样时长计算，早期记录可能缺少空闲采样。"
        case .cpu: "100% 表示一个 CPU 核心满载。"
        case .power: "App 的 CPU 功耗为采样期间的平均值。"
        case .energy: "CPU 能耗为累计值。"
        }
    }

    func text(_ row: ApplicationResourceUsage) -> String {
        switch self {
        case .memory, .averageMemory: row.memoryBytes.map(MetricText.memory) ?? "—"
        case .peakMemory: row.memoryPeakBytes.map(MetricText.memory) ?? "—"
        case .gpuActivity: row.gpuActivity.map { $0.formatted(.number.notation(.compactName).precision(.fractionLength(0...1))) } ?? "—"
        case .gpuShare: MetricText.decimal(row.gpuShare, unit: "%", space: false)
        case .cpu, .averageCPU: MetricText.decimal(row.cpuPercent, unit: "%", space: false)
        case .power: MetricText.power(row.cpuMilliwatts)
        case .time: MetricText.cpuTime(row.cpuSeconds)
        case .energy: MetricText.energy(row.cpuJoules)
        }
    }
}

struct ResourceUsageList: View {
    let rows: [ApplicationResourceUsage]
    let metrics: [ResourceMetric]
    @State private var sort: MetricOrder<ResourceMetric>

    init(rows: [ApplicationResourceUsage], metric: ResourceMetric, secondary: ResourceMetric? = nil,
         tertiary: ResourceMetric? = nil) {
        self.rows = rows
        metrics = [metric] + [secondary, tertiary].compactMap { $0 }
        _sort = State(initialValue: MetricOrder(metric))
    }

    var body: some View {
        ResourceTable(rows: sort.sorted(rows, app: \.app) { $1.value($0) }, metrics: metrics, sort: $sort,
                      nameTitle: "应用", application: \.app, value: { $1.text($0) }) { _ in EmptyView() }
    }
}

protocol ResourceTableColumn: Hashable {
    var width: CGFloat { get }
    var title: String { get }
    var help: LocalizedStringKey { get }
}

struct ResourceTable<Row: Identifiable, Column: ResourceTableColumn, MenuContent: View>: View {
    let rows: [Row]
    let metrics: [Column]
    @Binding var sort: MetricOrder<Column>
    let nameTitle: LocalizedStringKey
    let application: (Row) -> Application
    let value: (Row, Column) -> String
    var actionWidth: CGFloat?
    @ViewBuilder var menu: (Row) -> MenuContent

    private let columnSpacing: CGFloat = 10

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: columnSpacing) {
                Text(nameTitle).padding(.leading, UsageName.nameInset)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ForEach(metrics, id: \.self) { metric in
                    MetricSortHeader(title: metric.title, width: metric.width, column: metric, sort: $sort)
                        .help(metric.help)
                }
                if let actionWidth { Color.clear.frame(width: actionWidth, height: 1).accessibilityHidden(true) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        let app = application(row)
                        HStack(spacing: columnSpacing) {
                            UsageName(name: app.displayName, app: app)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            ForEach(metrics, id: \.self) { metric in
                                let formatted = value(row, metric)
                                Text(formatted).monospacedDigit().fixedSize()
                                    .frame(width: metric.width, alignment: .trailing)
                                    .accessibilityLabel(Text(metric.title + " " + formatted))
                            }
                            if let actionWidth {
                                menu(row).frame(width: actionWidth, alignment: .trailing)
                            }
                        }
                        .font(.callout)
                        .padding(.vertical, 5)
                        .frame(minHeight: 31)
                        .accessibilityElement(children: actionWidth == nil ? .combine : .contain)
                        Divider()
                    }
                }
            }
        }
    }
}

private struct MetricSortHeader<Column: Equatable>: View {
    let title: String
    let width: CGFloat
    let column: Column
    @Binding var sort: MetricOrder<Column>

    var body: some View {
        let active = sort.metric == column
        Button {
            sort.select(column)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: active ? (sort.descending ? "chevron.down" : "chevron.up") : "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(active ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                Text(title).fixedSize()
            }
            .frame(width: width, alignment: .trailing)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(active ? (sort.descending ? Text("降序") : Text("升序")) : Text(""))
    }
}

struct TrafficDisplayRow: Identifiable {
    let row: TrafficRow
    let components: [TrafficRow]
    var isServiceTarget = false
    var id: String { row.id }

    static func usesTargetRanking(_ row: TrafficRow) -> Bool {
        row.app.bundleIdentifier == nil && row.app.name == "nsurlsessiond"
    }

    static func grouped(_ rows: [TrafficRow], source: TrafficSource,
                        targets: [String: [DestinationTraffic]] = [:]) -> [Self] {
        guard source == .applications else { return rows.map { Self(row: $0, components: []) } }
        var visible: [Self] = []
        var unidentified: [TrafficRow] = []
        for row in rows {
            if !row.app.hasKnownIdentity && row.id != Application.all.id {
                unidentified.append(row)
            } else if usesTargetRanking(row) {
                let breakdown = row.destinationBreakdown(targets[row.id] ?? row.destinations)
                if breakdown.known.isEmpty {
                    visible.append(Self(row: row, components: []))
                } else {
                    for target in breakdown.known {
                        let app = Application(id: "display:service-target:\(row.id):\(target.endpoint)",
                                              name: "\(target.endpoint) · \(row.app.displayName)")
                        visible.append(Self(row: .init(app: app, bytes: target.bytes), components: [], isServiceTarget: true))
                    }
                    if breakdown.unattributed != Bytes() {
                        let app = Application(id: "display:service-remainder:\(row.id)",
                                              name: "\(row.app.displayName) · \(L10n.text("未归因目标"))")
                        visible.append(Self(row: .init(app: app, bytes: breakdown.unattributed), components: [], isServiceTarget: true))
                    }
                }
            } else {
                visible.append(Self(row: row, components: []))
            }
        }
        if !unidentified.isEmpty {
            let total = unidentified.reduce(Bytes()) { $0 + $1.bytes }
            let app = Application(id: "display:unidentified-traffic", name: L10n.text("未知流量"))
            let components = unidentified.sorted {
                $0.bytes.total == $1.bytes.total ? $0.id < $1.id : $0.bytes.total > $1.bytes.total
            }
            visible.append(Self(row: TrafficRow(app: app, bytes: total), components: components))
        }
        return visible
    }
}

struct UsageList: View {
    private enum Column { case download, upload, total }

    struct DestinationHistory {
        let database: HistoryDatabase
        let period: HistoryPeriod
        let refreshedAt: Date
        var source: TrafficSource = .processes
    }

    private struct ServiceRequest: Equatable {
        let period: HistoryPeriod
        let refreshedAt: Date
        let appIDs: [String]
    }

    let rows: [TrafficRow]
    let realtime: Bool
    var showsDestinations: Bool
    var destinationHistory: DestinationHistory?
    var source: TrafficSource
    @State private var sort: MetricOrder<Column>
    @State private var expandedApp: String?
    @State private var serviceTargets: (request: ServiceRequest, targets: [String: [DestinationTraffic]])?

    init(rows: [TrafficRow], realtime: Bool, showsDestinations: Bool = false,
         destinationHistory: DestinationHistory? = nil, source: TrafficSource = .processes) {
        self.rows = rows
        self.realtime = realtime
        self.showsDestinations = showsDestinations
        self.destinationHistory = destinationHistory
        self.source = source
        _sort = State(initialValue: MetricOrder(realtime ? .download : .total))
    }

    var body: some View {
        let appIDs = source == .applications ? rows.filter(TrafficDisplayRow.usesTargetRanking).map(\.id).sorted() : []
        let request: ServiceRequest? = destinationHistory.flatMap { history in
            appIDs.isEmpty ? nil : ServiceRequest(period: history.period, refreshedAt: history.refreshedAt, appIDs: appIDs)
        }
        let targets = serviceTargets?.request == request ? serviceTargets?.targets ?? [:] : [:]
        let sorted = sort.sorted(TrafficDisplayRow.grouped(rows, source: source, targets: targets), app: \.row.app) { entry, column in
            switch column {
            case .download: entry.row.bytes.down
            case .upload: entry.row.bytes.up
            case .total: entry.row.bytes.total
            }
        }
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(source == .applications ? L10n.text("应用 / 目标") : L10n.text("应用"))
                    .padding(.leading, UsageName.nameInset + (showsDestinations ? 24 : 0))
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let request, serviceTargets?.request != request {
                    ProgressView().controlSize(.small).accessibilityLabel("正在加载历史")
                }
                MetricSortHeader(title: L10n.text("下载"), width: realtime ? 94 : 76, column: .download, sort: $sort)
                MetricSortHeader(title: L10n.text("上传"), width: realtime ? 94 : 76, column: .upload, sort: $sort)
                if !realtime {
                    MetricSortHeader(title: L10n.text("合计"), width: 76, column: .total, sort: $sort)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(sorted) { entry in
                        let row = entry.row
                        if entry.isServiceTarget {
                            appRow(row)
                                .padding(.leading, showsDestinations ? 24 : 0)
                                .help(row.app.displayName)
                        } else if showsDestinations || !entry.components.isEmpty {
                            Button {
                                expandedApp = expandedApp == row.id ? nil : row.id
                            } label: {
                                appRow(row, expanded: expandedApp == row.id)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(expandedApp == row.id ? Text("收起") : Text("展开"))
                            .help(entry.components.isEmpty ? rowHelp(row) : Text("无法确认所属应用的流量与网卡差额合计，展开查看组成。"))
                            if expandedApp == row.id {
                                if entry.components.isEmpty {
                                    DestinationUsage(row: row, realtime: realtime, history: destinationHistory, source: source)
                                } else {
                                    unidentifiedDetails(entry.components)
                                }
                            }
                        } else {
                            appRow(row)
                        }
                        Divider()
                    }
                }
            }
        }
        .task(id: request) {
            guard let request, let history = destinationHistory else { return }
            var targets: [String: [DestinationTraffic]] = [:]
            for row in rows where request.appIDs.contains(row.id) {
                guard !Task.isCancelled else { return }
                if let result = try? await history.database.destinationHistory(appID: row.id, period: request.period, source: source),
                   result.total == row.bytes {
                    targets[row.id] = result.rows
                }
            }
            if !Task.isCancelled { serviceTargets = (request, targets) }
        }
    }

    private func rowHelp(_ row: TrafficRow) -> Text {
        if row.executors != nil { return Text("Show executing programs and destinations") }
        return switch row.id {
        case Application.unknown.id, Application.unattributed.id:
            Text("已观测到流量，但无法可靠归属到应用。")
        case Application.unattributedProxy.id:
            Text("代理进程有流量，但缺少可用于归因的代理连接记录。")
        case Application.unexplainedLink.id:
            Text("网卡实测流量与应用估算的正差额，可能包含协议开销和采集遗漏。")
        default: Text("查看目标地址")
        }
    }

    private func unidentifiedDetails(_ components: [TrafficRow]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("流量组成").font(.caption).foregroundStyle(.secondary)
            ForEach(components) { component in
                UsageColumns(name: component.app.displayName,
                    down: realtime ? MetricText.rate(component.bytes.down, compact: false) : MetricText.size(component.bytes.down),
                    up: realtime ? MetricText.rate(component.bytes.up, compact: false) : MetricText.size(component.bytes.up),
                    total: realtime ? nil : MetricText.size(component.bytes.total))
                    .font(.caption).foregroundStyle(.secondary)
                    .help(rowHelp(component))
            }
            if components.contains(where: { $0.id == Application.unexplainedLink.id }) {
                Text("网卡差额可能包含协议开销或采集遗漏，不代表已确认的应用流量。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.leading, 24 + UsageName.nameInset)
        .padding(.vertical, 6)
    }

    private func appRow(_ row: TrafficRow, expanded: Bool? = nil) -> some View {
        let name = row.executors.map { children in
            let tools = Set(children.map(\.app.displayName)).sorted().joined(separator: ", ")
            return "\(row.app.displayName) · \(tools)"
        } ?? row.app.displayName
        return UsageColumns(name: name,
                     down: realtime ? MetricText.rate(row.bytes.down, compact: false) : MetricText.size(row.bytes.down),
                     up: realtime ? MetricText.rate(row.bytes.up, compact: false) : MetricText.size(row.bytes.up),
                     app: row.app, total: realtime ? nil : MetricText.size(row.bytes.total), expanded: expanded, compactName: true)
            .font(.callout)
            .frame(minHeight: 31)
    }
}

struct TrafficDetailList: View {
    let rows: [TrafficRow]
    let source: TrafficSource
    let realtime: Bool
    var history: UsageList.DestinationHistory? = nil
    @Binding var byTarget: Bool
    @State private var loaded: (request: TargetRequest, targets: [String: [DestinationTraffic]]?)?

    private struct TargetRequest: Hashable {
        let range: DateInterval
        let refreshed: Date
        let source: TrafficSource
    }

    @State private var expandedTarget: String?

    var body: some View {
        let request = history.map { TargetRequest(range: $0.period.range, refreshed: $0.refreshedAt, source: source) }
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    modePicker
                    provenance.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 6) {
                    modePicker
                    provenance
                }
            }
            if !byTarget {
                UsageList(rows: rows, realtime: realtime, showsDestinations: true,
                          destinationHistory: history, source: source)
            } else if let request {
                if let loaded, loaded.request == request {
                    if let targets = loaded.targets { targetRows(targets) }
                    else { Text("无法读取目标地址历史").font(.caption).foregroundStyle(.secondary) }
                } else {
                    ProgressView().controlSize(.small)
                }
            } else {
                targetRows(Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.destinations) }))
            }
        }
        .task(id: byTarget ? request : nil) {
            guard byTarget, let history, let request else { return }
            let targets = try? await history.database.trafficTargets(source: source, period: history.period)
            guard !Task.isCancelled else { return }
            loaded = (request, targets)
        }
    }

    private var modePicker: some View {
        Picker("流量明细", selection: $byTarget) {
            Text("按应用").tag(false)
            Text("按目标").tag(true)
        }
        .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
    }

    private var provenance: some View {
        Text(L10n.text(source == .applications ? "原生与代理流量去重估算；目标为地址或代理报告的域名。"
                      : source == .mihomo ? "域名或地址来自 Mihomo 报告；不代表完整网页地址。"
                      : "本机连接目标为 IP 地址及端口；反向 DNS 不代表实际网站。"))
            .font(.caption2).foregroundStyle(.secondary)
    }

    private func targetRows(_ targets: [String: [DestinationTraffic]]) -> some View {
        let ranked = TrafficTargetGroup.ranked(rows, targets: targets)
        return VStack(spacing: 0) {
            UsageColumns(name: L10n.text("目标 / 应用"), down: L10n.text("下载"), up: L10n.text("上传"),
                         total: realtime ? nil : L10n.text("合计"))
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(ranked) { target in
                        let endpoint = target.endpoint ?? L10n.text("未归因目标")
                        let expanded = expandedTarget == target.id
                        Button {
                            expandedTarget = expanded ? nil : target.id
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 5) {
                                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                        .font(.caption2).foregroundStyle(.secondary)
                                    Text(endpoint).font(.callout).lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 0)
                                }.help(endpoint)
                                targetValues(name: L10n.text("应用数") + " " + target.rows.count.formatted(),
                                             bytes: target.bytes)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(expanded ? Text("收起") : Text("展开"))
                        if expanded {
                            ForEach(target.rows) { row in
                                targetValues(name: row.app.displayName, bytes: row.bytes)
                                    .padding(.vertical, 4).padding(.leading, 12)
                            }
                        }
                        Divider()
                    }
                }
            }
        }
    }

    private func targetValues(name: String, bytes: Bytes) -> some View {
        UsageColumns(name: name,
                     down: realtime ? MetricText.rate(bytes.down, compact: false) : MetricText.size(bytes.down),
                     up: realtime ? MetricText.rate(bytes.up, compact: false) : MetricText.size(bytes.up),
                     total: realtime ? nil : MetricText.size(bytes.total), compactName: true)
            .font(.caption)
    }

}

struct DestinationUsage: View {
    private struct Request: Equatable {
        let appID: String
        let period: HistoryPeriod
        let refreshedAt: Date
    }

    let row: TrafficRow
    let realtime: Bool
    let history: UsageList.DestinationHistory?
    var source: TrafficSource = .processes
    @State private var loaded: (request: Request, result: (total: Bytes, rows: [DestinationTraffic], executors: [TrafficRow]?)?)?
    @State private var lookedUp: [String: String] = [:]
    @State private var lookingUp: String?

    var body: some View {
        let request = history.map { Request(appID: row.id, period: $0.period, refreshedAt: $0.refreshedAt) }
        VStack(alignment: .leading, spacing: 5) {
            if let request {
                if loaded?.request == request {
                    if let result = loaded?.result {
                        if result.total == row.bytes {
                            details(TrafficRow(app: row.app, bytes: row.bytes, destinations: result.rows,
                                               executors: result.executors))
                        } else {
                            Text("目标地址记录已更新，等待统计刷新").font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("无法读取目标地址历史").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel("正在加载历史")
                }
            } else {
                details(row)
            }
        }
        .padding(.leading, 24 + UsageName.nameInset)
        .padding(.vertical, 6)
        .task(id: request) {
            guard let request, let history else { return }
            let result = try? await history.database.destinationHistory(appID: request.appID, period: request.period, source: history.source)
            if !Task.isCancelled { loaded = (request, result) }
        }
    }

    @ViewBuilder private func details(_ entry: TrafficRow) -> some View {
        let programs = entry.executionBreakdown
        if programs.isEmpty {
            Text(L10n.text(source == .mihomo ? "Mihomo 报告目标" : "目标地址"))
                .font(.caption).foregroundStyle(.secondary)
            destinationRows(entry)
        } else {
            Text("Executing programs").font(.caption).foregroundStyle(.secondary)
            ForEach(programs) { program in
                columns(program.app.displayName, bytes: program.bytes).fontWeight(.medium)
                destinationRows(program).padding(.leading, 12)
            }
        }
    }

    @ViewBuilder private func destinationRows(_ program: TrafficRow) -> some View {
        let breakdown = program.destinationBreakdown(program.destinations)
        ForEach(breakdown.known.sorted {
            $0.bytes.total == $1.bytes.total ? $0.endpoint < $1.endpoint : $0.bytes.total > $1.bytes.total
        }) { target in
            VStack(alignment: .leading, spacing: 3) {
                columns(target.endpoint, bytes: target.bytes)
                if source != .processes && (source != .applications ||
                    !(target.endpoint.hasPrefix("[") || target.endpoint.split(separator: ":").count == 2)) {
                    EmptyView()
                } else if let hostname = lookedUp[target.endpoint] {
                    if hostname.isEmpty {
                        Text("没有反向 DNS 名称")
                    } else {
                        Text("反向 DNS：\(hostname)").textSelection(.enabled)
                    }
                } else if lookingUp == target.endpoint {
                    Text("正在反查")
                } else {
                    Button("反查名称") { lookup(target.endpoint) }
                        .buttonStyle(.link).foregroundStyle(Color.accentColor)
                        .disabled(lookingUp != nil)
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            .help("反查名称来自系统 DNS，可能不同于实际访问的网站。")
        }
        if breakdown.unattributed != Bytes() {
            columns(L10n.text("未归因目标"), bytes: breakdown.unattributed).foregroundStyle(.secondary)
        }
    }

    private func columns(_ name: String, bytes: Bytes) -> some View {
        UsageColumns(name: name,
            down: realtime ? MetricText.rate(bytes.down, compact: false) : MetricText.size(bytes.down),
            up: realtime ? MetricText.rate(bytes.up, compact: false) : MetricText.size(bytes.up),
            total: realtime ? nil : MetricText.size(bytes.total), compactName: true)
            .font(.caption)
    }

    private func lookup(_ endpoint: String) {
        guard lookingUp == nil else { return }
        lookingUp = endpoint
        Task {
            let name = await Task.detached(priority: .utility) { ProcessTraffic.reverseName(for: endpoint) }.value
            lookedUp[endpoint] = name ?? ""
            lookingUp = nil
        }
    }
}

struct UsageColumns: View {
    var name: String
    var down: String
    var up: String
    var app: Application? = nil
    var total: String? = nil
    var expanded: Bool? = nil
    var compactName = false

    var body: some View {
        HStack(spacing: 10) {
            if let expanded {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(width: 14)
                    .accessibilityHidden(true)
            }
            UsageName(name: name, app: app)
                .lineLimit(compactName ? 1 : nil)
                .truncationMode(compactName ? .middle : .tail)
                .help(name)
            Spacer(minLength: 0)
            Text(down).monospacedDigit().fixedSize().frame(width: total == nil ? 94 : 76, alignment: .trailing)
                .accessibilityLabel("下载 \(down)")
            Text(up).monospacedDigit().fixedSize().frame(width: total == nil ? 94 : 76, alignment: .trailing)
                .accessibilityLabel("上传 \(up)")
            if let total {
                Text(total).monospacedDigit().fixedSize().frame(width: 76, alignment: .trailing)
                    .accessibilityLabel("合计 \(total)")
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct UsageName: View {
    private static let iconSize: CGFloat = 16
    private static let iconSpacing: CGFloat = 8
    static let nameInset = iconSize + iconSpacing
    private static let icons: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 200
        return cache
    }()

    let name: String
    let app: Application?
    @State private var resolvedIcon: NSImage?

    var body: some View {
        HStack(spacing: Self.iconSpacing) {
            if let app {
                let identifier = app.bundleIdentifier
                let cachedIcon = identifier.flatMap { Self.icons.object(forKey: $0 as NSString) }
                Group {
                    if let icon = cachedIcon ?? resolvedIcon {
                        Image(nsImage: icon).resizable().scaledToFit()
                    } else {
                        Image(systemName: "app.dashed")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: Self.iconSize, height: Self.iconSize)
                .accessibilityHidden(true)
                .task(id: identifier) {
                    if let identifier { await loadIcon(identifier) }
                }
            }

            Text(name)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(app?.id == Application.unknown.id ? .secondary : .primary)
        }
        .help(name)
    }

    private func loadIcon(_ identifier: String) async {
        let key = identifier as NSString
        if let cached = Self.icons.object(forKey: key) {
            resolvedIcon = cached
            return
        }

        let icon = await Task.detached(priority: .utility) { () -> NSImage? in
            if let icon = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first?.icon {
                return icon
            }
            let workspace = NSWorkspace.shared
            return workspace.urlForApplication(withBundleIdentifier: identifier).map {
                workspace.icon(forFile: $0.path)
            }
        }.value
        guard let icon else { return }
        Self.icons.setObject(icon, forKey: key)
        if !Task.isCancelled { resolvedIcon = icon }
    }
}

struct StatisticsView: View {
    struct Query: Hashable {
        let page: DashboardPage
        let batteryEnergy: Bool
        let onlyBattery: Bool
    }

    struct Trend {
        let range: DateInterval
        let title: LocalizedStringKey
        let samples: [HistoryTrend.Sample]
        let scale: HistoryTrend.Scale
        var secondary: [HistoryTrend.Sample] = []
        var missing: [DateInterval] = []
    }

    struct Point: Equatable {
        let query: Query
        let minute: Date
        let refreshed: Date
    }

    enum Detail {
        case resources([ApplicationResourceUsage])
        case traffic(TrafficHistory)
        case unavailable
    }

    let monitor: Monitor
    let page: DashboardPage
    var liveOnly = false

    @State private var byTarget = false
    @State private var batteryEnergy = false
    @State private var onlyBattery = false
    @State private var inspection = HistoryTrend.Inspection()
    @State private var trend: (query: Query, data: Trend, refreshed: Date)?
    @State private var detail: (point: Point, data: Detail)?

    var body: some View {
        let query = Query(page: page, batteryEnergy: batteryEnergy, onlyBattery: onlyBattery)
        let point = trend.flatMap { current in
            current.query == query ? inspection.minute.map { Point(query: query, minute: $0, refreshed: current.refreshed) } : nil
        }
        VStack(alignment: .leading, spacing: 8) {
            summary
            if liveOnly {
                Divider()
                if page == .memory {
                    LiveMemoryProcessesPanel(active: monitor.mainWindowVisible)
                } else {
                    Text("实时应用").font(.headline).accessibilityAddTraits(.isHeader)
                    liveDetails
                }
            } else {
                recent(query, point: point)
            }
        }
        .environment(\.calendar, monitor.dates.calendar)
        .environment(\.timeZone, monitor.dates.calendar.timeZone)
        .environment(\.locale, L10n.locale)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func recent(_ query: Query, point: Point?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if page == .battery {
                HStack {
                    Picker("图表指标", selection: $batteryEnergy) {
                        Text("电量").tag(false)
                        Text("CPU 能耗").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().controlSize(.small)
                    Toggle("仅电池供电", isOn: $onlyBattery).controlSize(.small)
                }
            }
            if let trend, trend.query == query {
                let data = trend.data
                HistoryTrend(title: data.title, metric: data.title, samples: data.samples, range: data.range,
                             maximumGap: data.scale == .percent ? 150 : 60, height: 98,
                             scale: data.scale, inspection: $inspection, showsSampleReadout: true,
                             secondarySamples: data.secondary, missingRanges: data.missing, dataRange: data.range)
                    .id(query)
            } else {
                Text(L10n.text(monitor.database == nil ? "历史暂不可用" : "正在加载历史"))
                    .font(.caption).foregroundStyle(.secondary).frame(height: 116)
            }
            Divider()
            HStack {
                if let point {
                    Text(L10n.text(inspection.hover == nil ? "已选分钟" : "预览分钟")).foregroundStyle(.secondary)
                    Text(point.minute.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: L10n.locale,
                        calendar: monitor.dates.calendar, timeZone: monitor.dates.calendar.timeZone))).monospacedDigit()
                } else {
                    Text("实时应用").fontWeight(.medium)
                    Spacer()
                    Text("悬停预览，单击固定").foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if inspection.pinned != nil {
                    Button("清除选点") { inspection = .init() }.buttonStyle(.link)
                }
            }.font(.caption)
            if let point {
                if let detail, detail.point == point {
                    historical(detail.data, point: point)
                } else {
                    ProgressView().controlSize(.small)
                }
            } else {
                liveDetails
            }
        }
        .task(id: query) { await load(query) }
        .task(id: point) { if let point { await inspect(point) } }
        .onChange(of: query) { inspection = .init() }
    }

    @ViewBuilder private var summary: some View {
        switch page {
        case .memory: MemorySummary(monitor: monitor)
        case .cpu, .gpu:
            VStack(alignment: .leading, spacing: 5) {
                Text(L10n.text(page == .cpu ? "CPU 使用率" : "GPU 利用率")).font(.caption).foregroundStyle(.secondary)
                Text(MetricText.percent(page == .cpu ? monitor.hardware.cpu : monitor.hardware.gpu))
                    .font(Dashboard.valueFont).fixedSize()
            }
        case .battery: BatterySummary(monitor: monitor)
        case .traffic: NetworkSummary(monitor: monitor)
        }
    }

    @ViewBuilder private func resources(_ rows: [ApplicationResourceUsage], historical: Bool) -> some View {
        switch page {
        case .memory: ResourceUsageList(rows: rows, metric: .memory)
        case .cpu: ResourceUsageList(rows: rows, metric: historical ? .time : .cpu,
                                    secondary: historical ? .averageCPU : .power)
        case .gpu:
            Text("GPU 活动计数来自驱动，占比仅基于可观测应用。").font(.caption2).foregroundStyle(.secondary)
            let observed = rows.filter { $0.gpuActivity != nil }
            if observed.isEmpty {
                Text("暂无可观测的应用 GPU 数据").font(.caption).foregroundStyle(.secondary)
            } else {
                ResourceUsageList(rows: observed, metric: .gpuActivity, secondary: .gpuShare)
            }
        case .battery:
            Text("应用 CPU 能耗估算，不代表整机电池耗电。").font(.caption2).foregroundStyle(.secondary)
            if historical && onlyBattery {
                Text("仅计入已确认电池供电的完整分钟。").font(.caption2).foregroundStyle(.secondary)
            }
            let observed = rows.filter { historical ? $0.cpuJoules != nil : $0.cpuMilliwatts != nil }
            if observed.isEmpty {
                Text("所选时段暂无记录").font(.caption).foregroundStyle(.secondary)
            } else {
                ResourceUsageList(rows: observed, metric: historical ? .energy : .power)
            }
        case .traffic: EmptyView()
        }
    }

    @ViewBuilder private var liveDetails: some View {
        if page == .traffic {
            let reading = monitor.reading(.applications)
            if !reading.rows.isEmpty {
                TrafficDetailList(rows: reading.rows, source: .applications, realtime: true, byTarget: $byTarget)
            } else {
                Text(reading.state == .live ? L10n.text("当前无应用流量") : reading.state.title)
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else if page == .battery && onlyBattery && (monitor.hardware.battery?.powerSource != .battery || monitor.hardware.battery?.state != .discharging) {
            Text("当前未确认使用电池供电。").font(.caption).foregroundStyle(.secondary)
        } else if let snapshot = monitor.applicationResources {
            resources(snapshot.rows, historical: false).id(page)
        } else {
            Text(L10n.text(monitor.resourcesUnavailable ? "无法读取应用资源使用情况" : "等待采样"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func historical(_ data: Detail, point: Point) -> some View {
        switch data {
        case let .resources(rows):
            if rows.isEmpty && page != .gpu && page != .battery {
                Text("所选时段暂无记录").font(.caption).foregroundStyle(.secondary)
            } else {
                resources(rows, historical: true).id(page)
            }
        case let .traffic(history):
            TrafficReconciliationNote(reconciliation: history.reconciliation)
            if history.rows.isEmpty {
                Text(L10n.text(history.observedSeconds > 0 ? "这段时间没有应用流量" : "这段时间没有应用流量记录"))
                    .font(.caption).foregroundStyle(.secondary)
            } else if let database = monitor.database {
                TrafficDetailList(rows: history.rows, source: .applications, realtime: false,
                    history: .init(database: database, period: .init(range: DateInterval(start: point.minute, duration: 60)),
                                   refreshedAt: point.refreshed, source: .applications), byTarget: $byTarget)
            }
        case .unavailable:
            Text("历史暂不可用").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func load(_ query: Query) async {
        guard let database = monitor.database else { return }
        while !Task.isCancelled {
            let now = Date.now
            let duration: TimeInterval = query.page == .battery ? BatterySample.window : 30 * 60
            let range = HistoryCalendar.recentTimelineRange(at: now, duration: duration)
            do {
                var data: Trend
                switch query.page {
                case .traffic:
                    let combined = try await database.applicationTraffic(period: .init(range: range), now: now, includeRows: false)
                    data = Trend(range: range, title: "应用流量估算（每分钟）",
                        samples: combined.points.map { .init(date: $0.date, value: Double($0.bytes.down)) }, scale: .bytes,
                        secondary: combined.points.map { .init(date: $0.date, value: Double($0.bytes.up)) },
                        missing: combined.history.missing)
                case .battery:
                    if query.batteryEnergy {
                        let points = try await database.energyTrend(in: range, onlyBattery: query.onlyBattery)
                        data = Trend(range: range, title: "CPU 能耗（每分钟）",
                                     samples: points.map { .init(date: $0.date, value: $0.value) }, scale: .energy)
                    } else {
                        let samples = try await database.batteryHistory(in: range)
                        let available = TrendTimeAxis.availableRange(in: range, firstSample: samples.first?.date,
                                                                    minimumSpan: 5 * BatterySample.interval)
                        data = Trend(range: available, title: "电池电量", samples: samples.map(HistoryTrend.Sample.init(battery:)), scale: .percent)
                    }
                case .cpu, .memory, .gpu:
                    let samples = try await database.utilizationHistory(in: range)
                    let values = samples.map { sample in
                        HistoryTrend.Sample(date: sample.date,
                            value: (query.page == .cpu ? sample.cpu : query.page == .memory ? sample.memory : sample.gpu).map(Double.init))
                    }
                    if query.page == .cpu && !values.contains(where: { $0.value != nil }) {
                        let points = try await database.cpuTrend(in: range)
                        data = Trend(range: range, title: "CPU 时间（每分钟）",
                                     samples: points.map { .init(date: $0.date, value: $0.value) }, scale: .cpuTime)
                    } else {
                        data = Trend(range: range, title: query.page == .cpu ? "CPU 使用率" : query.page == .memory ? "内存使用率" : "GPU 利用率",
                                     samples: values, scale: .percent)
                    }
                }
                guard !Task.isCancelled else { return }
                trend = (query, data, now)
                if let pinned = inspection.pinned, pinned < data.range.start { inspection.pinned = nil }
            } catch {
                guard !Task.isCancelled else { return }
                trend = nil
            }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private func inspect(_ point: Point) async {
        guard let database = monitor.database else { return }
        do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
        let period = HistoryPeriod(range: DateInterval(start: point.minute, duration: HistoryCalendar.minute))
        let data: Detail
        do {
            switch point.query.page {
            case .memory: data = try await .resources(database.memoryHistory(at: point.minute))
            case .cpu: data = try await .resources(database.cpuHistory(period: period))
            case .gpu: data = try await .resources(database.gpuHistory(period: period))
            case .battery: data = try await .resources(database.energyHistory(period: period, onlyBattery: point.query.onlyBattery))
            case .traffic: data = try await .traffic(database.history(source: .applications, period: period))
            }
        } catch { data = .unavailable }
        if !Task.isCancelled { detail = (point, data) }
    }
}

private struct NetworkSummary: View {
    let monitor: Monitor
    @State private var today: (period: HistoryPeriod, report: TrafficHistory)?

    var body: some View {
        let reading = monitor.reading(.interfaces)
        let speed = reading.bytesPerSecond
        let period = monitor.dates.period(containing: .now, unit: .day)
        VStack(alignment: .leading, spacing: 7) {
            UsageColumns(name: TrafficSource.interfaces.title, down: L10n.text("下载"), up: L10n.text("上传"))
                .font(.caption).foregroundStyle(.secondary)
            UsageColumns(name: L10n.text("实时网速"), down: MetricText.rate(speed?.down, compact: false),
                         up: MetricText.rate(speed?.up, compact: false))
                .font(.headline)
            if reading.state != .live {
                Text(reading.state.title).font(.caption).foregroundStyle(.secondary)
            }
            let total = today?.period == period ? today?.report.recordedTotal : nil
            UsageColumns(name: L10n.text("今日流量"), down: total.map { MetricText.size($0.down) } ?? "—",
                         up: total.map { MetricText.size($0.up) } ?? "—")
                .font(.callout)
        }
        .task(id: [period.range.start, monitor.lastSavedInterfaceDate]) {
            guard let database = monitor.database else { return }
            do {
                let report = try await database.history(source: .interfaces, period: period)
                if !Task.isCancelled { today = (period, report) }
            } catch {
                if !Task.isCancelled { today = nil }
            }
        }
    }
}

struct TrafficReconciliationNote: View {
    let reconciliation: TrafficReconciliation?

    var body: some View {
        if let reconciliation, reconciliation.excess != Bytes() {
            Text("部分分钟应用估算超出网卡：下载 \(MetricText.size(reconciliation.excess.down)) · 上传 \(MetricText.size(reconciliation.excess.up))")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .help("保留应用观测值；未将超过网卡的流量强制分配或缩减。")
        }
    }
}

struct SettingsSidebar: View {
    @Bindable var monitor: Monitor
    @State private var detectedProviders: Set<SettingsProvider> = []
    @State private var showingAddProvider = false

    private var pages: [SettingsPage] {
        SettingsPage.allCases.filter { $0 != .liveActivity || monitor.liveActivity.isSupported }
    }

    private var providers: [SettingsProvider] {
        SettingsProvider.allCases.filter { monitor.showsSettingsProvider($0, detected: detectedProviders) }
    }

    private var selection: Binding<SettingsSelection?> {
        Binding(
            get: {
                if let provider = monitor.settingsProvider { return .provider(provider) }
                return .page(pages.contains(monitor.settingsPage) ? monitor.settingsPage : .general)
            },
            set: { newValue in
                guard let selection = newValue else { return }
                switch selection {
                case .page(let page):
                    monitor.settingsProvider = nil
                    monitor.settingsPage = page
                case .provider(let service):
                    monitor.settingsProvider = service
                }
            }
        )
    }

    var body: some View {
        List(selection: selection) {
            Button {
                monitor.utilitiesPage = nil
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .frame(width: 16)
                    Text("返回监控")
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                }
                .font(.system(size: 11.5, weight: .medium))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowSeparator(.hidden)

            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(height: 1)
                .padding(.vertical, 2)
                .listRowSeparator(.hidden)
                .accessibilityHidden(true)

            ForEach(pages) { page in
                Label {
                    Text(page.title)
                        .font(.system(size: 12, weight: .medium))
                } icon: {
                    SettingsPageIcon(page: page)
                }
                .padding(.vertical, 3)
                .tag(SettingsSelection.page(page))
            }

            Section {
                ForEach(providers) { provider in
                    Label {
                        Text(verbatim: provider.title)
                            .font(.system(size: 12, weight: .medium))
                    } icon: {
                        SettingsProviderIcon(provider: provider)
                    }
                    .padding(.vertical, 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .contextMenu {
                        Button(role: .destructive) {
                            monitor.removeSettingsProvider(provider)
                        } label: {
                            Label("从列表中移除", systemImage: "trash")
                        }
                    }
                    .tag(SettingsSelection.provider(provider))
                }
                Button {
                    showingAddProvider = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            .frame(width: 16)
                        Text("添加提供商…")
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }
                    .font(.system(size: 12, weight: .medium))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, 3)
                .listRowSeparator(.hidden)
            } header: {
                Text("提供商")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 140, ideal: 168, max: 192)
        .accessibilityLabel("设置")
        .task {
            detectedProviders = SettingsProvider.detectedLocalProviders()
            await monitor.importKeyConfiguredProviders()
        }
        .sheet(isPresented: $showingAddProvider) {
            AddProviderSheet(monitor: monitor)
        }
    }
}

private struct AddProviderSheet: View {
    @Bindable var monitor: Monitor
    @Environment(\.dismiss) private var dismiss

    private var providers: [SettingsProvider] {
        SettingsProvider.allCases.filter { !$0.isAutomatic }
    }

    private var hiddenAutomaticProviders: [SettingsProvider] {
        SettingsProvider.allCases.filter { $0.isAutomatic && monitor.hiddenSettingsProviders.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("添加提供商")
                    .font(.headline)
                Spacer(minLength: 0)
                Button("完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()
            List {
                Section("API 密钥") {
                    ForEach(providers) { provider in
                        let added = monitor.addedSettingsProviders.contains(provider)
                        HStack(spacing: 10) {
                            SettingsProviderIcon(provider: provider)
                            Text(verbatim: provider.title)
                                .font(.system(size: 13, weight: .medium))
                            Spacer(minLength: 8)
                            if added {
                                Label("已添加", systemImage: "checkmark")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Button("添加") {
                                    monitor.addSettingsProvider(provider)
                                    monitor.openSettings(provider: provider)
                                    dismiss()
                                }
                                .controlSize(.small)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }
                if !hiddenAutomaticProviders.isEmpty {
                    Section("自动接入") {
                        ForEach(hiddenAutomaticProviders) { provider in
                            HStack(spacing: 10) {
                                SettingsProviderIcon(provider: provider)
                                Text(verbatim: provider.title)
                                    .font(.system(size: 13, weight: .medium))
                                Spacer(minLength: 8)
                                Button("恢复显示") {
                                    monitor.addSettingsProvider(provider)
                                    monitor.openSettings(provider: provider)
                                    dismiss()
                                }
                                .controlSize(.small)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            }
            .listStyle(.inset)
            Divider()
            Text("自动检测到的 Codex、Claude Code 和 Antigravity 会直接显示在提供商列表中。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .frame(width: 440, height: 520)
    }
}

private struct SettingsPageIcon: View {
    let page: SettingsPage

    var body: some View {
        Image(systemName: page.symbol)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 16, height: 16)
            .background(page.tint, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct SettingsProviderIcon: View {
    let provider: SettingsProvider

    var body: some View {
        AIProviderIconView(provider: provider.iconProvider, size: 13)
            .foregroundStyle(Color(nsColor: .labelColor))
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }
}

private extension SettingsPage {
    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .display: "menubar.rectangle"
        case .ai: "sparkles"
        case .network: "network"
        case .liveActivity: "dot.radiowaves.left.and.right"
        }
    }

    var tint: Color {
        switch self {
        case .general: Color(nsColor: .systemGray)
        case .display: Color(nsColor: .systemBlue)
        case .ai: Color(nsColor: .systemPurple)
        case .network: Color(nsColor: .systemGreen)
        case .liveActivity: Color(nsColor: .systemPink)
        }
    }
}

private struct ReorderDrag<Item> {
    let item: Item
    let distance: CGFloat
}

private struct ReorderableRows<Item: Hashable, RowContent: View>: View {
    let items: [Item]
    let onMove: (Item, Int) -> Void
    let rowContent: (Item, Int, Int) -> RowContent
    private let rowHeight: CGFloat = 36
    @GestureState private var drag: ReorderDrag<Item>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(items: [Item], onMove: @escaping (Item, Int) -> Void,
         @ViewBuilder rowContent: @escaping (Item, Int, Int) -> RowContent) {
        self.items = items
        self.onMove = onMove
        self.rowContent = rowContent
    }

    private var movement: Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.18)
    }

    var body: some View {
        let order = items
        let preview = drag.map { reordered(order, moving: $0) } ?? order
        ZStack(alignment: .topLeading) {
            ForEach(Array(order.enumerated()), id: \.element) { index, item in
                let slot = preview.firstIndex(of: item) ?? index
                let isDragged = drag?.item == item
                let offset = isDragged
                    ? CGFloat(index) * rowHeight + (drag?.distance ?? 0)
                    : CGFloat(slot) * rowHeight

                HStack(spacing: 10) {
                    Image(systemName: "line.3.horizontal")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: rowHeight)
                        .contentShape(Rectangle())
                        .gesture(reorderGesture(for: item, at: index, count: order.count))
                        .accessibilityHidden(true)
                    rowContent(item, index, order.count)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: rowHeight)
                .overlay(alignment: .bottom) {
                    if !isDragged, slot < order.count - 1 { Divider() }
                }
                .background {
                    if isDragged {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color(nsColor: .windowBackgroundColor))
                            .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
                    }
                }
                .offset(y: offset)
                .zIndex(isDragged ? 1 : 0)
                .animation(isDragged ? nil : movement, value: slot)
                .animation(isDragged ? nil : movement, value: isDragged)
            }
        }
        .frame(height: CGFloat(order.count) * rowHeight, alignment: .top)
    }

    private func reordered(_ order: [Item], moving drag: ReorderDrag<Item>) -> [Item] {
        guard let start = order.firstIndex(of: drag.item) else { return order }
        let destination = start + Int((drag.distance / rowHeight).rounded())
        guard order.indices.contains(destination), destination != start else { return order }
        var result = order
        result.remove(at: start)
        result.insert(drag.item, at: destination)
        return result
    }

    private func reorderGesture(for item: Item, at index: Int, count: Int) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .updating($drag) { value, drag, _ in
                drag = preview(for: item, at: index, count: count, translation: value.translation.height)
            }
            .onEnded { value in
                let drag = preview(for: item, at: index, count: count, translation: value.translation.height)
                let destination = index + Int((drag.distance / rowHeight).rounded())
                withAnimation(movement) {
                    onMove(item, destination)
                }
            }
    }

    private func preview(for item: Item, at index: Int, count: Int, translation: CGFloat) -> ReorderDrag<Item> {
        let lower = -CGFloat(index) * rowHeight
        let upper = CGFloat(count - index - 1) * rowHeight
        return ReorderDrag(item: item, distance: min(upper, max(lower, translation)))
    }
}

private struct MetricOrdering: View {
    let monitor: Monitor

    var body: some View {
        ReorderableRows(items: monitor.metricOrder, onMove: { metric, destination in
            monitor.moveMetric(metric, to: destination)
        }) { metric, index, _ in
            Toggle(isOn: Binding(
                get: { monitor.visibleMetrics.contains(metric) },
                set: { monitor.showMetric(metric, enabled: $0) }
            )) {
                HStack(spacing: 8) {
                    Image(systemName: metric.symbol)
                        .frame(width: 22)
                        .accessibilityHidden(true)
                    Text(metric.title)
                }
            }
            .toggleStyle(.switch)
            .accessibilityAction(named: Text("上移")) { monitor.moveMetric(metric, to: index - 1) }
            .accessibilityAction(named: Text("下移")) { monitor.moveMetric(metric, to: index + 1) }
        }
    }
}

private struct PopoverTabOrdering: View {
    let monitor: Monitor

    var body: some View {
        ReorderableRows(items: monitor.popoverTabOrder, onMove: { tab, destination in
            monitor.movePopoverTab(tab, to: destination)
        }) { tab, index, _ in
            HStack(spacing: 8) {
                Image(systemName: tab.symbol)
                    .frame(width: 22)
                    .accessibilityHidden(true)
                Text(tab.title)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAction(named: Text("上移")) { monitor.movePopoverTab(tab, to: index - 1) }
            .accessibilityAction(named: Text("下移")) { monitor.movePopoverTab(tab, to: index + 1) }
        }
    }
}

/// Returns the masked prompt shown when an API key is stored without exposing its length.
private func apiKeyPrompt(saved: Bool) -> Text {
    saved ? Text(verbatim: String(repeating: "•", count: 10)) : Text("API key")
}

private struct AIKeyRow: View {
    let service: AIAccountService
    let monitor: Monitor
    @State private var input = ""
    @State private var saved = false
    @State private var saving = false
    @State private var confirmRemoval = false
    @State private var keyError: LocalizedStringKey?

    private var issue: LocalizedStringKey? {
        if let keyError { return keyError }
        guard saved, let accounts = monitor.aiQuotaReport?.accounts else { return nil }
        switch service {
        case .openCodeGo:
            if case .failure(let error) = accounts.openCodeGo { return error.statusText }
        case .deepSeek:
            if case .failure(let error) = accounts.deepSeek { return error.statusText }
        }
        return nil
    }

    var body: some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: 4) {
                HStack {
                    SecureField("API key", text: $input, prompt: apiKeyPrompt(saved: saved))
                        .labelsHidden()
                        .accessibilityLabel(Text(verbatim: service.name + " " + L10n.text("API key")))
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { if !input.isEmpty { save(input) } }
                    Button(saved ? LocalizedStringKey("Replace") : "Save") { save(input) }
                        .disabled(input.isEmpty)
                    if saved {
                        Button(role: .destructive) { confirmRemoval = true } label: {
                            Image(systemName: "trash")
                        }
                        .accessibilityLabel("Remove API key")
                        .help("Remove API key")
                        .confirmationDialog("Remove API key?", isPresented: $confirmRemoval) {
                            Button("Remove API key", role: .destructive) { save("") }
                        }
                    }
                }
                .disabled(saving)
                if let issue { Text(issue).font(.caption).foregroundStyle(.secondary) }
            }
        } label: {
            Text("API key")
        }
        .task {
            do { saved = try await AIAccountClient.shared.hasKey(service) }
            catch { keyError = "Check Keychain access" }
        }
    }

    private func save(_ input: String) {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.isEmpty || AIAccountService.validKey(key) else {
            keyError = "Check the API key"
            return
        }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await monitor.saveAIKey(key, for: service)
                saved = !key.isEmpty
                self.input = ""
                keyError = nil
            } catch {
                self.keyError = "Check Keychain access"
            }
        }
    }
}

private struct ProviderLoginSettings: View {
    let provider: SettingsProvider
    @Bindable var monitor: Monitor
    @State private var account: ProviderAccountState?
    @State private var working = false
    @State private var confirmLogout = false
    @State private var copied = false
    @State private var actionError: LocalizedStringKey?

    private var agent: AIAgentDiscovery.Agent? {
        switch provider {
        case .codex: .codex
        case .antigravity: .antigravity
        default: nil
        }
    }

    private var finding: AIAgentDiscovery.Finding? {
        guard let agent else { return nil }
        return monitor.aiQuotaReport?.findings.first { $0.agent == agent }
    }

    private var isSignedIn: Bool {
        guard let account else { return false }
        if case .signedIn = account { return true }
        return false
    }

    var body: some View {
        Form {
            Section {
                statusRows
                HStack(spacing: 8) {
                    Button("刷新状态") { Task { await refresh() } }
                        .disabled(working)
                    if isSignedIn {
                        Button("退出登录", role: .destructive) { confirmLogout = true }
                            .disabled(working)
                    }
                    Spacer(minLength: 0)
                    if let command = provider.loginCommand {
                        Button(copied ? LocalizedStringKey("登录命令已复制") : "复制登录命令") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(command, forType: .string)
                            copied = true
                        }
                        .disabled(copied)
                    }
                }
                if let command = provider.loginCommand {
                    Text("在终端运行 \(command) 可登录或切换账号。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let actionError {
                    Text(actionError).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("登录账户")
            } footer: {
                Text("Coronagraph 使用已登录的 \(provider.title) CLI 自动检测接入，不读取或保存登录令牌。")
            }

            Section("自动接入") {
                if !monitor.automaticAIUsageEnabled {
                    Text("自动读取已关闭").foregroundStyle(.secondary)
                } else if let finding {
                    LabeledContent("检测状态", value: finding.presence == .installed ? L10n.text("已安装") : L10n.text("本地记录"))
                    LabeledContent("额度状态") { Text(finding.quota.statusText) }
                } else {
                    Text("尚未检测到此工具。").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .task { await loadAccount() }
        .confirmationDialog("退出登录？", isPresented: $confirmLogout) {
            Button("退出登录", role: .destructive) { Task { await logout() } }
        } message: {
            Text("将从 CLI 移除当前账号的登录状态。")
        }
    }

    @ViewBuilder private var statusRows: some View {
        if let account {
            switch account {
            case .notDetected:
                LabeledContent("状态", value: L10n.text("未检测到 CLI"))
            case .localRecords:
                LabeledContent("状态", value: L10n.text("仅有本地记录"))
            case .signedOut:
                LabeledContent("状态", value: L10n.text("未登录"))
            case .signedIn(let account, let method):
                LabeledContent("状态", value: L10n.text("已登录"))
                if let account { LabeledContent("账号", value: account) }
                if let method { LabeledContent("认证方式", value: method) }
            case .unavailable:
                Text("暂时无法读取登录状态").foregroundStyle(.secondary)
            }
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在检查登录状态").foregroundStyle(.secondary)
            }
        }
    }

    private func loadAccount() async {
        account = await ProviderAccountProbe.load(for: provider)
    }

    private func refresh() async {
        working = true
        defer { working = false }
        actionError = nil
        copied = false
        await monitor.refreshAIQuota(rescan: true)
        account = await ProviderAccountProbe.load(for: provider)
    }

    private func logout() async {
        working = true
        defer { working = false }
        actionError = nil
        guard await ProviderAccountProbe.logout(provider) else {
            actionError = "无法退出登录"
            return
        }
        await monitor.refreshAIQuota(rescan: true)
        account = await ProviderAccountProbe.load(for: provider)
    }
}

private struct ClaudeCodeProviderSettings: View {
    @Bindable var monitor: Monitor

    private var finding: AIAgentDiscovery.Finding? {
        monitor.aiQuotaReport?.findings.first { $0.agent == .claude }
    }

    var body: some View {
        Form {
            Section {
                if !monitor.automaticAIUsageEnabled {
                    Text("自动读取已关闭").foregroundStyle(.secondary)
                } else if let finding {
                    LabeledContent("检测状态", value: finding.presence == .installed ? L10n.text("已安装") : L10n.text("本地记录"))
                    LabeledContent("额度状态") { Text(finding.quota.statusText) }
                } else {
                    Text("尚未检测到此工具。").foregroundStyle(.secondary)
                }
                Text("Coronagraph 自动读取本地 Claude Code 会话记录；登录与账号切换由 Claude Code 自行管理。")
                    .font(.caption).foregroundStyle(.secondary)
            } header: {
                Text("Claude Code")
            }
        }
        .formStyle(.grouped)
    }
}

private struct ProviderAPIKeySettings: View {
    let provider: SettingsProvider
    @State private var input = ""
    @State private var saved = false
    @State private var saving = false
    @State private var confirmRemoval = false
    @State private var status: LocalizedStringKey?

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    VStack(alignment: .trailing, spacing: 4) {
                        HStack {
                            SecureField("API key", text: $input, prompt: apiKeyPrompt(saved: saved))
                                .labelsHidden()
                                .accessibilityLabel(Text(verbatim: provider.title + " " + L10n.text("API key")))
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { if !input.isEmpty { save(input) } }
                            Button(saved ? LocalizedStringKey("Replace") : "Save") { save(input) }
                                .disabled(input.isEmpty)
                            if saved {
                                Button(role: .destructive) { confirmRemoval = true } label: {
                                    Image(systemName: "trash")
                                }
                                .accessibilityLabel("Remove API key")
                                .help("Remove API key")
                                .confirmationDialog("Remove API key?", isPresented: $confirmRemoval) {
                                    Button("Remove API key", role: .destructive) { save("") }
                                }
                            }
                        }
                        .disabled(saving)
                        if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
                    }
                } label: {
                    Text("API key")
                }
            } header: {
                Text(verbatim: provider.title)
            } footer: {
                if provider == .openAIAPI {
                    Text("API keys are verified with OpenAI and stay in Keychain. OpenAI API does not provide ChatGPT or Codex subscription quotas.")
                } else {
                    Text("API keys are verified with the provider and stay in Keychain.")
                }
            }
        }
        .formStyle(.grouped)
        .task { await reload() }
    }

    private func reload() async {
        do {
            saved = try await ProviderAPIKeyClient.shared.hasKey(for: provider)
            if saved {
                status = checkText(await ProviderAPIKeyClient.shared.validateStoredKey(for: provider))
            } else {
                status = nil
            }
        } catch {
            status = "Check Keychain access"
        }
    }

    private func save(_ input: String) {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.isEmpty || AIAccountService.validKey(key) else {
            status = "Check the API key"
            return
        }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await ProviderAPIKeyClient.shared.store(key, for: provider)
                saved = !key.isEmpty
                self.input = ""
                if key.isEmpty {
                    status = nil
                } else {
                    status = checkText(await ProviderAPIKeyClient.shared.validate(key: key, for: provider))
                }
            } catch {
                status = "Check Keychain access"
            }
        }
    }

    private func checkText(_ result: Result<Date, AIAgentDiscovery.QuotaState>?) -> LocalizedStringKey? {
        guard let result else { return nil }
        switch result {
        case .success:
            return "API key verified"
        case .failure(let issue):
            switch issue {
            case .invalidKey: return "Check the API key"
            case .accessDenied: return "API key lacks access"
            case .rateLimited: return "Too many requests"
            case .invalidResponse: return "Invalid API response"
            case .keyUnavailable: return "Check Keychain access"
            case .timedOut: return "Connection timed out"
            case .unavailable: return "Cannot reach the API"
            default: return issue.statusText
            }
        }
    }
}

struct MonitorSettings: View {
    @Bindable var monitor: Monitor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var resetWindowLayouts: () -> Void
    var quit: () -> Void
    @State private var mode: ProxyConfiguration.Mode
    @State private var scheme: ProxyConfiguration.Scheme
    @State private var host: String
    @State private var port: String
    @State private var secret: String
    @State private var proxySecretLoaded: Bool
    @State private var errorMessage: String?

    init(monitor: Monitor, resetWindowLayouts: @escaping () -> Void, quit: @escaping () -> Void) {
        self.monitor = monitor
        self.resetWindowLayouts = resetWindowLayouts
        self.quit = quit
        _mode = State(initialValue: monitor.proxy.mode)
        _scheme = State(initialValue: monitor.proxy.scheme)
        _host = State(initialValue: monitor.proxy.host)
        _port = State(initialValue: String(monitor.proxy.port))
        _secret = State(initialValue: monitor.proxy.mode == .loopback ? monitor.proxy.secret : "")
        _proxySecretLoaded = State(initialValue: monitor.proxy.mode == .loopback)
    }

    var body: some View {
        Group {
            if let provider = monitor.settingsProvider {
                providerSettings(provider)
            } else {
                switch monitor.settingsPage {
                case .general: generalSettings
                case .display: displaySettings
                case .ai: aiSettings
                case .network: networkSettings
                case .liveActivity: activitySettings
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { monitor.refreshLoginItemStatus() }
    }

    private var generalSettings: some View {
        Form {
            Section {
                Picker("语言", selection: $monitor.appLanguage) {
                    ForEach(AppLanguage.allCases, id: \.self) { language in
                        Text(verbatim: language.title).tag(language)
                    }
                }
                .pickerStyle(.menu)
            }
            Section("启动") {
                Toggle("登录时启动", isOn: Binding(
                    get: { monitor.loginItemRegistered },
                    set: { monitor.setLaunchAtLogin($0) }
                ))
                LabeledContent("登录项状态", value: loginStatus)
                if monitor.loginItemStatus == .requiresApproval || monitor.loginItemStatus == .notFound {
                    Button("打开登录项设置") { SMAppService.openSystemSettingsLoginItems() }
                }
                if let error = monitor.loginItemError {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
                Picker("启动时打开", selection: $monitor.startupDestination) {
                    ForEach(StartupDestination.allCases) { Text($0.title).tag($0) }
                }
                Text("仅菜单栏模式仍会在后台采集。").font(.caption).foregroundStyle(.secondary)
            }
            Section("窗口") {
                Picker("程序坞图标", selection: $monitor.dockVisibility) {
                    ForEach(DockVisibility.allCases) { Text($0.title).tag($0) }
                }
                Picker("双击标题栏", selection: $monitor.fillOnTitlebarDoubleClick) {
                    Text("填充屏幕或居中还原").tag(true)
                    Text("跟随系统").tag(false)
                }
                Toggle("独立实时详情保持在前", isOn: $monitor.overviewFloats)
                Picker("实时详情桌面空间", selection: $monitor.overviewSpace) {
                    ForEach(OverviewSpace.allCases) { Text($0.title).tag($0) }
                }
                Button("重置窗口布局", action: resetWindowLayouts)
                Text("恢复窗口默认大小和位置，不影响历史数据。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("默认页面") {
                Picker("实时详情", selection: $monitor.defaultOverviewPage) {
                    ForEach(DashboardPage.allCases) { Text($0.title).tag($0) }
                }
                Picker("主窗口", selection: $monitor.defaultStatisticsPage) {
                    ForEach(DashboardPage.allCases) { Text($0.title).tag($0) }
                }
                Picker("统计时间范围", selection: $monitor.defaultStatisticsRange) {
                    ForEach(HistoryRangeSelection.Preset.allCases, id: \.self) { Text(L10n.text($0.rawValue)).tag($0) }
                }
                Text("默认页面与时间范围用于应用启动后的初始视图。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Button("退出 Coronagraph", action: quit)
            }
        }
        .formStyle(.grouped)
    }

    private var loginStatus: String {
        switch monitor.loginItemStatus {
        case .enabled: L10n.text("已启用")
        case .notRegistered: L10n.text("已关闭")
        case .requiresApproval: L10n.text("需要系统批准")
        case .notFound: L10n.text("登录项不可用")
        @unknown default: L10n.text("登录项不可用")
        }
    }

    private var displaySettings: some View {
        Form {
            Section {
                Picker("显示位置", selection: $monitor.placement) {
                    ForEach(DisplayPlacement.allCases) { placement in
                        Text(placement.title)
                            .tag(placement)
                            .disabled(placement == .notch && !monitor.notchAvailable)
                    }
                }
                if !monitor.notchAvailable {
                    Text("此显示器不支持屏幕顶部中央显示。").foregroundStyle(.secondary)
                }
            }
            Section {
                PopoverTabOrdering(monitor: monitor)
            } header: {
                Text("标签页")
            } footer: {
                Text("拖动左侧手柄调整标签页顺序，弹出小窗与独立实时详情共用此顺序。")
            }
            Section {
                MetricOrdering(monitor: monitor)
                if monitor.visibleMetrics.isEmpty {
                    Text("菜单栏保留 Coronagraph 图标。").foregroundStyle(.secondary)
                }
            } header: {
                Text("显示指标")
            }
        }
        .formStyle(.grouped)
    }

    private var aiSettings: some View {
        Form {
            Section("菜单栏 AI 额度") {
                Toggle("自动读取 AI 额度", isOn: $monitor.automaticAIUsageEnabled)
                Picker("订阅服务商", selection: $monitor.aiMenuBarProvider) {
                    ForEach(AIMenuBarProviderSource.allCases) { Text($0.title).tag($0) }
                }
                .disabled(!monitor.automaticAIUsageEnabled)
                Picker("额度窗口", selection: $monitor.aiMenuBarWindow) {
                    ForEach(AIMenuBarWindowPreference.allCases) { Text($0.title).tag($0) }
                }
                .disabled(!monitor.automaticAIUsageEnabled)
                Picker("上行显示", selection: $monitor.aiMenuBarTopSlot) {
                    ForEach(AIMenuBarSlotContent.allCases) { Text($0.title).tag($0) }
                }
                .disabled(!monitor.automaticAIUsageEnabled)
                Picker("下行显示", selection: $monitor.aiMenuBarBottomSlot) {
                    ForEach(AIMenuBarSlotContent.allCases) { Text($0.title).tag($0) }
                }
                .disabled(!monitor.automaticAIUsageEnabled)
                LabeledContent("预览") {
                    AIMenuBarItemView(readout: monitor.aiMenuBarReadout(now: .now))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
                        )
                }
            }
            Section {
                Picker("Play", selection: $monitor.quotaEffectTrigger) {
                    Text("关闭").tag(QuotaEffectTrigger.off)
                    Text("On quota reset").tag(QuotaEffectTrigger.replenished)
                    Text("Only after running out").tag(QuotaEffectTrigger.exhausted)
                }
                .disabled(!monitor.automaticAIUsageEnabled || reduceMotion)
                Picker("Effect", selection: $monitor.quotaEffect) {
                    ForEach(QuotaEffect.allCases, id: \.self) { effect in
                        Text(verbatim: L10n.text(effect.rawValue)).tag(Optional(effect))
                    }
                    Text("Random").tag(nil as QuotaEffect?)
                }
                Button {
                    monitor.playQuotaEffect()
                } label: {
                    Label("Preview Effect", systemImage: "play.fill")
                }
                .disabled(reduceMotion)
            } header: {
                Text("Quota Reset Effects")
            } footer: {
                if reduceMotion {
                    Text("Effects are paused while Reduce Motion is on.")
                } else if !monitor.automaticAIUsageEnabled {
                    Text("Turn on automatic quota checks to play effects on reset.")
                } else {
                    Text("Effects follow the menu bar provider, pinned group, and quota window. Auto includes all matching quotas.")
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func providerSettings(_ provider: SettingsProvider) -> some View {
        switch provider {
        case .codex, .antigravity:
            ProviderLoginSettings(provider: provider, monitor: monitor)
                .id(provider)
        case .claudeCode:
            ClaudeCodeProviderSettings(monitor: monitor)
        case .openAIAPI, .anthropicAPI, .googleGeminiAPI, .xAI, .openRouter, .mistral, .groq, .together:
            ProviderAPIKeySettings(provider: provider)
                .id(provider)
        case .openCodeGo, .deepSeek:
            if let service = provider.accountService {
                accountKeySettings(service)
            }
        }
    }

    private func accountKeySettings(_ service: AIAccountService) -> some View {
        Form {
            Section {
                AIKeyRow(service: service, monitor: monitor)
            } header: {
                Text(verbatim: service.name)
            } footer: {
                Text("Keys stay in Keychain and are sent only to the corresponding provider to check usage or balance.")
            }
        }
        .formStyle(.grouped)
    }

    private var networkSettings: some View {
        Form {
            TrafficAlertSettings(alerts: monitor.trafficAlerts)
            Section("代理流量归因") {
                Picker("连接方式", selection: $mode) {
                    ForEach(ProxyConfiguration.Mode.allCases) { item in Text(item.title).tag(item) }
                }
                if mode == .loopback {
                    Picker("协议", selection: $scheme) {
                        ForEach(ProxyConfiguration.Scheme.allCases) { item in
                            Text(verbatim: item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    TextField("主机地址", text: $host, prompt: Text(verbatim: ProxyConfiguration.defaultHost))
                    TextField("端口", text: $port, prompt: Text(verbatim: String(ProxyConfiguration.defaultPort)))
                    SecureField("控制器密钥", text: $secret, prompt: Text("可选"))
                    Button("连接", action: save)
                        .disabled(!canConnect || !needsConnection)
                    Text("手动填写 Mihomo 控制器的协议、地址、端口和密钥。密钥保存在钥匙串，HTTPS 使用系统证书校验。")
                        .font(.caption).foregroundStyle(.secondary)
                } else if mode == .automatic {
                    Text("自动识别本机运行的 Mihomo 控制器，无需填写连接参数。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                LabeledContent("连接状态", value: needsConnection ? L10n.text("待连接") : monitor.reading(.mihomo).state.title)
                if let errorMessage { Text(errorMessage).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .onChange(of: mode) {
            errorMessage = nil
            if mode == .loopback {
                if !proxySecretLoaded {
                    proxySecretLoaded = true
                    secret = (try? KeychainSecret.proxy.read()) ?? ""
                }
            } else {
                save()
            }
        }
    }

    private var activitySettings: some View {
        Form {
            Section {
                if let availability = monitor.liveActivity.availability {
                    Text(availability).foregroundStyle(.secondary)
                } else {
                    Button(L10n.text(monitor.liveActivity.isRunning ? "结束实时活动" : "开始实时活动")) { [monitor] in
                        Task { [monitor] in
                            if monitor.liveActivity.isRunning {
                                await monitor.liveActivity.stop()
                            } else {
                                await monitor.liveActivity.start { [weak monitor] in monitor?.activitySnapshot() }
                            }
                        }
                    }
                }
                if let notice = monitor.liveActivity.notice { Text(notice).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
    }

    private var canConnect: Bool {
        ProxyConfiguration.normalizedHost(host) != nil &&
            Int(port).map { (1...65_535).contains($0) } == true
    }

    private var needsConnection: Bool {
        mode == .loopback && (monitor.proxy.mode != mode || monitor.proxy.scheme != scheme ||
            monitor.proxy.host != (ProxyConfiguration.normalizedHost(host) ?? monitor.proxy.host) ||
            monitor.proxy.port != Int(port) || monitor.proxy.secret != secret)
    }

    private func save() {
        do {
            try monitor.changeProxy(mode: mode, scheme: scheme, host: host,
                                    port: Int(port) ?? monitor.proxy.port, secret: secret)
            errorMessage = nil
        } catch {
            errorMessage = L10n.text("无法保存连接设置。请检查端口、密钥和钥匙串访问。")
        }
    }
}

struct TrafficAlertSettings: View {
    @Bindable var alerts: TrafficAlerts

    var body: some View {
        Section("短时流量提醒") {
            Toggle("应用流量过大时提醒", isOn: $alerts.enabled)
            if alerts.enabled {
                Picker("60 秒流量阈值", selection: $alerts.threshold) {
                    ForEach(TrafficAlertThreshold.allCases, id: \.self) { threshold in
                        Text(threshold.title).tag(threshold)
                    }
                }
                Text("按系统进程统计上传与下载之和。同一应用每 5 分钟最多提醒一次。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline) {
                    Text(alerts.authorization.message)
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if alerts.authorization == .notDetermined {
                        Button("允许通知") { alerts.refreshAuthorization(requestIfNeeded: true) }
                    } else if !alerts.authorization.canDeliver && alerts.authorization != .checking {
                        Button("检查权限") { alerts.refreshAuthorization() }
                    }
                }
            } else {
                Text("开启后，在应用最近 60 秒流量达到阈值时发送系统通知。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task { alerts.refreshAuthorization() }
    }
}

struct StatusValue: Equatable, Identifiable {
    var metric: DisplayMetric
    var text: String
    var battery: Battery?
    var aiReadout: AIMenuBarReadout? = nil

    var id: DisplayMetric { metric }
}

struct StatusMetrics: View {
    let values: [StatusValue]
    let isNotch: Bool

    private var columns: [[StatusValue]] {
        var columns: [[StatusValue]] = []
        for value in values {
            if value.metric.isNetwork, columns.last?.last?.metric.isNetwork == true {
                columns[columns.count - 1].append(value)
            } else {
                columns.append([value])
            }
        }
        return columns
    }

    var body: some View {
        HStack(spacing: 8) {
            ForEach(columns, id: \.first?.id) { column in
                if column.count == 1, let single = column.first, single.metric == .ai {
                    AIMenuBarItemView(
                        readout: single.aiReadout ?? AIMenuBarReadout(
                            provider: nil,
                            topText: "--",
                            bottomText: "--",
                            accessibilitySummary: L10n.text("AI 额度"),
                            hasData: false
                        ),
                        isNotch: isNotch
                    )
                } else {
                    VStack(alignment: .trailing, spacing: -1) {
                        ForEach(column, content: metric)
                    }
                }
            }
        }
        .font(.system(size: 10, weight: .medium).monospacedDigit())
        .fixedSize()
        .padding(.horizontal, 8)
        .frame(maxWidth: isNotch ? .infinity : nil, maxHeight: .infinity)
        .foregroundStyle(isNotch ? Color.white : Color.primary)
        .background(alignment: .top) {
            if isNotch {
                UnevenRoundedRectangle(bottomLeadingRadius: 12, bottomTrailingRadius: 12)
                    .fill(.black)
            }
        }
        .accessibilityHidden(true)
    }

    private func metric(_ value: StatusValue) -> some View {
        HStack(spacing: 2) {
            Image(systemName: value.battery?.symbol ?? value.metric.symbol)
                .frame(width: value.metric == .battery ? 20 : 14)
            ZStack(alignment: .trailing) {
                // Rounding at a unit boundary can show four digits.
                Text(verbatim: value.metric.isNetwork ? "1000 MB/s" : "100%").hidden()
                Text(value.text)
            }
        }
    }
}
