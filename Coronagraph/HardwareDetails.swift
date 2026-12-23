import AppKit
import Charts
import SwiftUI

struct MemorySummary: View {
    let monitor: Monitor

    var body: some View {
        let hardware = monitor.hardware
        let pressure = hardware.memoryPressure
        VStack(alignment: .leading, spacing: 8) {
            Text("已用内存").font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline) {
                Text(hardware.memoryUsed.map(MetricText.memory) ?? "—")
                    .font(Dashboard.valueFont).fixedSize()
                Spacer()
                Text("物理内存 \(MetricText.memory(hardware.memoryTotal))")
                    .font(.callout).monospacedDigit().fixedSize()
            }
            HStack {
                Text("内存压力 \(pressure?.title ?? "—")")
                    .foregroundStyle(pressure == .critical ? Color.red : pressure == .warning ? .orange : .secondary)
                Spacer()
                Text("交换使用量 \(hardware.swapUsed.map(MetricText.memory) ?? "—")")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.caption)
        }
    }
}

struct BatterySummary: View {
    let monitor: Monitor

    var body: some View {
        if let battery = monitor.hardware.battery {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: battery.symbol)
                        .accessibilityHidden(true)
                    Text(MetricText.percent(battery.percent)).font(Dashboard.valueFont)
                    Spacer(minLength: 12)
                }
                .font(.system(size: 23, weight: .medium))
                .padding(.bottom, 4)
                LabeledContent("状态", value: battery.summaryStatusTitle).font(.callout)
                if battery.state == .charging || battery.state == .discharging {
                    LabeledContent(
                        L10n.text(battery.state == .charging ? "预计充满时间" : "预计剩余时间")
                    ) {
                        Text(estimate(battery.estimatedMinutes)).monospacedDigit().fixedSize()
                    }
                    .font(.callout)
                }
            }
        } else {
            Label("无内建电池数据", systemImage: "battery.0percent")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func estimate(_ minutes: Int?) -> String {
        guard let minutes else { return L10n.text("正在估算") }
        guard minutes > 0 else { return L10n.text("不到 1 分钟") }
        return Duration.seconds(Double(minutes) * 60)
            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated).locale(L10n.locale))
    }
}

struct HistoryTrend: View {
    enum Scale: Equatable {
        case percent, cpuTime, bytes, energy

        func label(_ value: Double) -> String {
            switch self {
            case .percent: MetricText.percent(Int(value.rounded()))
            case .cpuTime: MetricText.decimal(value, unit: "s")
            case .energy: MetricText.energy(value)
            case .bytes: MetricText.size(value >= Double(UInt64.max) ? .max : UInt64(max(0, value).rounded(.down)))
            }
        }
    }

    struct Inspection: Equatable {
        var hover: Date?
        var pinned: Date?
        var end: Date?
        var minute: Date? { hover ?? pinned }

        var selectedRange: DateInterval? {
            guard let pinned else { return nil }
            let other = end ?? pinned
            return DateInterval(start: min(pinned, other),
                                end: max(pinned, other).addingTimeInterval(HistoryCalendar.minute))
        }

        mutating func select(_ minute: Date, allowsRange: Bool) {
            if allowsRange, let pinned, end == nil, pinned != minute {
                hover = nil
                end = minute
            } else {
                self = Inspection(pinned: minute)
            }
        }
    }

    enum Power: CaseIterable, Hashable {
        case charging, adapter, battery, unknown

        init(_ sample: BatterySample) {
            if sample.state == .charging {
                self = .charging
            } else {
                switch sample.powerSource {
                case .adapter: self = .adapter
                case .battery: self = .battery
                case .unknown: self = .unknown
                }
            }
        }

        var color: Color {
            switch self {
            case .charging: .green
            case .adapter: .purple
            case .battery: .accentColor
            case .unknown: .secondary
            }
        }

        var title: LocalizedStringKey {
            switch self {
            case .charging: "正在充电"
            case .adapter: "电源适配器"
            case .battery: "电池供电"
            case .unknown: "未知"
            }
        }
    }

