import AppKit
import ChronoPicker
import SwiftUI

struct StatisticsWindow: View {
    private struct Query: Hashable {
        let page: DashboardPage
        let selection: HistoryRangeSelection
        var onlyBattery = false

        func matchesMetric(_ other: Query) -> Bool {
            page == other.page && onlyBattery == other.onlyBattery
        }
    }

    private enum Content {
        case cpu([ApplicationResourceUsage], average: Int?, daily: Bool)
        case traffic(network: TrafficHistory, apps: TrafficHistory, daily: Bool)
        case utilization(average: Int?, peak: Int?, memory: MemoryAverageHistory?, gpu: [ApplicationResourceUsage], memorySnapshot: [ApplicationResourceUsage]? = nil)
        case battery(last: BatterySample?, apps: [ApplicationResourceUsage])
        case unavailable
    }

    private struct ChartContent {
        var primary: [HistoryTrend.Sample] = []
        var secondary: [HistoryTrend.Sample] = []
        var missing: [DateInterval] = []

        func clipped(to range: DateInterval) -> ChartContent {
            func clip(_ samples: [HistoryTrend.Sample]) -> [HistoryTrend.Sample] {
                let first = HistoryTrend.insertionIndex(samples, at: range.start)
                let end = HistoryTrend.insertionIndex(samples, at: range.end)
                return Array(samples[first..<end])
            }
            return ChartContent(primary: clip(primary), secondary: clip(secondary), missing: missing.compactMap {
                guard let interval = $0.intersection(with: range), interval.duration > 0 else { return nil }
                return interval
            })
        }

        mutating func append(_ other: ChartContent) {
            primary.append(contentsOf: other.primary)
            secondary.append(contentsOf: other.secondary)
            for interval in other.missing {
                if let last = missing.last, last.end >= interval.start {
                    missing[missing.count - 1].end = max(last.end, interval.end)
                } else { missing.append(interval) }
            }
        }
    }

    private struct ChartRequest: Hashable {
        let page: DashboardPage
        let onlyBattery: Bool
        let range: DateInterval

        func matchesMetric(_ query: Query) -> Bool { page == query.page && onlyBattery == query.onlyBattery }
        func matchesMetric(_ other: ChartRequest) -> Bool { page == other.page && onlyBattery == other.onlyBattery }
    }

    private struct CachedChart {
        let request: ChartRequest
        let content: ChartContent
        let refreshedAt: Date
        var range: DateInterval { request.range }
    }

    private struct PointQuery: Equatable {
        let page: DashboardPage
        let onlyBattery: Bool
        let range: DateInterval

        var isMinute: Bool { range.duration == HistoryCalendar.minute }
    }

    @MainActor private struct Readout {
        let title: LocalizedStringKey
        let value: String
        var font = Dashboard.valueFont
    }

    @Bindable var monitor: Monitor
    var resetWindowLayouts: () -> Void = {}
    var quit: () -> Void = {}
    @State private var byTarget = false
    @State private var cpuTimeChart = false
    @State private var batteryEnergyChart = false
    @State private var onlyBattery = false
    @State private var selection: HistoryRangeSelection = .defaultTimeline
    @State private var range: DateInterval
    @State private var navigationOrigin: HistoryRangeSelection?
    @State private var loaded: (query: Query, content: Content, refreshedAt: Date)?
    @State private var cachedChart: CachedChart?
    @State private var axisRevision = 0
    @State private var inspection = HistoryTrend.Inspection()
    @State private var inspected: (query: PointQuery, content: Content, refreshedAt: Date)?
    @State private var showsRangeEditor = false
    @State private var draftStart = Date.now
    @State private var draftEnd = Date.now

    init(monitor: Monitor, selection: HistoryRangeSelection = .defaultTimeline,
         resetWindowLayouts: @escaping () -> Void = {}, quit: @escaping () -> Void = {}) {
        self.monitor = monitor
        self.resetWindowLayouts = resetWindowLayouts
        self.quit = quit
        _selection = State(initialValue: selection)
        _range = State(initialValue: selection.timelineRange(at: .now, dates: monitor.dates))
    }

