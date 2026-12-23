import Charts
import SwiftUI

extension EnvironmentValues {
    @Entry var loadAIAnalytics: @Sendable (Int, Bool) async -> AIUsageAnalytics.Report = { days, refresh in
        await AIUsageAnalyticsCache.shared.report(days: days, refresh: refresh)
    }
    @Entry var loadFXRates: @Sendable (AICurrency, FXRefreshSchedule, Bool) async -> FXRateStatus = { currency, schedule, force in
        await FXRateService.shared.refreshIfNeeded(currency: currency, schedule: schedule, force: force)
    }
}

struct AIUsageAnalyticsPanel: View {
    enum GroupMetric: String, CaseIterable {
        case session, agent, model, project, tier
        var title: LocalizedStringKey {
            switch self {
            case .session: "会话"
            case .agent: "代理"
            case .model: "模型"
            case .project: "项目"
            case .tier: "服务等级"
            }
        }
        func groups(_ report: AIUsageAnalytics.Report) -> [AIUsageAnalytics.Group] {
            switch self {
            case .session: report.bySession
            case .agent: report.byAgent
            case .model: report.byModel
            case .project: report.byProject
            case .tier: report.byTier
            }
        }
    }

    @Bindable var monitor: Monitor
    private var active: Bool { monitor.mainWindowVisible }
    var autoExpandFirstSource: Bool = true
    @Environment(\.loadAIAnalytics) private var load
    @Environment(\.loadFXRates) private var loadFXRates
    private var enabled: Bool { monitor.automaticAIUsageEnabled }
    @AppStorage(AICurrency.storageKey) private var currency = AICurrency.defaultCurrency
    @AppStorage(FXRefreshSchedule.storageKey) private var fxSchedule = FXRefreshSchedule.defaultSchedule
    @State private var days = 30
    @State private var groupedBy: GroupMetric
    @State private var sortOrder = AIUsageSortOrder.cost
    @State private var selectedPeriod: DateInterval?
    @State private var expandedSources: Set<String> = []
    @State private var hasInitializedExpandedSources = false
    @State private var sourceRowLimits: [String: Int] = [:]
    @State private var opened: String?
    @State private var refreshed = 0
    @State private var result: (Int, AIUsageAnalytics.Report)?
    private var quota: AIAgentDiscovery.Report? { monitor.aiQuotaReport }
    @State private var fxStatus: FXRateStatus = .initialFallback
    @State private var isRefreshingFX = false
    @State private var fxManualRefresh = 0
    @State private var lastHandledFXRefresh = 0

    init(monitor: Monitor, autoExpandFirstSource: Bool = true, initialGroupMetric: GroupMetric = .session) {
        self.monitor = monitor
        self.autoExpandFirstSource = autoExpandFirstSource
        _groupedBy = State(initialValue: initialGroupMetric)
    }