    struct Sample {
        let date: Date
        let value: Double?
        var power: Power? = nil
        var plottedValue: Double { value ?? 0 }
    }

    struct ValueAxis: Equatable {
        private(set) var upper: Double = 0
        private var scale: Scale?
        private var span: TimeInterval = 0
        private var revision = 0

        mutating func fit(peak: Double?, scale: Scale, span: TimeInterval, revision: Int) {
            let refit = self.scale != scale || self.revision != revision || self.span == 0 ||
                span < self.span * 0.8 || span > self.span * 1.25
            if refit {
                upper = 0
                self.span = span
                self.scale = scale
                self.revision = revision
            }
            if scale == .percent { upper = 100; return }
            let minimum: Double = scale == .bytes ? 2 : 1
            let value = max(minimum, peak ?? 0)
            // A pan can expand the axis only for a peak that is actually visible.
            if value > upper {
                let step = pow(10, floor(log10(value))) / 4
                upper = max(minimum, ceil(value / step) * step)
            }
        }
    }

    struct GapLine {
        let start: Date
        let end: Date
        let startValue: Double?
        let endValue: Double?

        func clipped(to visible: ClosedRange<Date>) -> GapLine? {
            let lower = max(start, visible.lowerBound)
            let upper = min(end, visible.upperBound)
            guard lower < upper else { return nil }
            func value(at date: Date) -> Double? {
                guard let startValue, let endValue else { return nil }
                let fraction = date.timeIntervalSince(start) / end.timeIntervalSince(start)
                return startValue + (endValue - startValue) * fraction
            }
            return GapLine(start: lower, end: upper, startValue: value(at: lower), endValue: value(at: upper))
        }
    }

    @Observable final class HoverState {
        var minute: Date?
    }

    private struct Segment: Identifiable {
        let id: Int
        let power: Power?
        let secondary: Bool
        var samples: [Sample]
    }

    let title: LocalizedStringKey
    let metric: LocalizedStringKey
    let samples: [Sample]
    let range: DateInterval
    let maximumGap: TimeInterval
    let height: CGFloat
    var minimumDisplaySpan: TimeInterval = 5 * 60
    var scale: Scale = .percent
    var inspection: Binding<Inspection>? = nil
    var showsSampleReadout = false
    var secondarySamples: [Sample] = []
    var viewport: Binding<DateInterval>? = nil
    var resetViewport: (() -> Void)? = nil
    var missingRanges: [DateInterval] = []
    var dataRange: DateInterval? = nil
    var loading = false
    var axisRevision = 0
    @State private var valueAxis = ValueAxis()
    @State private var hoverState = HoverState()
    @State private var timeAxis = TrendTimeAxis()
    @FocusState private var focused: Bool
    @Environment(\.calendar) private var calendar