    var body: some View {
        let page = monitor.statisticsPage
        let query = Query(page: page, selection: selection, onlyBattery: page == .battery && onlyBattery)
        let point = pointQuery(for: query)
        let chartRequest = ChartRequest(page: query.page, onlyBattery: query.onlyBattery,
                                        range: TrendTimeAxis.bufferedRange(for: range))
        NavigationSplitView {
            if monitor.utilitiesPage == .settings {
                SettingsSidebar(monitor: monitor)
            } else {
                List(selection: Binding<String?>(
                    get: { monitor.utilitiesPage?.rawValue ?? monitor.statisticsPage.rawValue },
                    set: { if let key = $0 {
                        if let page = DashboardPage(rawValue: key) { monitor.statisticsPage = page; monitor.utilitiesPage = nil }
                        else if let utility = UtilitiesPage(rawValue: key) { monitor.utilitiesPage = utility }
                    } }
                )) {
                    ForEach(DashboardPage.allCases) { item in
                        Label(item.title, systemImage: item.symbol).tag(item.rawValue)
                    }
                    Label("存储空间", systemImage: "externaldrive").tag(UtilitiesPage.storage.rawValue)
                    Label("AI 用量", systemImage: "gauge.with.dots.needle.67percent").tag(UtilitiesPage.ai.rawValue)
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor))
                        .frame(height: 1)
                        .padding(.vertical, 4)
                        .listRowSeparator(.hidden)
                        .accessibilityHidden(true)
                    Label("设置", systemImage: "gearshape").tag(UtilitiesPage.settings.rawValue)
                }
                .listStyle(.sidebar)
                .navigationSplitViewColumnWidth(min: 140, ideal: 174, max: 220)
                .accessibilityLabel("监控模块")
            }
        } detail: {
            if let utility = monitor.utilitiesPage {
                switch utility {
                case .ai:
                    ScrollView {
                        AIUsageAnalyticsPanel(monitor: monitor).padding(18)
                    }
                case .storage:
                    ScrollView {
                        StorageSpacePanel(database: monitor.database).padding(18)
                    }
                case .settings:
                    MonitorSettings(monitor: monitor, resetWindowLayouts: resetWindowLayouts, quit: quit)
                }
            } else if monitor.monitorViewMode == .live {
                VStack(alignment: .leading, spacing: 0) {
                    modePicker
                        .padding(.horizontal, Dashboard.contentInset)
                        .padding(.vertical, 8)
                    Divider()
                    StatisticsView(monitor: monitor, page: page, liveOnly: true)
                        .padding(.horizontal, Dashboard.contentInset)
                        .padding(.vertical, 12)
                }
            } else {
                history(query, point: point, chartRequest: chartRequest)
            }
        }
        .onChange(of: page) { inspection = .init() }
        .onChange(of: monitor.monitorViewMode) { inspection = .init() }
        .environment(\.calendar, monitor.dates.calendar)
        .environment(\.timeZone, monitor.dates.calendar.timeZone)
        .environment(\.locale, L10n.locale)
        .frame(minWidth: WindowLayout.statistics.minimumContentSize.width,
               minHeight: WindowLayout.statistics.minimumContentSize.height)
    }

    private var modePicker: some View {
        Picker("查看模式", selection: $monitor.monitorViewMode) {
            Text("实时").tag(MonitorViewMode.live)
            Text("统计").tag(MonitorViewMode.history)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    private func history(_ query: Query, point: PointQuery?, chartRequest: ChartRequest) -> some View {
        let page = query.page
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                modePicker
                rangeControl
                Spacer(minLength: 0)
                Button("清除选点") { inspection = .init() }
                    .disabled(inspection.pinned == nil)
                    .fixedSize()
                Button("跳到现在") {
                    select(.liveTimeline(preferred: monitor.defaultStatisticsRange))
                }
                .fixedSize()
            }
            .buttonStyle(.bordered)
            .font(.callout)
            .controlSize(.regular)
            .padding(.horizontal, Dashboard.contentInset)
            .padding(.vertical, 8)
            Divider()
            VStack(alignment: .leading, spacing: Dashboard.sectionSpacing) {
                if let warning = monitor.historyWarning {
                    Label(warning, systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if page == .traffic {
                    networkSummary(for: query, point: point)
                    Divider()
                }
                HStack(spacing: 12) {
                    Text(page == .traffic ? L10n.text("应用流量估算") : page.title)
                        .font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if page == .cpu {
                        Picker("图表指标", selection: $cpuTimeChart) {
                            Text("CPU 使用率").tag(false)
                            Text("CPU 时间").tag(true)
                        }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    } else if page == .battery {
                        Picker("图表指标", selection: $batteryEnergyChart) {
                            Text("电量").tag(false)
                            Text("CPU 能耗").tag(true)
                        }.pickerStyle(.segmented).labelsHidden().fixedSize()
                        Toggle("仅电池供电", isOn: $onlyBattery)
                    }
                }
                .controlSize(.small)
                .frame(minHeight: Dashboard.iconButtonSize)
                GeometryReader { geometry in
                    VStack(alignment: .leading, spacing: Dashboard.sectionSpacing) {
                        statistics(query, point: point, chartHeight: min(250, max(page == .traffic ? 100 : 118, geometry.size.height * 0.38)))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .padding(.horizontal, Dashboard.contentInset)
            .padding(.vertical, 12)
        }
        .task(id: chartRequest) { await loadChart(chartRequest) }
        .task(id: query) { await load(query) }
        .task(id: point) { if let point { await inspect(point) } }
        .onChange(of: onlyBattery) { inspection = .init() }
        .onChange(of: cpuTimeChart) { inspection = .init() }
        .onChange(of: batteryEnergyChart) { inspection = .init() }
    }

    private var rangeControl: some View {
        Button {
            let displayed = HistoryCalendar.coveringMinutes(range)
            draftStart = displayed.start
            draftEnd = displayed.end
            showsRangeEditor = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "calendar").foregroundStyle(.secondary)
                Text(rangeLabel).monospacedDigit().fontWeight(.medium)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 2)
        }
        .accessibilityLabel("统计周期")
        .accessibilityValue(Text(verbatim: rangeLabel))
        .popover(isPresented: $showsRangeEditor, arrowEdge: .bottom) {
            HistoryDateRangeEditor(start: $draftStart, end: $draftEnd, cancel: {
                showsRangeEditor = false
            }, apply: { interval in
                select(.custom(interval))
            }) {
                HStack(spacing: 8) {
                    ForEach(HistoryRangeSelection.Preset.allCases, id: \.self) { item in
                        Button {
                            select(.preset(item))
                        } label: {
                            Text(L10n.text(item.rawValue)).fixedSize()
                        }
                        .tint(selection == .preset(item) ? Color.accentColor : nil)
                        .accessibilityAddTraits(selection == .preset(item) ? .isSelected : [])
                    }
                }
            }
        }
    }

    private var rangeLabel: String {
        let calendar = monitor.dates.calendar
        let displayed = HistoryCalendar.coveringMinutes(range)
        let end = selection.includesTime ? displayed.end : displayed.end.addingTimeInterval(-1)
        var format = Date.IntervalFormatStyle(date: .abbreviated, time: .omitted,
                                               locale: L10n.locale, calendar: calendar,
                                               timeZone: calendar.timeZone)
        if selection.includesTime { format = format.hour().minute() }
        return (displayed.start..<end).formatted(format)
    }

    private func select(_ newSelection: HistoryRangeSelection, preservingInspection: Bool = false) {
        axisRevision += 1
        selection = newSelection
        range = newSelection.timelineRange(at: .now, dates: monitor.dates)
        navigationOrigin = nil
        if !preservingInspection { inspection = .init() }
        showsRangeEditor = false
    }

    private func navigate(to viewport: DateInterval) {
        if navigationOrigin == nil { navigationOrigin = selection }
        range = viewport
        selection = .custom(HistoryCalendar.coveringMinutes(viewport))
    }

    @ViewBuilder private func statistics(_ query: Query, point: PointQuery?, chartHeight: CGFloat) -> some View {
        let isLoading = point.map { inspected?.query != $0 } ?? (loaded?.query != query)
        let chart = cachedChart.flatMap { $0.request.matchesMetric(query) ? $0 : nil }
        let content = displayedContent(for: query, point: point)
        let unavailable = if case .unavailable = content { true } else { false }
        switch unavailable ? placeholder(for: query.page) : (content ?? placeholder(for: query.page)) {
        case let .cpu(rows, average, daily):
            let time = chart?.content.primary ?? []
            let usage = chart?.content.secondary ?? []
            summary([
                Readout(title: "平均使用率", value: MetricText.percent(average)),
                Readout(title: "CPU 时间", value: MetricText.cpuTime(sum(rows.compactMap(\.cpuSeconds)))),
                Readout(title: "CPU 能耗", value: MetricText.energy(sum(rows.compactMap(\.cpuJoules))))
            ]).redacted(reason: isLoading ? .placeholder : [])
            let hasVisibleChart = chart.map { $0.range.start <= range.start && $0.range.end >= range.end } ?? false
            let useTime = cpuTimeChart || (hasVisibleChart && !usage.contains { sample in
                sample.value != nil && sample.date >= range.start && sample.date < range.end
            })
            if useTime && !cpuTimeChart {
                Text("整机 CPU 历史使用率尚无记录，显示 CPU 时间。").font(.caption).foregroundStyle(.secondary)
            }
            trend(useTime ? "CPU 时间（每分钟）" : "CPU 使用率", samples: useTime ? time : usage,
                  interval: HistoryCalendar.minute, query: query, height: chartHeight, scale: useTime ? .cpuTime : .percent)
            detailHeader(point, loading: isLoading, unavailable: unavailable)
            if !isLoading && !unavailable {
                if daily { dailyNote }
                if rows.isEmpty {
                    noSamples
                } else {
                    ResourceUsageList(rows: rows, metric: .time, secondary: .energy, tertiary: .averageCPU)
                }
            }
        case let .traffic(_, apps, daily):
            let download = chart?.content.primary ?? []
            let upload = chart?.content.secondary ?? []
            let missing = chart?.content.missing ?? []
            HStack(spacing: 12) {
                let total = apps.recordedTotal
                Text("累计下载 \(total.map { MetricText.size($0.down) } ?? "—")")
                Text("累计上传 \(total.map { MetricText.size($0.up) } ?? "—")")
                Spacer(minLength: 8)
            }
            .font(.callout).monospacedDigit()
            .redacted(reason: isLoading ? .placeholder : [])
            trend("应用流量估算（每分钟）", samples: download, interval: HistoryCalendar.minute,
                  query: query, height: chartHeight, scale: .bytes, secondary: upload,
                  missing: missing)
            detailHeader(point, loading: isLoading, unavailable: unavailable)
            if !isLoading && !unavailable {
                if daily { dailyNote }
                if let point, let inspected {
                    trafficRows(apps, period: .init(range: point.range), refreshedAt: inspected.refreshedAt)
                } else if let loaded {
                    let loadedRange = loaded.query.selection.timelineRange(at: loaded.refreshedAt, dates: monitor.dates)
                    trafficRows(apps, period: .init(range: loadedRange), refreshedAt: loaded.refreshedAt)
                }
            } else if point == nil && !unavailable, let loaded, loaded.query.matchesMetric(query) {
                let loadedRange = loaded.query.selection.timelineRange(at: loaded.refreshedAt, dates: monitor.dates)
                trafficRows(apps, period: .init(range: loadedRange), refreshedAt: loaded.refreshedAt)
                    .redacted(reason: .placeholder)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        case let .battery(last, apps):
            let samples = chart?.content.primary ?? []
            let energy = chart?.content.secondary ?? []
            summary([
                Readout(title: "最后记录电量", value: MetricText.percent(last?.percent)),
                Readout(title: "状态", value: last.map(batteryStatus) ?? "—", font: .callout),
                Readout(title: "CPU 能耗", value: MetricText.energy(sum(apps.compactMap(\.cpuJoules))))
            ]).redacted(reason: isLoading ? .placeholder : [])
            trend(batteryEnergyChart ? "CPU 能耗（每分钟）" : "电池电量",
                  samples: batteryEnergyChart ? energy : samples, interval: BatterySample.interval,
                  query: query, height: chartHeight, scale: batteryEnergyChart ? .energy : .percent)
            detailHeader(point, loading: isLoading, unavailable: unavailable)
            if !isLoading && !unavailable { energyRows(apps) }
        case let .utilization(average, peak, memory, gpu, memorySnapshot):
            let samples = chart?.content.primary ?? []
            summary([
                Readout(title: "平均使用率", value: MetricText.percent(average)),
                Readout(title: "最高使用率", value: MetricText.percent(peak))
            ]).redacted(reason: isLoading ? .placeholder : [])
            trend(query.page == .memory ? "内存使用率" : "GPU 利用率", samples: samples,
                  interval: UtilizationSample.interval, query: query, height: chartHeight)
            detailHeader(point, loading: isLoading, unavailable: unavailable)
            if !isLoading && !unavailable {
                if let memorySnapshot {
                    if memorySnapshot.isEmpty {
                        Text("该分钟没有应用内存快照").font(.callout).foregroundStyle(.secondary)
                    } else {
                        ResourceUsageList(rows: memorySnapshot, metric: .memory)
                    }
                } else if let memory {
                    MemoryAverageList(history: memory)
                } else {
                    gpuRows(gpu)
                }
            }
        case .unavailable:
            ContentUnavailableView("历史暂不可用", systemImage: "exclamationmark.circle")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func placeholder(for page: DashboardPage) -> Content {
        switch page {
        case .cpu: .cpu([], average: nil, daily: false)
        case .traffic: .traffic(network: .init(), apps: .init(), daily: false)
        case .battery: .battery(last: nil, apps: [])
        case .memory, .gpu: .utilization(average: nil, peak: nil, memory: nil, gpu: [])
        }
    }

    private func displayedContent(for query: Query, point: PointQuery?) -> Content? {
        if let point {
            return inspected?.query == point ? inspected?.content : nil
        }
        return loaded?.query.matchesMetric(query) == true ? loaded?.content : nil
    }

    private func networkSummary(for query: Query, point: PointQuery?) -> some View {
        var history: TrafficHistory?
        if case let .traffic(network, _, _) = displayedContent(for: query, point: point) {
            history = network
        }
        let isLoading = point.map { inspected?.query != $0 } ?? (loaded?.query != query)
        let total = history?.recordedTotal
        return summary([
            Readout(title: "网卡下载", value: total.map { MetricText.size($0.down) } ?? "—"),
            Readout(title: "网卡上传", value: total.map { MetricText.size($0.up) } ?? "—")
        ])
        .redacted(reason: isLoading ? .placeholder : [])
        .help(!isLoading && history?.missing.isEmpty == false ? Text("所选时段网卡部分未采集") : Text("物理网卡"))
    }

    private var dailyNote: some View {
        Text("旧版按日记录仅在选中完整日期时计入").font(.caption).foregroundStyle(.secondary)
    }

    private var noSamples: some View {
        Text("所选时段暂无记录").font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private func trafficRows(_ history: TrafficHistory, period: HistoryPeriod, refreshedAt: Date) -> some View {
        TrafficReconciliationNote(reconciliation: history.reconciliation)
        if history.rows.isEmpty {
            Text(history.observedSeconds > 0 ? L10n.text("这段时间没有应用流量") : L10n.text("这段时间没有应用流量记录"))
                .font(.callout).foregroundStyle(.secondary)
        } else {
            if let database = monitor.database {
                TrafficDetailList(rows: history.rows, source: .applications, realtime: false,
                    history: .init(database: database, period: period, refreshedAt: refreshedAt, source: .applications), byTarget: $byTarget)
            } else {
                UsageList(rows: history.rows, realtime: false, source: .applications)
            }
        }
    }

    private func pointQuery(for query: Query) -> PointQuery? {
        guard let selected = inspection.selectedRange else { return nil }
        return PointQuery(page: query.page, onlyBattery: query.onlyBattery, range: selected)
    }

    private func inspectionHeader(_ selected: DateInterval? = nil, loading: Bool = false) -> some View {
        HStack {
            if let selected {
                let style = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: L10n.locale,
                                             calendar: monitor.dates.calendar, timeZone: monitor.dates.calendar.timeZone)
                let isMinute = selected.duration == HistoryCalendar.minute
                Text(isMinute ? L10n.text("已选分钟") : L10n.text("已选区间"))
                    .foregroundStyle(.secondary)
                if isMinute {
                    Text(selected.start.formatted(style)).monospacedDigit().fontWeight(.medium)
                } else {
                    let format = Date.IntervalFormatStyle(date: .abbreviated, time: .shortened,
                        locale: L10n.locale, calendar: monitor.dates.calendar, timeZone: monitor.dates.calendar.timeZone)
                    Text((selected.start..<selected.end.addingTimeInterval(-HistoryCalendar.minute)).formatted(format))
                        .monospacedDigit().fontWeight(.medium)
                }
            } else {
                Text("时段应用").fontWeight(.medium)
            }
            Spacer(minLength: 0)
            if loading {
                ProgressView().controlSize(.small).accessibilityLabel("正在加载历史")
            }
        }
        .font(.callout)
        .frame(minHeight: Dashboard.iconButtonSize)
        .help("捏合缩放，双指横移；左右方向键选分钟，Shift 加方向键扩展区间。")
    }

    @ViewBuilder private func detailHeader(_ point: PointQuery?, loading: Bool, unavailable: Bool) -> some View {
        inspectionHeader(point?.range, loading: loading)
        if unavailable {
            Text("历史暂不可用").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func summary(_ readouts: [Readout]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 5) {
            GridRow(alignment: .firstTextBaseline) {
                ForEach(readouts.indices, id: \.self) { index in
                    Text(readouts[index].title)
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            GridRow(alignment: .firstTextBaseline) {
                ForEach(readouts.indices, id: \.self) { index in
                    let readout = readouts[index]
                    Text(readout.value).font(readout.font).fixedSize()
                        .frame(minWidth: 130, alignment: .leading)
                        .accessibilityLabel(Text(readout.title))
                        .accessibilityValue(Text(readout.value))
                }
            }
        }
    }

    private func batteryStatus(_ sample: BatterySample) -> String {
        if sample.state == .charging { return sample.state.title }
        if sample.powerSource == .battery { return L10n.text("电池供电") }
        return sample.powerSource.title
    }

    @ViewBuilder private func gpuRows(_ rows: [ApplicationResourceUsage]) -> some View {
        Text("GPU 活动计数来自驱动，占比仅基于可观测应用。").font(.caption).foregroundStyle(.secondary)
        if rows.isEmpty {
            Text("暂无可观测的应用 GPU 数据").font(.callout).foregroundStyle(.secondary)
        } else {
            ResourceUsageList(rows: rows, metric: .gpuActivity, secondary: .gpuShare)
        }
    }

    @ViewBuilder private func energyRows(_ rows: [ApplicationResourceUsage]) -> some View {
        Text("应用 CPU 能耗估算，不代表整机电池耗电。").font(.caption).foregroundStyle(.secondary)
        if onlyBattery {
            Text("仅计入已确认电池供电的完整分钟。").font(.caption).foregroundStyle(.secondary)
        }
        if rows.isEmpty { noSamples } else { ResourceUsageList(rows: rows, metric: .energy) }
    }

    private func average(_ samples: [HistoryTrend.Sample]) -> Int? {
        let values = samples.compactMap(\.value)
        return values.isEmpty ? nil : Int((values.reduce(0, +) / Double(values.count)).rounded())
    }

    private func sum(_ values: [Double]) -> Double? { values.isEmpty ? nil : values.reduce(0, +) }

    private func trendSamples(_ points: [HistoryTrendPoint]) -> [HistoryTrend.Sample] {
        points.map { .init(date: $0.date, value: $0.value) }
    }

    private func trend(_ title: LocalizedStringKey, samples: [HistoryTrend.Sample], interval: TimeInterval,
                       query: Query, height: CGFloat, scale: HistoryTrend.Scale = .percent,
                       secondary: [HistoryTrend.Sample] = [], missing: [DateInterval] = []) -> some View {
        let chart = cachedChart.flatMap { $0.request.matchesMetric(query) ? $0 : nil }
        return HistoryTrend(title: title, metric: title, samples: samples,
                     range: range, maximumGap: scale == .percent ? 2.5 * interval : interval,
                     height: height, scale: scale, inspection: $inspection, showsSampleReadout: true,
                     secondarySamples: secondary,
                     viewport: Binding(get: { range }, set: navigate(to:)),
                     resetViewport: navigationOrigin.map { origin in { select(origin, preservingInspection: true) } },
                     missingRanges: missing, dataRange: chart?.range, loading: chart.map {
                        $0.range.start > range.start || $0.range.end < range.end
                     } ?? true, axisRevision: axisRevision)
    }

    private func inspect(_ point: PointQuery) async {
        while !Task.isCancelled {
            let now = Date.now
            let query = Query(page: point.page, selection: .custom(point.range), onlyBattery: point.onlyBattery)
            let content = await report(query, period: .init(range: point.range), inspectMinute: point.isMinute)
            guard !Task.isCancelled else { return }
            inspected = (point, content, now)
            if point.range.end.timeIntervalSince(now) <= -5 { return }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private func load(_ query: Query) async {
        // Leave the chart mounted while high-frequency viewport changes settle.
        if navigationOrigin != nil {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        var lastLoadedRange: DateInterval?
        while !Task.isCancelled {
            let now = Date.now
            let currentRange = query.selection.timelineRange(at: now, dates: monitor.dates)
            let canReceiveSamples = currentRange.end.timeIntervalSince(now) > -5
            if currentRange != lastLoadedRange || canReceiveSamples {
                if case .preset = query.selection { range = currentRange }
                let content = await report(query, period: HistoryPeriod(range: currentRange))
                guard !Task.isCancelled else { return }
                loaded = (query, content, now)
                lastLoadedRange = currentRange
            }
            if case .custom = query.selection, !canReceiveSamples { return }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private func loadChart(_ request: ChartRequest) async {
        while !Task.isCancelled {
            let now = Date.now
            let previous = cachedChart.flatMap { $0.request.matchesMetric(request) ? $0 : nil }
            var retained = previous?.range.intersection(with: request.range)
            if let previous, let overlap = retained, now.timeIntervalSince(previous.refreshedAt) >= 30 {
                // Recent minutes may receive delayed writes; reuse only the completed portion.
                let end = min(overlap.end, HistoryCalendar.minuteStart(previous.refreshedAt.addingTimeInterval(-300)))
                retained = end > overlap.start ? DateInterval(start: overlap.start, end: end) : nil
            }
            if retained?.duration == 0 { retained = nil }
            let uncovered = TrendTimeAxis.uncoveredRanges(in: request.range, retaining: retained)
            if !uncovered.isEmpty || previous?.range != request.range {
                var pieces: [(DateInterval, ChartContent)] = []
                if let previous, let retained { pieces.append((retained, previous.content.clipped(to: retained))) }
                for slice in uncovered {
                    guard let content = await chartReport(request, range: slice, now: now), !Task.isCancelled else { return }
                    pieces.append((slice, content))
                }
                guard !Task.isCancelled else { return }
                var content = ChartContent()
                for (_, part) in pieces.sorted(by: { $0.0.start < $1.0.start }) { content.append(part) }
                let refreshed = if let previous, let retained,
                    retained.end > HistoryCalendar.minuteStart(previous.refreshedAt.addingTimeInterval(-300)) {
                    previous.refreshedAt
                } else { now }
                cachedChart = CachedChart(request: request, content: content, refreshedAt: refreshed)
            }
            if request.range.end < now.addingTimeInterval(-300) { return }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private func chartReport(_ query: ChartRequest, range: DateInterval, now: Date) async -> ChartContent? {
        guard let database = monitor.database else { return nil }
        do {
            switch query.page {
            case .cpu:
                let time = try await database.cpuTrend(in: range)
                let usage = try await database.utilizationHistory(in: range).map {
                    HistoryTrend.Sample(date: $0.date, value: $0.cpu.map(Double.init))
                }
                return ChartContent(primary: trendSamples(time), secondary: usage)
            case .traffic:
                let combined = try await database.applicationTraffic(period: .init(range: range), now: now, includeRows: false)
                return ChartContent(primary: combined.points.map { .init(date: $0.date, value: Double($0.bytes.down)) },
                                    secondary: combined.points.map { .init(date: $0.date, value: Double($0.bytes.up)) },
                                    missing: combined.history.missing)
            case .battery:
                let levels = try await database.batteryHistory(in: range)
                let energy = try await database.energyTrend(in: range, onlyBattery: query.onlyBattery)
                return ChartContent(primary: levels.map(HistoryTrend.Sample.init(battery:)), secondary: trendSamples(energy))
            case .memory, .gpu:
                let samples = try await database.utilizationHistory(in: range).map {
                    HistoryTrend.Sample(date: $0.date, value: (query.page == .memory ? $0.memory : $0.gpu).map(Double.init))
                }
                return ChartContent(primary: samples)
            }
        } catch { return nil }
    }

    private func report(_ query: Query, period: HistoryPeriod, inspectMinute: Bool = false) async -> Content {
        guard let database = monitor.database else { return .unavailable }
        do {
            switch query.page {
            case .cpu:
                let rows = try await database.cpuHistory(period: period)
                let daily = try await database.hasExcludedDailyRecords(source: nil, period: period)
                let usage = try await database.utilizationHistory(in: period.range).map {
                    HistoryTrend.Sample(date: $0.date, value: $0.cpu.map(Double.init))
                }
                return .cpu(rows, average: average(usage), daily: daily)
            case .traffic:
                let now = Date.now
                let network = try await database.history(source: .interfaces, period: period, now: now)
                let apps = try await database.history(source: .applications, period: period, now: now)
                let daily = try await database.hasExcludedDailyRecords(source: .applications, period: period)
                return .traffic(network: network, apps: apps, daily: daily)
            case .battery:
                let samples = try await database.batteryHistory(in: period.range)
                let apps = try await database.energyHistory(period: period, onlyBattery: query.onlyBattery)
                return .battery(last: samples.last, apps: apps)
            case .memory, .gpu:
                let samples = try await database.utilizationHistory(in: period.range).map {
                    HistoryTrend.Sample(date: $0.date, value: (query.page == .memory ? $0.memory : $0.gpu).map(Double.init))
                }
                let values = samples.compactMap(\.value)
                let average = values.isEmpty ? nil : Int((values.reduce(0, +) / Double(values.count)).rounded())
                let memorySnapshot = query.page == .memory && inspectMinute ? try await database.memoryHistory(at: period.range.start) : nil
                let memory = query.page == .memory && !inspectMinute ? try await database.memoryAverageHistory(period: period) : nil
                let gpu = query.page == .gpu ? try await database.gpuHistory(period: period) : []
                return .utilization(average: average, peak: values.max().map(Int.init), memory: memory, gpu: gpu, memorySnapshot: memorySnapshot)
            }
        } catch {
            return .unavailable
        }
    }
}

private struct MemoryAverageList: View {
    let history: MemoryAverageHistory
    @State private var showsDaily = false

    var body: some View {
        let hasMinutes = !history.minuteRows.isEmpty
        let hasDays = !history.dailyRows.isEmpty
        let useDaily = hasDays && (!hasMinutes || showsDaily)
        HStack {
            Text("平均值基于 App 有采样的时段。").font(.caption).foregroundStyle(.secondary)
            Spacer()
            if hasMinutes && hasDays {
                Picker("记录类型", selection: $showsDaily) {
                    Text("分钟快照").tag(false)
                    Text("旧版按日记录").tag(true)
                }
                .pickerStyle(.segmented).controlSize(.small).labelsHidden().fixedSize()
            } else if hasMinutes || hasDays {
                Text(useDaily ? "旧版按日记录" : "分钟快照").font(.caption).foregroundStyle(.secondary)
            }
        }
        if history.excludedDailyRecords {
            Text("旧版按日记录仅在选中完整日期时计入").font(.caption).foregroundStyle(.secondary)
        }
        if hasMinutes || hasDays {
            ResourceUsageList(rows: useDaily ? history.dailyRows : history.minuteRows, metric: .averageMemory, secondary: useDaily ? nil : .peakMemory)
        } else {
            Text("所选时段暂无记录").font(.callout).foregroundStyle(.secondary)
        }
    }
}

private struct HistoryDateRangeEditor<Presets: View>: View {
    private enum DateField {
        case start, end

        var title: LocalizedStringKey { self == .start ? "开始" : "结束" }
        var editorLabel: String { L10n.text(self == .start ? "开始日期和时间" : "结束日期和时间") }
    }

    @Binding var start: Date
    @Binding var end: Date
    let cancel: () -> Void
    let apply: (DateInterval) -> Void
    @ViewBuilder var presets: Presets

    @Environment(\.calendar) private var historyCalendar
    @Environment(\.locale) private var locale

    private var calendar: Calendar {
        var calendar = historyCalendar
        calendar.locale = locale
        return calendar
    }
    private var format: Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    }
    private var draftRange: DateInterval? {
        let start = HistoryCalendar.minuteStart(start)
        let end = HistoryCalendar.minuteStart(end)
        return start < end ? DateInterval(start: start, end: end) : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            presets
            Divider()
            HStack(alignment: .top, spacing: 16) {
                endpoint(.start, date: $start)
                Divider()
                endpoint(.end, date: $end)
            }
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack(spacing: 8) {
                Text("结束时间须晚于开始时间")
                    .font(.caption).foregroundStyle(.secondary)
                    .opacity(draftRange == nil ? 1 : 0)
                    .accessibilityHidden(draftRange != nil)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("取消", action: cancel).keyboardShortcut(.cancelAction)
                Button("应用日期范围") {
                    if let draftRange { apply(draftRange) }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(draftRange == nil)
            }
        }
        .controlSize(.regular)
        .frame(width: 690)
        .padding(16)
    }

    private func endpoint(_ field: DateField, date: Binding<Date>) -> some View {
        let pickerCalendar = calendar
        let selectedDay = Binding<Date?> {
            pickerCalendar.startOfDay(for: date.wrappedValue)
        } set: { day in
            guard let day, !pickerCalendar.isDate(day, inSameDayAs: date.wrappedValue) else { return }
            let time = pickerCalendar.dateComponents([.hour, .minute], from: date.wrappedValue)
            date.wrappedValue = pickerCalendar.date(
                bySettingHour: time.hour ?? 0, minute: time.minute ?? 0, second: 0,
                of: day, matchingPolicy: .nextTimePreservingSmallerComponents
            ) ?? day
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text(field.title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            HistoryDateTimeField(date: date, calendar: pickerCalendar, label: field.editorLabel)
            ChronoDatePicker(selectedDay, calendar: pickerCalendar, showAdjacentMonthDays: true) { day, selected, adjacent in
                AnyView(dayButton(day, selected: selected, adjacent: adjacent, selection: selectedDay))
            }
            .id(pickerCalendar.dateInterval(of: .month, for: date.wrappedValue)?.start)
            .frame(height: 350, alignment: .top)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(field == .start ? "选择开始日期" : "选择结束日期")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func dayButton(_ day: Date, selected: Bool, adjacent: Bool, selection: Binding<Date?>) -> some View {
        let inRange = draftRange != nil && day >= calendar.startOfDay(for: start) && day <= calendar.startOfDay(for: end)
        let today = calendar.isDateInToday(day)
        let foreground: Color = selected ? .white : today ? .accentColor : adjacent ? .secondary : .primary
        let background: Color = selected ? .accentColor : inRange ? .accentColor.opacity(0.14) : .clear
        return Button {
            selection.wrappedValue = day
        } label: {
            Text(calendar.component(.day, from: day).formatted(.number.locale(locale)))
                .font(.callout.weight(selected || today ? .semibold : .regular).monospacedDigit())
                .foregroundStyle(foreground)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(background, in: .rect(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(day.formatted(format.weekday(.wide).year().month(.wide).day())))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct HistoryDateTimeField: NSViewRepresentable {
    @Binding var date: Date
    let calendar: Calendar
    let label: String

    func makeNSView(context: Context) -> NSDatePicker {
        let picker = NSDatePicker()
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = [.yearMonthDay, .hourMinute]
        // ChronoPicker owns calendar selection.
        picker.presentsCalendarOverlay = false
        picker.isContinuous = true
        picker.target = context.coordinator
        picker.action = #selector(Coordinator.edit(_:))
        return picker
    }

    func updateNSView(_ picker: NSDatePicker, context: Context) {
        context.coordinator.date = $date
        if picker.calendar != calendar { picker.calendar = calendar }
        if picker.locale != calendar.locale { picker.locale = calendar.locale }
        if picker.timeZone != calendar.timeZone { picker.timeZone = calendar.timeZone }
        if picker.dateValue != date { picker.dateValue = date }
        picker.setAccessibilityLabel(label)
    }

    func makeCoordinator() -> Coordinator { Coordinator(date: $date) }

    @MainActor final class Coordinator: NSObject {
        var date: Binding<Date>

        init(date: Binding<Date>) { self.date = date }

        @objc func edit(_ picker: NSDatePicker) { date.wrappedValue = picker.dateValue }
    }
}