    private var readingActive: Bool { active && enabled }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            if !enabled {
                Text("自动读取已关闭").font(.callout).foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else if let (range, report) = result, range == days {
                if report.summary.recordCount == 0 {
                    if let quota, quota.hasAccountData {
                        quotaSection(quota)
                        Divider()
                    }
                    ContentUnavailableView {
                        Label("所选时段暂无本地用量", systemImage: "chart.bar.xaxis")
                    } description: {
                        if report.partial { Text("扫描未覆盖全部记录，不能据此确认零用量。") }
                    }
                } else {
                    overview(report)
                    if let quota, quota.hasAccountData {
                        Divider()
                        quotaSection(quota)
                    }
                    Divider()
                    trend(report)
                    if let quota {
                        let histories = report.recentQuotaWindows(using: quota, windowCount: 3)
                        if !histories.isEmpty {
                            Divider()
                            recentWindowsSection(histories)
                        }
                    }
                    Divider()
                    sourceDetailsSection(report)
                }
            } else if readingActive {
                if let quota, quota.hasAccountData {
                    quotaSection(quota)
                    Divider()
                }
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取本地用量").font(.callout).foregroundStyle(.secondary)
                }
                .padding(.vertical, 12)
            } else {
                Text("用量读取已暂停").foregroundStyle(.secondary)
            }
        }
        .task(id: "\(readingActive):\(days):\(refreshed)") {
            guard readingActive else { return }
            let range = days
            let report = await load(range, refreshed > 0)
            guard !Task.isCancelled, days == range else { return }
            if let previous = result?.1,
               report.summary.estimatedUSD == nil || !Calendar.current.isDate(previous.generatedAt, inSameDayAs: report.generatedAt) {
                selectedPeriod = nil
            }
            result = (range, report)
            if autoExpandFirstSource && !hasInitializedExpandedSources {
                hasInitializedExpandedSources = true
                if let first = sortOrder.sort(report.byProvider).first {
                    expandedSources.insert(first.id)
                }
            }
        }
        .task(id: readingActive) {
            if readingActive { await monitor.refreshAIQuotaIfStale() }
        }
        .task(id: "\(active):\(currency.rawValue):\(fxSchedule.rawValue):\(fxManualRefresh)") {
            guard active && currency != .usd else { return }
            let cached = await FXRateService.shared.cachedStatus(schedule: fxSchedule)
            guard !Task.isCancelled else { return }
            fxStatus = cached
            let force = fxManualRefresh != lastHandledFXRefresh
            if force { lastHandledFXRefresh = fxManualRefresh }
            isRefreshingFX = true
            defer { isRefreshingFX = false }
            let status = await loadFXRates(currency, fxSchedule, force)
            guard !Task.isCancelled else { return }
            fxStatus = status
        }
        .onChange(of: groupedBy) {
            opened = nil
        }
        .onChange(of: days) {
            selectedPeriod = nil
            opened = nil
            sourceRowLimits.removeAll()
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                Text("AI 用量").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                currencyPicker
                timeRangePicker
                autoReadToggle
                refreshButton
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text("AI 用量").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                    autoReadToggle
                    refreshButton
                }
                HStack(spacing: 10) {
                    currencyPicker
                    Spacer()
                    timeRangePicker
                }
            }
        }
    }

    private var currencyPicker: some View {
        Picker("货币单位", selection: $currency) {
            ForEach(AICurrency.allCases) { unit in
                Text(verbatim: unit.pickerLabel).tag(unit)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel("货币单位")
        .help("切换费用货币单位")
    }

    private var timeRangePicker: some View {
        Picker("统计范围", selection: $days) {
            Text("今天").tag(1)
            Text("最近 7 天").tag(7)
            Text("最近 30 天").tag(30)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    private var autoReadToggle: some View {
        Toggle("自动读取", isOn: $monitor.automaticAIUsageEnabled)
            .toggleStyle(.switch)
            .controlSize(.small)
            .fixedSize()
    }

    private var refreshButton: some View {
        Button {
            refreshed &+= 1
            Task { await monitor.refreshAIQuota(rescan: true) }
        } label: { Image(systemName: "arrow.clockwise") }
            .buttonStyle(.borderless)
            .help("刷新统计")
            .accessibilityLabel("刷新统计")
            .disabled(!readingActive)
    }

    private func overview(_ report: AIUsageAnalytics.Report) -> some View {
        let today = report.todayTotals()
        let summary = report.summary
        let cachedTotal = summary.cachedInputTokens + summary.cacheWriteTokens
        let todayDetail = today.recordCount > 0
            ? "\(TokenFormatting.compact(today)) tokens · \(requestsText(today.recordCount))"
            : L10n.text("今日暂无记录")
        let periodLabel: String
        let periodValue: String
        let periodDetail: String
        let periodMuted: Bool
        if days == 1 {
            periodLabel = L10n.text("昨日费用")
            periodValue = money(report.priorSummary.estimatedUSD)
            periodDetail = report.priorSummary.recordCount > 0
                ? "\(TokenFormatting.compact(report.priorSummary)) tokens · \(requestsText(report.priorSummary.recordCount))"
                : L10n.text("暂无记录")
            periodMuted = report.priorSummary.estimatedUSD == nil && report.priorSummary.tokens > 0
        } else {
            periodLabel = String(format: L10n.text("近 %lld 天费用"), days)
            periodValue = money(summary.estimatedUSD)
            if report.priorSummary.estimatedUSD != nil {
                periodDetail = String(format: L10n.text("较上期 %@"), money(report.priorSummary.estimatedUSD))
            } else {
                periodDetail = String(
                    format: L10n.text("已定价 %lld · 无价格 %lld · 未计量 %lld"),
                    summary.pricedRecords, summary.unpricedRecords, summary.unmeteredRecords
                )
            }
            periodMuted = summary.estimatedUSD == nil && summary.tokens > 0
        }
        let tokenLabel = days == 1
            ? L10n.text("今日 Token")
            : String(format: L10n.text("近 %lld 天 Token"), days)
        let tokenDetail = String(
            format: L10n.text("输入 %@ · 缓存 %@ · 输出 %@"),
            TokenFormatting.compact(summary.inputTokens),
            TokenFormatting.compact(cachedTotal),
            TokenFormatting.compact(summary.outputTokens)
        )
        let requestLabel = days == 1 ? L10n.text("今日请求") : L10n.text("请求")
        let requestDetail = days == 1
            ? String(
                format: L10n.text("已定价 %lld · 无价格 %lld · 未计量 %lld"),
                summary.pricedRecords, summary.unpricedRecords, summary.unmeteredRecords
            )
            : String(format: L10n.text("观察 %lld / %lld 天"), report.coverageDays, days)

        return VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 165), spacing: 12, alignment: .leading)],
                      alignment: .leading, spacing: 12) {
                kpiCard(
                    L10n.text("今日费用"),
                    value: money(today.estimatedUSD),
                    detail: todayDetail,
                    muted: today.estimatedUSD == nil && today.tokens > 0
                )
                kpiCard(
                    periodLabel,
                    value: periodValue,
                    detail: periodDetail,
                    muted: periodMuted
                )
                kpiCard(
                    tokenLabel,
                    value: TokenFormatting.compact(summary),
                    detail: tokenDetail,
                    tooltip: TokenFormatting.exact(summary.tokens, locale: L10n.locale)
                )
                kpiCard(
                    requestLabel,
                    value: summary.recordCount.formatted(.number.locale(L10n.locale)),
                    detail: requestDetail
                )
            }
            VStack(alignment: .leading, spacing: 4) {
                if currency != .usd {
                    fxDisclosureRow
                }
                Text("费用按公开 API 费率或工具记录估算，不代表订阅账单。Codex 未提供服务等级时按标准费率估算。")
                if report.partial {
                    Label("本地记录有缺失或超出扫描限额，以下仅为已观察到的用量。", systemImage: "exclamationmark.circle")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func quotaSection(_ quota: AIAgentDiscovery.Report) -> some View {
        let quotaGroups = quota.subscriptionQuotaGroups
        return TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = context.date
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(quota.accounts.deepSeek == nil ? LocalizedStringKey("订阅额度") : "Quotas and balances")
                        .font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 4)
                    Text(verbatim: AIQuotaFormatting.updatedRelativeText(from: quota.refreshedAt, now: now))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12, alignment: .top)],
                          alignment: .leading, spacing: 12) {
                    ForEach(quotaGroups) { group in
                        SubscriptionQuotaCard(group: group, now: now, compact: false)
                    }
                    if let balance = quota.accounts.deepSeek {
                        DeepSeekBalanceView(result: balance, compact: false, now: now)
                    }
                }
            }
        }
    }

    private var fxDisclosureRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                fxStatusLabel
                Spacer(minLength: 8)
                fxControls
            }
            VStack(alignment: .leading, spacing: 6) {
                fxStatusLabel
                fxControls
            }
        }
    }

    private var fxStatusLabel: some View {
        Label(fxStatusText, systemImage: "arrow.left.arrow.right")
            .monospacedDigit()
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var fxStatusText: String {
        let rateText = currency.rateText(in: fxStatus.snapshot)
        if !fxStatus.snapshot.isStaticFallback {
            if fxStatus.isStaleCache && fxStatus.lastFetchFailed {
                return String(
                    format: L10n.text("参考汇率：1 USD = %@ %@ · %@（%@，缓存 · 暂无法更新）"),
                    rateText, currency.rawValue, fxStatus.snapshot.source, fxStatus.snapshot.rateDate
                )
            }
            return String(
                format: L10n.text("参考汇率：1 USD = %@ %@ · %@（%@）"),
                rateText, currency.rawValue, fxStatus.snapshot.source, fxStatus.snapshot.rateDate
            )
        }
        if fxStatus.lastFetchFailed {
            return String(
                format: L10n.text("静态参考汇率：1 USD = %@ %@（%@，离线回退）"),
                rateText, currency.rawValue, fxStatus.snapshot.rateDate
            )
        }
        return String(
            format: L10n.text("静态参考汇率：1 USD = %@ %@（%@，离线参考）"),
            rateText, currency.rawValue, fxStatus.snapshot.rateDate
        )
    }

    private var fxControls: some View {
        HStack(spacing: 6) {
            Picker("汇率刷新频率", selection: $fxSchedule) {
                Text("每日刷新").tag(FXRefreshSchedule.daily)
                Text("每周刷新").tag(FXRefreshSchedule.weekly)
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .accessibilityLabel("汇率刷新频率")
            .help("选择汇率自动刷新周期")
            if isRefreshingFX {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 16, height: 16)
            } else {
                Button { fxManualRefresh &+= 1 } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .accessibilityLabel("刷新汇率")
                .help("立即刷新汇率")
                .disabled(!active)
            }
        }
    }

    private func kpiCard(_ label: String, value: String, detail: String, muted: Bool = false, tooltip: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: value)
                .font(Dashboard.valueFont)
                .foregroundStyle(muted ? Color.secondary : Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(verbatim: label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text(verbatim: detail)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
        )
        .help(tooltip ?? "")
        .accessibilityElement(children: .combine)
        .accessibilityHint(tooltip.map { Text(verbatim: $0) } ?? Text(""))
    }

    private func trend(_ report: AIUsageAnalytics.Report) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if report.summary.estimatedUSD == nil {
                Text("每日费用").font(.headline).accessibilityAddTraits(.isHeader)
                Text("当前时段记录尚无可用价格，无法绘制每日费用图。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                let bounds = chartRange(report.generatedAt)
                AICostTrend(report: report, bounds: bounds, currency: currency, rates: fxStatus.snapshot,
                            selection: $selectedPeriod)
                    .id(bounds)
            }
            if let period = selectedPeriod ?? report.daily.last?.interval {
                costDetailPanel(period, report: report)
            }
            if report.summary.estimatedUSD != nil {
                Text("点击起点和终点选择时段，按住 Shift 拖动也可选择。图表留白表示没有可用费用记录。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func costDetailPanel(_ period: DateInterval, report: AIUsageAnalytics.Report) -> some View {
        let dateText = AICostTrend.label(for: period)
        let totals = report.costBucket(for: period)?.totals ?? report.estimate(from: period.start, to: period.end)
        return VStack(alignment: .leading, spacing: 6) {
            if totals.recordCount > 0 {
                let models = report.modelBreakdown(in: period).prefix(6)
                let tokens = String(format: L10n.text("%@ tokens"), TokenFormatting.compact(totals))
                Text(verbatim: "\(dateText) · \(costText(totals)) · \(tokens) · \(requestsText(totals.recordCount))")
                    .font(.callout.weight(.medium).monospacedDigit())
                    .help(TokenFormatting.exact(totals.tokens, locale: L10n.locale))
                if !models.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(models) { modelRow in
                            HStack(spacing: 8) {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(Color.accentColor.opacity(0.75))
                                    .frame(width: 2.5, height: 14)
                                    .accessibilityHidden(true)
                                Text(verbatim: modelRow.model == nil ? L10n.text("未记录模型") : modelRow.label)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 8)
                                Text(verbatim: "\(costText(modelRow.totals)) · \(TokenFormatting.compact(modelRow.totals))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .help(TokenFormatting.exact(modelRow.totals.tokens, locale: L10n.locale))
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            } else {
                HStack(spacing: 6) {
                    Text(verbatim: dateText).font(.callout.weight(.medium))
                    Text("所选时段暂无记录").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
    }

    private func recentWindowsSection(_ histories: [AIUsageAnalytics.ProviderWindowHistory]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("近期额度窗口").font(.headline).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 12, alignment: .top)],
                      alignment: .leading, spacing: 12) {
                ForEach(histories) { history in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(verbatim: history.providerName)
                                .font(.callout.weight(.semibold))
                            Text(verbatim: history.windowLabel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if !history.contributingAgents.isEmpty {
                                Text(verbatim: history.contributingAgents.joined(separator: " · "))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        ForEach(Array(history.periods.enumerated()), id: \.element.id) { index, period in
                            if index > 0 { Divider() }
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: windowOffsetTitle(period.offset))
                                        .font(.callout.weight(.medium))
                                    Text(verbatim: windowRangeText(start: period.start, end: period.end))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                let prefix = period.isPartial && period.totals.estimatedUSD != nil ? "≥ " : ""
                                let tokenPrefix = period.isPartial && period.totals.tokens > 0 ? "≥ " : ""
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(verbatim: "\(prefix)\(costText(period.totals)) · \(tokenPrefix)\(TokenFormatting.compact(period.totals))")
                                        .font(.callout.weight(.medium).monospacedDigit())
                                        .foregroundStyle(period.totals.estimatedUSD == nil && period.totals.tokens > 0 ? Color.secondary : Color.primary)
                                        .help(TokenFormatting.exact(period.totals.tokens, locale: L10n.locale))
                                    if let window = period.currentQuota {
                                        TimelineView(.periodic(from: .now, by: 30)) { context in
                                            if let used = AIQuotaFormatting.usedText(for: window, now: context.date) {
                                                Text(verbatim: used).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary.opacity(0.03))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                    )
                }
            }
            Text("费用和 Token 来自本机记录，已用比例来自服务商的当前额度窗口。提前重置可能改变历史窗口边界。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func sourceDetailsSection(_ report: AIUsageAnalytics.Report) -> some View {
        let sources = sortOrder.sort(report.byProvider)
        let usesCostShare = sources.contains { ($0.totals.estimatedUSD ?? 0) > 0 }
        let maxShare: Double = usesCostShare
            ? max(0.000_001, sources.compactMap(\.totals.estimatedUSD).max() ?? 1)
            : max(1, Double(sources.map(\.totals.tokens).max() ?? 1))

        return VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    Text("来源明细").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    dimensionPicker
                    sortPicker
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("来源明细").font(.headline).accessibilityAddTraits(.isHeader)
                    HStack(spacing: 8) {
                        dimensionPicker
                        Spacer()
                        sortPicker
                    }
                }
            }
            if sources.isEmpty {
                Text("所选时段暂无本地用量").font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 10) {
                    ForEach(sources) { source in
                        let shareValue: Double = usesCostShare
                            ? max(0, source.totals.estimatedUSD ?? 0)
                            : Double(max(0, source.totals.tokens))
                        sourceCard(
                            source,
                            report: report,
                            share: min(max(shareValue / maxShare, 0), 1)
                        )
                    }
                }
            }
        }
    }

    private func sourceCard(_ source: AIUsageAnalytics.Group,
                            report: AIUsageAnalytics.Report,
                            share: Double) -> some View {
        let isExpanded = expandedSources.contains(source.id)
        let matchingSessions = report.bySession.filter {
            $0.canonicalProvider == source.canonicalProvider
        }
        let childRows = sortOrder.sort(
            groupedBy.groups(report).filter {
                $0.canonicalProvider == source.canonicalProvider
            }
        )
        let limit = sourceRowLimits[source.id] ?? 15
        let cachedTotal = source.totals.cachedInputTokens + source.totals.cacheWriteTokens
        let partialPrice = source.totals.estimatedUSD != nil && source.totals.unpricedRecords > 0
        let unpriced = source.totals.estimatedUSD == nil && source.totals.tokens > 0
        let title = source.canonicalProvider == .unrecorded
            ? L10n.text("未记录服务商")
            : (source.provider ?? source.label)
        let agentsText = source.agents.joined(separator: " · ")

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if isExpanded {
                    expandedSources.remove(source.id)
                } else {
                    expandedSources.insert(source.id)
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(verbatim: title)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                            if !agentsText.isEmpty {
                                Text(verbatim: agentsText)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Text(String(format: L10n.text("%lld 个会话"), matchingSessions.count))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        GeometryReader { proxy in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.08))
                                Capsule()
                                    .fill(isExpanded ? Color.accentColor : Color.accentColor.opacity(0.65))
                                    .frame(width: max(share > 0 ? 4 : 0, proxy.size.width * share))
                            }
                        }
                        .frame(height: 3.5)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Text(verbatim: TokenFormatting.compact(source.totals))
                        .font(.callout.monospacedDigit())
                        .frame(width: 72, alignment: .trailing)
                        .help(TokenFormatting.exact(source.totals.tokens, locale: L10n.locale))

                    Text(verbatim: requestsText(source.totals.recordCount))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 82, alignment: .trailing)
                        .lineLimit(1)

                    VStack(alignment: .trailing, spacing: 1) {
                        Text(verbatim: costText(source.totals))
                            .font(.callout.weight(.semibold).monospacedDigit())
                            .foregroundStyle(unpriced ? Color.secondary : Color.primary)
                        if partialPrice {
                            Text("部分核价")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                    .frame(width: 92, alignment: .trailing)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(isExpanded ? Color.accentColor.opacity(0.05) : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? Text("展开") : Text("收起"))
            .accessibilityAddTraits(isExpanded ? .isSelected : [])

            if isExpanded {
                Divider()
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 12) {
                        Text(
                            String(
                                format: L10n.text("输入 %@ · 缓存 %@ · 输出 %@"),
                                TokenFormatting.compact(source.totals.inputTokens),
                                TokenFormatting.compact(cachedTotal),
                                TokenFormatting.compact(source.totals.outputTokens)
                            )
                        )
                        if source.totals.reasoningTokens > 0 {
                            Text(String(format: L10n.text("含推理 %@"), TokenFormatting.compact(source.totals.reasoningTokens)))
                        }
                        Spacer(minLength: 4)
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)

                    Divider()

                    if childRows.isEmpty {
                        Text("没有匹配的明细")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                    } else {
                        let visible = Array(childRows.prefix(limit))
                        ForEach(Array(visible.enumerated()), id: \.element.id) { index, row in
                            groupRow(row, source: source)
                                .padding(.horizontal, 14)
                            if index < visible.count - 1 {
                                Divider().padding(.leading, 32)
                            }
                        }
                        if childRows.count > limit {
                            Divider()
                            Button(String(format: L10n.text("显示更多（还有 %lld 项）"), childRows.count - limit)) {
                                sourceRowLimits[source.id] = limit + 25
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                        }
                    }
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.025))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isExpanded ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.08), lineWidth: isExpanded ? 1 : 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var dimensionPicker: some View {
        Picker("明细分组", selection: $groupedBy) {
            ForEach(GroupMetric.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
    }

    private var sortPicker: some View {
        Picker("排序方式", selection: $sortOrder) {
            Text("按费用").tag(AIUsageSortOrder.cost)
            Text("按 Token").tag(AIUsageSortOrder.tokens)
            Text("按最近").tag(AIUsageSortOrder.recent)
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel("排序方式")
    }

    private func groupRow(_ row: AIUsageAnalytics.Group, source: AIUsageAnalytics.Group) -> some View {
        let expanded = opened == row.id
        let primaryLabel: String = {
            if groupedBy == .agent { return row.agent ?? row.label }
            if groupedBy == .tier { return row.tier.map(tierLabel) ?? L10n.text("未记录速度") }
            if groupedBy == .project && row.project == nil { return L10n.text("未记录项目") }
            if groupedBy == .session, let project = row.project, !project.isEmpty {
                return "\(project) · \(row.label)"
            }
            if groupedBy == .model && row.model == nil {
                return L10n.text("未记录模型")
            }
            if row.label.hasPrefix("/") { return URL(fileURLWithPath: row.label).lastPathComponent }
            return row.label
        }()
        let modelTag: String? = {
            if groupedBy == .model { return nil }
            if row.models.count > 1 { return row.models.joined(separator: ", ") }
            return row.model ?? row.models.first
        }()
        let agentTag: String? = {
            guard groupedBy != .agent, source.agents.count > 1 else { return nil }
            if let agent = row.agent { return agent }
            return row.agents.isEmpty ? nil : row.agents.joined(separator: ", ")
        }()
        let billingTag: String? = {
            let showBilling = groupedBy == .agent || source.billingModes.count > 1
            guard showBilling else { return nil }
            if let mode = row.billingMode { return billingModeLabel(mode) }
            let labels = row.billingModes.compactMap(billingModeLabel)
            return labels.isEmpty ? nil : labels.joined(separator: " / ")
        }()
        let timeTag = row.lastActiveAt.map { $0.formatted(.dateTime.month(.abbreviated).day().hour().minute().locale(L10n.locale)) }
        let tags: [String] = [
            agentTag,
            billingTag,
            modelTag,
            groupedBy == .tier ? nil : row.tier.map(tierLabel),
            groupedBy == .session ? timeTag : nil
        ].compactMap { $0 }
        let unpriced = row.totals.estimatedUSD == nil && row.totals.tokens > 0
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                opened = expanded ? nil : row.id
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: primaryLabel)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if !tags.isEmpty {
                            Text(verbatim: tags.joined(separator: " · "))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(verbatim: TokenFormatting.compact(row.totals))
                        .font(.callout.monospacedDigit())
                        .frame(width: 72, alignment: .trailing)
                        .help(TokenFormatting.exact(row.totals.tokens, locale: L10n.locale))
                    Text(verbatim: requestsText(row.totals.recordCount))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 82, alignment: .trailing)
                        .lineLimit(1)
                    Text(verbatim: costText(row.totals))
                        .font(.callout.monospacedDigit())
                        .frame(width: 92, alignment: .trailing)
                        .foregroundStyle(unpriced ? Color.secondary : Color.primary)
                }
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? Text("展开") : Text("收起"))
            if expanded {
                VStack(alignment: .leading, spacing: 5) {
                    tokenBreakdown(row.totals)
                    if let session = row.sessionID {
                        Text(verbatim: session).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                    if let project = row.project {
                        Text(verbatim: project).font(.caption2).textSelection(.enabled)
                    }
                    if !row.models.isEmpty {
                        Text(verbatim: row.models.joined(separator: ", "))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(.leading, 18)
                .padding(.bottom, 8)
            }
        }
    }

    @ViewBuilder private func tokenBreakdown(_ totals: AIUsageAnalytics.Totals) -> some View {
        if totals.recordCount == totals.unmeteredRecords {
            Text("这组记录没有可用的 Token 计量。").font(.caption2).foregroundStyle(.secondary)
        } else if totals.tokens > 0 && totals.tokens == totals.unclassifiedTokens {
            Text("只知道 Token 总量，来源未提供分项。").font(.caption2).foregroundStyle(.secondary)
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), alignment: .leading)], alignment: .leading, spacing: 4) {
                Text(String(format: L10n.text("输入 %@"), TokenFormatting.compact(totals.inputTokens)))
                Text(String(format: L10n.text("缓存命中 %@"), TokenFormatting.compact(totals.cachedInputTokens)))
                Text(String(format: L10n.text("缓存写入 %@"), TokenFormatting.compact(totals.cacheWriteTokens)))
                Text(String(format: L10n.text("输出 %@"), TokenFormatting.compact(totals.outputTokens)))
                Text(String(format: L10n.text("推理 %@"), TokenFormatting.compact(totals.reasoningTokens)))
                Text(String(format: L10n.text("未分类 %@"), TokenFormatting.compact(totals.unclassifiedTokens)))
                Text(String(format: L10n.text("计量记录 %lld"), totals.recordCount))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        HStack(spacing: 12) {
            Text(String(format: L10n.text("已定价 %lld"), totals.pricedRecords))
            Text(String(format: L10n.text("无价格 %lld"), totals.unpricedRecords))
            Text(String(format: L10n.text("未计量 %lld"), totals.unmeteredRecords))
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private func windowOffsetTitle(_ offset: Int) -> String {
        switch offset {
        case 0: L10n.text("当前窗口")
        case 1: L10n.text("上一窗口")
        case 2: L10n.text("2 个窗口前")
        default: String(format: L10n.text("%lld 个窗口前"), offset)
        }
    }

    private func windowRangeText(start: Date, end: Date) -> String {
        let style = Date.FormatStyle.dateTime.month(.abbreviated).day().hour().minute().locale(L10n.locale)
        return "\(start.formatted(style)) – \(end.formatted(style))"
    }

    private func billingModeLabel(_ mode: AIBillingMode) -> String? {
        switch mode {
        case .subscription: L10n.text("订阅")
        case .api: L10n.text("API")
        case .unknown: nil
        }
    }

    private func tierLabel(_ tier: String) -> String {
        switch tier.lowercased() {
        case "priority", "fast": L10n.text("高速")
        case "standard", "default": L10n.text("标准")
        default: tier
        }
    }

    private func requestsText(_ count: Int) -> String {
        String(format: L10n.text("%lld 请求"), count)
    }

    private func money(_ usdAmount: Double?) -> String {
        currency.format(usd: usdAmount, using: fxStatus.snapshot, locale: L10n.locale)
    }

    private func costText(_ totals: AIUsageAnalytics.Totals) -> String {
        if let usd = totals.estimatedUSD {
            return money(usd)
        }
        if totals.tokens > 0 && totals.unpricedRecords > 0 {
            return L10n.text("未核价")
        }
        return "—"
    }

    private func chartRange(_ end: Date) -> ClosedRange<Date> {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: end)
        let start = calendar.date(byAdding: .day, value: -(days - 1), to: today) ?? today
        let latest = calendar.date(byAdding: .day, value: 1, to: today) ?? end
        return start...latest
    }
}

struct AICostTrend: View {
    let report: AIUsageAnalytics.Report
    let bounds: ClosedRange<Date>
    let currency: AICurrency
    let rates: FXRateSnapshot
    @Binding var selection: DateInterval?
    @State private var anchor: DateInterval?
    @State private var hover: DateInterval?
    @State private var axis = TrendTimeAxis()
    @FocusState private var focused: Bool

    private var visible: ClosedRange<Date> { axis.visibleRange(in: bounds) }
    private var series: (title: LocalizedStringKey, buckets: [AIUsageAnalytics.CostBucket], minutes: Int?) {
        switch visible.upperBound.timeIntervalSince(visible.lowerBound) {
        case ...(2 * 3600): ("每 5 分钟费用", report.fiveMinute, 5)
        case ...(12 * 3600): ("每 15 分钟费用", report.quarterHourly, 15)
        case ...(48 * 3600): ("每小时费用", report.hourly, 60)
        default: ("每日费用", report.daily, nil)
        }
    }

    var body: some View {
        let range = visible
        let (title, samples, minutes) = series
        let buckets = samples.filter { range.contains($0.midpoint) }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                if range != bounds {
                    TrendResetButton { apply(.reset) }
                }
                if minutes != nil {
                    let dates = range.lowerBound..<range.upperBound.addingTimeInterval(-1)
                    Text(dates.formatted(.interval.month(.abbreviated).day().locale(L10n.locale)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if selection != nil {
                    Button("清除选点") { selection = nil; anchor = nil; hover = nil }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
            Chart(buckets) { bucket in costMarks(bucket) }
            .chartXScale(domain: range, range: .plotDimension(padding: 0))
            .chartYScale(range: .plotDimension(startPadding: 4, endPadding: 26))
            .chartPlotStyle { $0.clipped() }
            .chartXAxis {
                if range.upperBound.timeIntervalSince(range.lowerBound) <= 12 * 3600 {
                    AxisMarks(values: minuteTicks(in: range)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.hour().minute())
                    }
                } else {
                    AxisMarks(values: .automatic(desiredCount: 5))
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let amount = value.as(Double.self) {
                            Text(verbatim: formatConverted(amount)).font(.caption2.monospacedDigit())
                        }
                    }
                }
            }
            .chartOverlay { chart in
                GeometryReader { geometry in
                    if let frame = chart.plotFrame {
                        let plot = geometry[frame]
                        if let selection, !buckets.contains(where: { $0.interval == selection && $0.totals.estimatedUSD != nil }) {
                            HistoryTrend.SelectionMarker(interval: selection, visible: range, plot: plot)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        if let inspection = hover ?? selection,
                           let bucket = buckets.first(where: { $0.interval == inspection }) {
                            let cost = bucket.totals.estimatedUSD.map { currency.format(usd: $0, using: rates, locale: L10n.locale) }
                            TrendReadout(text: "\(Self.label(for: inspection)) · \(cost ?? L10n.text("未核价"))")
                                .frame(width: plot.width, height: plot.height, alignment: .topTrailing)
                                .position(x: plot.midX, y: plot.midY)
                                .allowsHitTesting(false)
                        }
                        TrendInput(canPan: range != bounds, tracksInspection: true, resetsOnDoubleClick: true,
                                   scrollsPageVertically: true, onRange: selectRange, onAction: apply)
                            .frame(width: plot.width, height: plot.height)
                            .position(x: plot.midX, y: plot.midY)
                            .accessibilityHidden(true)
                    }
                }
            }
            .frame(height: 164)
            .focusable()
            .focused($focused)
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
                guard let first = period(at: 0), let last = period(at: 1) else { return .ignored }
                let left = key.key == .leftArrow
                let extending = key.modifiers.contains(.shift)
                let cursor = selection.map { interval in
                    anchor?.start == interval.start ? interval.end.addingTimeInterval(-1) : interval.start
                }
                if let cursor, let current = period(containing: cursor),
                   let next = period(containing: left ? current.start.addingTimeInterval(-1) : current.end) {
                    select(min(max(next, first), last), extending: extending)
                } else {
                    select(left ? last : first, extending: false)
                }
                return .handled
            }
            .accessibilityLabel(Text(title))
            .accessibilityHint("点击起点和终点选择时段，按住 Shift 拖动也可选择。图表留白表示没有可用费用记录。")
            .trendAccessibilityActions(apply)
        }
    }

    private func minuteTicks(in range: ClosedRange<Date>) -> [Date] {
        let span = range.upperBound.timeIntervalSince(range.lowerBound)
        let minutes = [5, 15, 30, 60, 120].first { span <= Double($0 * 60 * 6) } ?? 120
        let start = Calendar.current.startOfDay(for: range.lowerBound)
        return stride(from: start, through: range.upperBound, by: Double(minutes * 60)).filter(range.contains)
    }

    @ChartContentBuilder
    private func costMarks(_ bucket: AIUsageAnalytics.CostBucket) -> some ChartContent {
        if let usd = bucket.totals.estimatedUSD {
            let x = PlottableValue.value("日期", bucket.midpoint)
            let y = PlottableValue.value("费用", currency.convert(usd: usd, using: rates))
            let segment = PlottableValue.value("Segment", bucket.segment)
            let pinned = selection?.start == bucket.interval.start || selection?.end == bucket.interval.end
            let preview = hover == bucket.interval
            AreaMark(x: x, y: y, series: segment, stacking: .unstacked)
                .foregroundStyle(LinearGradient(colors: [.accentColor.opacity(0.28), .accentColor.opacity(0.02)],
                                                startPoint: .top, endPoint: .bottom))
                .alignsMarkStylesWithPlotArea()
                .accessibilityHidden(true)
            LineMark(x: x, y: y, series: segment)
                .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            if pinned || preview {
                RuleMark(x: x)
                    .foregroundStyle(Color.accentColor.opacity(pinned ? 0.8 : 0.45))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: pinned ? [] : [3, 3]))
                    .accessibilityHidden(true)
            }
            PointMark(x: x, y: y)
                .symbolSize(pinned ? 80 : preview ? 45 : 13)
                .foregroundStyle(Color.accentColor)
                .accessibilityLabel(Self.label(for: bucket.interval))
                .accessibilityValue(currency.format(usd: usd, using: rates, locale: L10n.locale))
        }
    }

    private func period(containing date: Date) -> DateInterval? {
        guard let minutes = series.minutes else { return Calendar.current.dateInterval(of: .day, for: date) }
        guard let hour = Calendar.current.dateInterval(of: .hour, for: date) else { return nil }
        return AIUsageAnalytics.CostBucket.slot(at: date, in: hour, minutes: minutes)
    }

    private func period(at fraction: Double) -> DateInterval? {
        let domain = DateInterval(start: bounds.lowerBound, end: bounds.upperBound)
        return HistoryCalendar.inspectionMinute(at: fraction, visible: visible, in: domain).flatMap(period(containing:))
    }

    private func select(_ interval: DateInterval, extending: Bool) {
        if extending, let anchor, period(containing: anchor.start) == anchor {
            selection = DateInterval(start: min(anchor.start, interval.start), end: max(anchor.end, interval.end))
        } else {
            anchor = interval
            selection = interval
        }
        hover = nil
        focused = true
    }

    private func selectRange(from: Double, to: Double) {
        guard let first = period(at: from), let last = period(at: to) else { return }
        anchor = first
        select(last, extending: true)
    }

    private func apply(_ action: TrendInput.Action) {
        switch action {
        case let .hover(fraction):
            let next = fraction.flatMap(period(at:))
            if hover != next { hover = next }
            return
        case let .zoom(factor, anchor):
            axis.zoom(by: factor, anchor: anchor, in: bounds, minimumSpan: 30 * 60)
        case let .pan(fraction):
            axis.pan(by: fraction, in: bounds)
        case .reset:
            axis.reset()
        case let .select(fraction):
            guard let interval = period(at: fraction) else { return }
            select(interval, extending: selection == anchor)
        }
        hover = nil
    }

    static func label(for period: DateInterval) -> String {
        let date = Date.FormatStyle.dateTime.month().day().locale(L10n.locale)
        if Calendar.current.startOfDay(for: period.start) == period.start,
           Calendar.current.startOfDay(for: period.end) == period.end {
            let last = period.end.addingTimeInterval(-1)
            if Calendar.current.isDate(period.start, inSameDayAs: last) { return period.start.formatted(date) }
            return (period.start..<last).formatted(.interval.month(.abbreviated).day().locale(L10n.locale))
        }
        return (period.start..<period.end).formatted(.interval.month(.abbreviated).day().hour().minute().locale(L10n.locale))
    }

    private func formatConverted(_ amount: Double) -> String {
        let style = FloatingPointFormatStyle<Double>.Currency(code: currency.rawValue, locale: L10n.locale)
        let precision: ClosedRange<Int> = currency == .jpy || amount == 0 ? 0...0 : (amount >= 1 ? 0...2 : 2...3)
        return amount.formatted(style.precision(.fractionLength(precision)))
    }
}