    var body: some View {
        let domain = viewport?.wrappedValue ?? range
        let bounds = domain.start...domain.end
        let visible = viewport == nil ? timeAxis.visibleRange(in: bounds) : bounds
        let isZoomed = visible != bounds || resetViewport != nil
        let marks = segments(samples, in: visible) + segments(secondarySamples, in: visible, secondary: true)
        let primaryGaps = Self.gapLines(samples, missing: missingRanges, maximumGap: maximumGap, visible: visible)
        let secondaryGaps = secondarySamples.isEmpty ? [] :
            Self.gapLines(secondarySamples, missing: missingRanges, maximumGap: maximumGap, visible: visible)
        let span = visible.upperBound.timeIntervalSince(visible.lowerBound)
        let peak = marks.lazy.flatMap(\.samples).compactMap(\.value).max()
        let fittedAxis = fitted(peak: peak, span: span)
        let upperValue = fittedAxis.upper
        let powerModes = Power.allCases.filter { power in marks.contains { $0.power == power } }
        let timeFormat = Date.FormatStyle().hour().minute()
        let axisFormat = if span <= 5 * 60 {
            timeFormat.second()
        } else if span <= 24 * 60 * 60 {
            timeFormat
        } else if span <= 3 * 24 * 60 * 60 {
            Date.FormatStyle().month(.abbreviated).day().hour().minute()
        } else if span > 365 * 24 * 60 * 60 {
            Date.FormatStyle().year().month(.abbreviated)
        } else {
            Date.FormatStyle().month(.abbreviated).day()
        }

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.caption.weight(.medium))
                if isZoomed {
                    TrendResetButton { apply(.reset, in: bounds) }
                }
                Spacer()
                if loading && (!marks.isEmpty || !primaryGaps.isEmpty) {
                    Text("正在加载历史").font(.caption2)
                }
                if scale == .bytes {
                    Label("下载", systemImage: "arrow.down").foregroundStyle(Color.accentColor)
                    Label("上传", systemImage: "arrow.up").foregroundStyle(Color.orange)
                }
                ForEach(powerModes, id: \.self) { power in
                    Label {
                        Text(power.title)
                    } icon: {
                        Circle().fill(power.color).frame(width: 6, height: 6)
                    }
                    .font(.caption2)
                }
            }
            .frame(height: 16)
            .foregroundStyle(.secondary)

            Chart {
                ForEach(marks) { segment in
                    let color = segment.secondary ? Color.orange : (segment.power?.color ?? Color.accentColor)
                    if segment.samples.count == 1, let sample = segment.samples.first, let value = sample.value {
                        PointMark(x: .value("时间", sample.date), y: .value(metric, value))
                            .foregroundStyle(color).symbolSize(18)
                    } else {
                        LinePlot(segment.samples, x: .value("时间", \.date), y: .value(metric, \.plottedValue),
                                 series: .value("时段", segment.id))
                            .foregroundStyle(color)
                    }
                }
            }
            .chartXScale(domain: visible, range: .plotDimension(padding: inspection == nil ? 4 : 0))
            .chartYScale(domain: 0...upperValue, range: .plotDimension(padding: 4))
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) {
                    AxisGridLine()
                    AxisValueLabel(format: axisFormat, anchor: .top)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: [0.0, upperValue / 2, upperValue]) { value in
                    AxisGridLine()
                    AxisValueLabel(anchor: .trailing) {
                        if let number = value.as(Double.self) { Text(scale.label(number)) }
                    }
                }
            }
            .chartOverlay { chart in
                GeometryReader { geometry in
                    let plot = chart.plotFrame.map { geometry[$0] } ?? CGRect(origin: .zero, size: geometry.size)
                    if marks.isEmpty && primaryGaps.isEmpty && secondaryGaps.isEmpty {
                        Text(L10n.text(loading ? "正在加载历史" : "这一时段没有采样"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .position(x: plot.midX, y: plot.midY)
                            .allowsHitTesting(false)
                    }
                    let primaryPath = gapPath(primaryGaps.filter { $0.startValue != nil }, chart: chart, plot: plot)
                    let secondaryPath = gapPath(secondaryGaps.filter { $0.startValue != nil }, chart: chart, plot: plot)
                    let unknownPath = gapPath(primaryGaps.filter { $0.startValue == nil }, chart: chart, plot: plot)
                    Canvas { context, _ in
                        context.clip(to: Path(plot))
                        let dash = StrokeStyle(lineWidth: 1.5, dash: [5, 4])
                        context.stroke(primaryPath, with: .color(Color.accentColor.opacity(0.85)), style: dash)
                        context.stroke(secondaryPath, with: .color(Color.orange.opacity(0.85)), style: dash)
                        context.stroke(unknownPath, with: .color(.secondary), style: dash)
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
                    if let inspection {
                        let selection = inspection.wrappedValue
                        let interval = selection.hover.map { DateInterval(start: $0, duration: HistoryCalendar.minute) }
                            ?? selection.selectedRange
                        SelectionMarker(interval: interval, visible: visible, plot: plot)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                        if showsSampleReadout {
                            HoverReadout(hover: hoverState, inspection: inspection.wrappedValue,
                                         usesViewport: viewport != nil, visible: visible) { minute, hovering in
                                sampleReadout(at: minute, hovering: hovering, gaps: primaryGaps + secondaryGaps)
                            }
                            .frame(width: plot.width, height: plot.height, alignment: .topTrailing)
                            .position(x: plot.midX, y: plot.midY)
                            .allowsHitTesting(false)
                        }
                    }
                    TrendInput(canPan: isZoomed || viewport != nil, tracksInspection: inspection != nil,
                               resetsOnDoubleClick: viewport == nil) { action in
                        apply(action, in: bounds)
                    }
                    .frame(width: plot.width, height: plot.height)
                    .position(x: plot.midX, y: plot.midY)
                    .accessibilityHidden(true)
                }
            }
            .frame(height: height)
            .focusable(inspection != nil)
            .focused($focused)
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
                guard inspection != nil else { return .ignored }
                stepSelection(press.key == .leftArrow ? -1 : 1, in: visible,
                              extending: viewport != nil && press.modifiers.contains(.shift))
                return .handled
            }
            .onChange(of: fittedAxis, initial: true) { _, next in valueAxis = next }
            .accessibilityLabel(Text(metric))
            .trendAccessibilityActions { apply($0, in: bounds) }
        }
    }

    private func fitted(peak: Double?, span: TimeInterval) -> ValueAxis {
        var next = valueAxis
        next.fit(peak: peak, scale: scale, span: span, revision: axisRevision)
        return next
    }

    private struct HoverReadout: View {
        let hover: HoverState
        let inspection: Inspection
        let usesViewport: Bool
        let visible: ClosedRange<Date>
        let label: (Date, Bool) -> String?

        var body: some View {
            let hovered = usesViewport ? hover.minute : inspection.hover
            let pinned = inspection.end == nil ? inspection.pinned : nil
            if let minute = hovered ?? pinned, minute < visible.upperBound,
               minute.addingTimeInterval(HistoryCalendar.minute) > visible.lowerBound,
               let text = label(minute, hovered != nil) {
                TrendReadout(text: text)
            }
        }
    }

    private func sampleReadout(at minute: Date, hovering: Bool, gaps: [GapLine]) -> String? {
        let end = minute.addingTimeInterval(HistoryCalendar.minute)
        func lastValue(in data: [Sample]) -> Double? {
            let first = Self.insertionIndex(data, at: minute)
            let last = Self.insertionIndex(data, at: end)
            return data[first..<last].last { $0.value != nil }?.value
        }
        let value = lastValue(in: samples)
        let secondary = lastValue(in: secondarySamples)
        let time = minute.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: L10n.locale,
                                                     calendar: calendar, timeZone: calendar.timeZone))
        let partial = missingRanges.contains { $0.start < end && $0.end > minute }
        if value == nil && secondary == nil {
            guard hovering else { return nil }
            if partial || gaps.contains(where: { $0.start < end && $0.end > minute }) {
                return "\(time) · \(L10n.text("未采集"))"
            }
            let pending = loading && !(dataRange.map { minute >= $0.start && minute < $0.end } ?? false)
            return "\(time) · \(L10n.text(pending ? "正在加载历史" : "暂无分钟记录"))"
        }
        let label = scale == .bytes
            ? "\(time) · ↓ \(value.map(scale.label) ?? "—")  ↑ \(secondary.map(scale.label) ?? "—")"
            : "\(time) · \(value.map(scale.label) ?? "—")"
        return hovering && partial ? label + " · " + L10n.text("部分采集") : label
    }

    private func gapPath(_ gaps: [GapLine], chart: ChartProxy, plot: CGRect) -> Path {
        Path { path in
            for gap in gaps {
                guard let left = chart.position(forX: gap.start), let right = chart.position(forX: gap.end) else { continue }
                let firstY = gap.startValue.flatMap { chart.position(forY: $0) } ?? plot.height / 2
                let lastY = gap.endValue.flatMap { chart.position(forY: $0) } ?? plot.height / 2
                path.move(to: CGPoint(x: plot.minX + left, y: plot.minY + firstY))
                path.addLine(to: CGPoint(x: plot.minX + right, y: plot.minY + lastY))
            }
        }
    }

    static func gapLines(_ samples: [Sample], missing: [DateInterval], maximumGap: TimeInterval,
                         visible: ClosedRange<Date>) -> [GapLine] {
        var result: [GapLine] = []
        var first: Sample?
        var previous: Sample?
        var hasMissingValue = false
        func append(_ start: Date, _ end: Date, _ left: Double?, _ right: Double?) {
            if let gap = GapLine(start: start, end: end, startValue: left, endValue: right).clipped(to: visible) {
                result.append(gap)
            }
        }
        for sample in Self.nearbySamples(samples, in: visible) {
            guard let value = sample.value else {
                hasMissingValue = true
                continue
            }
            if let previous, hasMissingValue || sample.date.timeIntervalSince(previous.date) > maximumGap {
                append(previous.date, sample.date, previous.value, value)
            }
            if first == nil { first = sample }
            previous = sample
            hasMissingValue = false
        }
        // A partial-minute coverage gap can still have a measured value. Only whole missing minutes
        // produce an unmeasured edge of the line; the tooltip explains partial coverage.
        for interval in missing {
            let floor = HistoryCalendar.minuteStart(interval.start)
            let start = floor == interval.start ? floor : floor.addingTimeInterval(HistoryCalendar.minute)
            let end = HistoryCalendar.minuteStart(interval.end)
            guard start < end else { continue }
            if let first, end <= first.date {
                append(start, end, first.value, first.value)
            } else if let previous, start >= previous.date.addingTimeInterval(HistoryCalendar.minute) {
                let edge = start == previous.date.addingTimeInterval(HistoryCalendar.minute) ? previous.date : start
                append(edge, end, previous.value, previous.value)
            } else if first == nil {
                append(start, end, nil, nil)
            }
        }
        return result
    }

    private func apply(_ action: TrendInput.Action, in bounds: ClosedRange<Date>) {
        let domain = viewport?.wrappedValue ?? range
        let visible = viewport == nil ? timeAxis.visibleRange(in: bounds) : domain.start...domain.end
        // The statistics viewport can move independently of the current date filter.
        let limits = viewport == nil ? bounds : Date.distantPast...Date.distantFuture
        var updated = viewport == nil ? timeAxis : TrendTimeAxis(selection: domain.start...domain.end)
        switch action {
        case let .zoom(factor, anchor):
            hoverState.minute = nil
            inspection?.wrappedValue.hover = nil
            updated.zoom(by: factor, anchor: anchor, in: limits, minimumSpan: minimumDisplaySpan)
        case let .pan(fraction):
            hoverState.minute = nil
            inspection?.wrappedValue.hover = nil
            updated.pan(by: fraction, in: limits)
        case .reset:
            hoverState.minute = nil
            if viewport != nil {
                resetViewport?()
                return
            }
            inspection?.wrappedValue = Inspection()
            updated.reset()
        case let .hover(fraction):
            let minute = fraction.flatMap {
                HistoryCalendar.inspectionMinute(at: $0, visible: visible, in: domain)
            }
            if viewport != nil {
                if hoverState.minute != minute { hoverState.minute = minute }
            } else if inspection?.wrappedValue.hover != minute {
                inspection?.wrappedValue.hover = minute
            }
            return
        case let .select(fraction):
            if let minute = HistoryCalendar.inspectionMinute(at: fraction, visible: visible, in: domain) {
                inspection?.wrappedValue.select(minute, allowsRange: viewport != nil)
            }
            focused = true
            return
        }
        if let viewport {
            let next = updated.visibleRange(in: limits)
            let interval = DateInterval(start: next.lowerBound, end: next.upperBound)
            if interval != domain { viewport.wrappedValue = interval }
        } else if updated != timeAxis {
            timeAxis = updated
        }
    }

    struct SelectionMarker: View {
        let interval: DateInterval?
        let visible: ClosedRange<Date>
        let plot: CGRect

        var body: some View {
            if let interval, let rect = marker(for: interval) {
                Rectangle()
                    .fill(Color.accentColor.opacity(0.28))
                    .frame(width: rect.width, height: plot.height)
                    .position(x: rect.midX, y: plot.midY)
            }
        }

        private func marker(for interval: DateInterval) -> CGRect? {
            let span = visible.upperBound.timeIntervalSince(visible.lowerBound)
            guard span > 0, interval.start < visible.upperBound, interval.end > visible.lowerBound else { return nil }
            let left = plot.minX + plot.width * max(0, interval.start.timeIntervalSince(visible.lowerBound) / span)
            let right = plot.minX + plot.width * min(1, interval.end.timeIntervalSince(visible.lowerBound) / span)
            let width = min(plot.width, max(6, right - left))
            let x = min(max(plot.minX, (left + right - width) / 2), plot.maxX - width)
            return CGRect(x: x, y: plot.minY, width: width, height: plot.height)
        }
    }

    private func stepSelection(_ step: Double, in visible: ClosedRange<Date>, extending: Bool) {
        let domain = viewport?.wrappedValue ?? range
        guard let first = HistoryCalendar.inspectionMinute(at: 0, visible: visible, in: domain),
              let last = HistoryCalendar.inspectionMinute(at: 1, visible: visible, in: domain) else { return }
        let current = inspection?.wrappedValue
        let anchor = current?.pinned ?? first
        let cursor = extending ? current?.end ?? anchor : anchor
        let next = min(max(cursor.addingTimeInterval(step * HistoryCalendar.minute), first), last)
        inspection?.wrappedValue = extending
            ? Inspection(pinned: anchor, end: next == anchor ? nil : next)
            : Inspection(pinned: current?.pinned == nil ? first : next)
    }

    nonisolated static func insertionIndex(_ samples: [Sample], at date: Date, after: Bool = false) -> Int {
        var lower = 0
        var upper = samples.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if samples[middle].date < date || (after && samples[middle].date == date) { lower = middle + 1 }
            else { upper = middle }
        }
        return lower
    }

    private static func nearbySamples(_ samples: [Sample], in domain: ClosedRange<Date>) -> ArraySlice<Sample> {
        var first = max(0, insertionIndex(samples, at: domain.lowerBound) - 1)
        var end = min(samples.count, insertionIndex(samples, at: domain.upperBound, after: true) + 1)
        while first > 0 && samples[first].value == nil { first -= 1 }
        while end < samples.count && samples[end - 1].value == nil { end += 1 }
        return samples[first..<end]
    }

    private func segments(_ samples: [Sample], in domain: ClosedRange<Date>, secondary: Bool = false) -> [Segment] {
        var result: [Segment] = []
        var previous: Sample?
        let span = domain.upperBound.timeIntervalSince(domain.lowerBound)
        let width = max(1, floor(span / 1_200 + 0.000_001))
        let lower = floor(domain.lowerBound.timeIntervalSince1970 / width) * width - width
        let upper = ceil(domain.upperBound.timeIntervalSince1970 / width) * width + width
        let padded = Date(timeIntervalSince1970: lower)...Date(timeIntervalSince1970: upper)
        for sample in Self.nearbySamples(samples, in: padded) {
            guard sample.value != nil else {
                previous = nil
                continue
            }
            if let previous, previous.power == sample.power,
               sample.date.timeIntervalSince(previous.date) <= maximumGap {
                result[result.count - 1].samples.append(sample)
            } else {
                result.append(Segment(id: 2 * result.count + (secondary ? 1 : 0), power: sample.power, secondary: secondary, samples: [sample]))
            }
            previous = sample
        }
        for index in result.indices {
            let reduced = Self.stableExtrema(result[index].samples, width: width)
            result[index].samples = Self.clipRun(reduced, to: domain)
        }
        result.removeAll { $0.samples.isEmpty }
        return result
    }

    // Bucket boundaries are absolute timestamps, never the first point in the viewport.
    static func stableExtrema(_ samples: [Sample], width: TimeInterval) -> [Sample] {
        guard let first = samples.first, let last = samples.last, samples.count > 2 else { return samples }
        var result: [Sample] = [first]
        var offset = 0
        while offset < samples.count {
            let bucket = floor(samples[offset].date.timeIntervalSince1970 / width)
            var end = offset + 1
            var low = samples[offset]
            var high = low
            while end < samples.count && floor(samples[end].date.timeIntervalSince1970 / width) == bucket {
                let sample = samples[end]
                if sample.plottedValue < low.plottedValue { low = sample }
                if sample.plottedValue > high.plottedValue { high = sample }
                end += 1
            }
            for point in low.date <= high.date ? [low, high] : [high, low] where point.date != result.last?.date {
                result.append(point)
            }
            offset = end
        }
        if last.date != result.last?.date { result.append(last) }
        return result
    }

    static func clipRun(_ samples: [Sample], to domain: ClosedRange<Date>) -> [Sample] {
        guard let first = samples.first, let last = samples.last,
              first.date <= domain.upperBound, last.date >= domain.lowerBound else { return [] }
        func edge(_ date: Date) -> Sample? {
            guard let next = samples.firstIndex(where: { $0.date > date }), next > 0 else { return nil }
            let left = samples[next - 1]
            let right = samples[next]
            guard left.date < date, let a = left.value, let b = right.value else { return nil }
            let fraction = date.timeIntervalSince(left.date) / right.date.timeIntervalSince(left.date)
            return Sample(date: date, value: a + (b - a) * fraction, power: left.power)
        }
        var result = samples.filter { domain.contains($0.date) }
        if let start = edge(domain.lowerBound) { result.insert(start, at: 0) }
        if let end = edge(domain.upperBound) { result.append(end) }
        return result
    }
}

extension HistoryTrend.Sample {
    init(battery sample: BatterySample) {
        self.init(date: sample.date, value: Double(sample.percent), power: .init(sample))
    }
}

struct TrendResetButton: View {
    let reset: () -> Void

    var body: some View {
        Button(action: reset) {
            Image(systemName: "arrow.counterclockwise")
                .frame(width: 20, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("重置时间轴")
        .help("重置时间轴")
    }
}

struct TrendReadout: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.monospacedDigit())
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(.regularMaterial, in: .rect(cornerRadius: 4))
            .padding(4)
    }
}

extension View {
    func trendAccessibilityActions(_ apply: @escaping (TrendInput.Action) -> Void) -> some View {
        accessibilityAction(named: Text("放大时间轴")) { apply(.zoom(2, anchor: 0.5)) }
            .accessibilityAction(named: Text("缩小时间轴")) { apply(.zoom(0.5, anchor: 0.5)) }
            .accessibilityAction(named: Text("查看更早记录")) { apply(.pan(-0.25)) }
            .accessibilityAction(named: Text("查看更新记录")) { apply(.pan(0.25)) }
            .accessibilityAction(named: Text("重置时间轴")) { apply(.reset) }
    }
}

struct TrendInput: NSViewRepresentable {
    enum Action {
        case zoom(Double, anchor: Double)
        case pan(Double)
        case reset
        case hover(Double?)
        case select(Double)
    }

    let canPan: Bool
    let tracksInspection: Bool
    let resetsOnDoubleClick: Bool
    var scrollsPageVertically = false
    var onRange: ((Double, Double) -> Void)? = nil
    let onAction: (Action) -> Void

    func makeNSView(context: Context) -> InputView {
        let input = InputView()
        input.identifier = NSUserInterfaceItemIdentifier("Coronagraph.HistoryTrend.Input")
        return input
    }

    func updateNSView(_ view: InputView, context: Context) {
        view.onAction = onAction
        view.resetsOnDoubleClick = resetsOnDoubleClick
        view.onRange = onRange
        view.scrollsPageVertically = scrollsPageVertically
        if view.tracksInspection != tracksInspection {
            view.tracksInspection = tracksInspection
            view.updateTrackingAreas()
        }
        if view.canPan != canPan {
            view.canPan = canPan
            view.window?.invalidateCursorRects(for: view)
        }
    }

    final class InputView: NSView {
        var onAction: (Action) -> Void = { _ in }
        var canPan = false
        var tracksInspection = false
        var resetsOnDoubleClick = false
        var onRange: ((Double, Double) -> Void)?
        private var selectingRange = false
        var scrollsPageVertically = false
        private var dragX: CGFloat?
        private var didDrag = false
        private var pointerTracking: NSTrackingArea?
        private var pinchAnchor: Double?
        private var scrollingHorizontally: Bool?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let pointerTracking { removeTrackingArea(pointerTracking) }
            pointerTracking = nil
            if tracksInspection {
                let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect,
                    .mouseEnteredAndExited, .mouseMoved], owner: self, userInfo: nil)
                addTrackingArea(area)
                pointerTracking = area
            }
        }

        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
        override func mouseMoved(with event: NSEvent) { onAction(.hover(anchor(for: event))) }
        override func mouseExited(with event: NSEvent) { onAction(.hover(nil)) }

        override func resetCursorRects() {
            super.resetCursorRects()
            if canPan { addCursorRect(bounds, cursor: .openHand) }
        }

        override func magnify(with event: NSEvent) {
            if event.phase.contains(.began) || pinchAnchor == nil {
                pinchAnchor = anchor(for: event)
            }
            if let pinchAnchor, event.magnification != 0 {
                onAction(.zoom(1 + Double(event.magnification), anchor: pinchAnchor))
            }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) { pinchAnchor = nil }
        }

        override func scrollWheel(with event: NSEvent) {
            let x = event.scrollingDeltaX
            let y = event.scrollingDeltaY
            let continuous = !event.phase.isEmpty || !event.momentumPhase.isEmpty
            if event.phase.contains(.began) || event.phase.contains(.mayBegin) { scrollingHorizontally = nil }
            let horizontal = continuous ? scrollingHorizontally ?? (abs(x) > abs(y)) : abs(x) > abs(y)
            if continuous && (x != 0 || y != 0) { scrollingHorizontally = horizontal }
            let shift = event.modifierFlags.contains(.shift)
            if scrollsPageVertically && event.hasPreciseScrollingDeltas && !horizontal && !shift {
                super.scrollWheel(with: event)
                return
            }
            guard x != 0 || y != 0 else { return }
            if horizontal || shift {
                let points = (shift && x == 0 ? y : x) * (event.hasPreciseScrollingDeltas ? 1 : 16)
                onAction(.pan(-Double(points / max(bounds.width, 1))))
            } else if event.momentumPhase.isEmpty {
                let sensitivity = event.hasPreciseScrollingDeltas ? 0.008 : 0.16
                let step = min(max(Double(y) * sensitivity, -1.5), 1.5)
                onAction(.zoom(exp(step), anchor: anchor(for: event)))
            }
        }

        override func mouseDown(with event: NSEvent) {
            didDrag = false
            selectingRange = onRange != nil && (!canPan || event.modifierFlags.contains(.shift))
            if event.clickCount == 2 && resetsOnDoubleClick {
                dragX = nil
                onAction(.reset)
            } else {
                dragX = convert(event.locationInWindow, from: nil).x
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let dragX else { return }
            let x = convert(event.locationInWindow, from: nil).x
            // A small pointer drift during a click should still pin the sample.
            guard didDrag || abs(x - dragX) >= 3 else { return }
            didDrag = true
            if selectingRange {
                onRange?(Double(dragX / max(bounds.width, 1)), anchor(for: event))
                return
            }
            self.dragX = x
            onAction(.pan(Double((dragX - x) / max(bounds.width, 1))))
        }

        override func mouseUp(with event: NSEvent) {
            if tracksInspection, dragX != nil, !didDrag, bounds.contains(convert(event.locationInWindow, from: nil)) {
                onAction(.select(anchor(for: event)))
            }
            dragX = nil
        }

        private func anchor(for event: NSEvent) -> Double {
            Double(convert(event.locationInWindow, from: nil).x / max(bounds.width, 1))
        }
    }
}
