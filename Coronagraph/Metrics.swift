import Foundation
import Observation
import Synchronization

struct Bytes: Equatable, Sendable, Encodable {
    var down: UInt64 = 0
    var up: UInt64 = 0

    var total: UInt64 { Self.add(down, up) }

    static func + (lhs: Self, rhs: Self) -> Self {
        .init(down: add(lhs.down, rhs.down), up: add(lhs.up, rhs.up))
    }

    func difference(from earlier: Self) -> Self? {
        guard down >= earlier.down, up >= earlier.up else { return nil }
        return .init(down: down - earlier.down, up: up - earlier.up)
    }

    func residual(after other: Self) -> Self {
        .init(down: down > other.down ? down - other.down : 0,
              up: up > other.up ? up - other.up : 0)
    }

    func rate(over seconds: TimeInterval) -> Self {
        Bytes(down: perSecond(down, seconds), up: perSecond(up, seconds))
    }

    private static func add(_ first: UInt64, _ second: UInt64) -> UInt64 {
        let (total, overflow) = first.addingReportingOverflow(second)
        return overflow ? .max : total
    }

    private func perSecond(_ bytes: UInt64, _ seconds: TimeInterval) -> UInt64 {
        guard seconds > 0 else { return 0 }
        let result = Double(bytes) / seconds
        return result >= Double(UInt64.max) ? .max : UInt64(result)
    }
}

struct Battery: Equatable, Sendable {
    enum PowerSource: String, Sendable, Encodable {
        case adapter, battery, unknown

        var title: String {
            switch self {
            case .adapter: L10n.text("电源适配器")
            case .battery: L10n.text("电池")
            case .unknown: L10n.text("未知")
            }
        }
    }

    enum ChargeState: String, Sendable, Encodable {
        case charging, charged, notCharging, discharging, unknown

        var title: String {
            switch self {
            case .charging: L10n.text("正在充电")
            case .charged: L10n.text("已充满电")
            case .notCharging: L10n.text("不在充电")
            case .discharging: L10n.text("正在使用电池供电")
            case .unknown: L10n.text("未知")
            }
        }
    }

    let percent: Int
    let powerSource: PowerSource
    let state: ChargeState
    let estimatedMinutes: Int?

    init(percent: Int, powerSource: PowerSource, isCharging: Bool?, isFull: Bool,
         minutesToFull: Int?, minutesToEmpty: Int?) {
        self.percent = percent
        self.powerSource = powerSource
        if isCharging == true {
            state = .charging
        } else {
            switch powerSource {
            case .adapter:
                if isFull {
                    state = .charged
                } else {
                    state = isCharging == false ? .notCharging : .unknown
                }
            case .battery:
                state = .discharging
            case .unknown:
                state = .unknown
            }
        }
        let estimate: Int?
        switch state {
        case .charging: estimate = minutesToFull
        case .discharging: estimate = minutesToEmpty
        default: estimate = nil
        }
        estimatedMinutes = estimate.flatMap { $0 >= 0 ? $0 : nil }
    }

    var summaryStatusTitle: String {
        if state == .charging { return state.title }
        if powerSource == .battery { return L10n.text("电池供电") }
        return powerSource.title
    }

    var symbol: String {
        if state == .charging { return "battery.100percent.bolt" }
        if powerSource == .adapter { return "bolt.circle" }
        switch percent {
        case 0...10: return "battery.0percent"
        case 11...35: return "battery.25percent"
        case 36...60: return "battery.50percent"
        case 61...85: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}

struct BatterySample: Equatable, Sendable, Encodable {
    static let interval: TimeInterval = 60
    static let window: TimeInterval = 24 * 60 * 60

    let date: Date
    let percent: Int
    let powerSource: Battery.PowerSource
    let state: Battery.ChargeState

    func shouldFollow(_ previous: Self) -> Bool {
        let elapsed = date.timeIntervalSince(previous.date)
        return elapsed < 0 || elapsed >= Self.interval
            || powerSource != previous.powerSource || state != previous.state
    }
}

enum MemoryPressure: Equatable, Sendable {
    case normal, warning, critical

    var title: String {
        switch self {
        case .normal: L10n.text("正常")
        case .warning: L10n.text("警告")
        case .critical: L10n.text("严重")
        }
    }
}

struct UtilizationSample: Sendable, Encodable {
    static let interval: TimeInterval = 60

    let date: Date
    let memory: Int?
    let gpu: Int?
    var cpu: Int? = nil
}

struct HistoryTrendPoint: Sendable {
    let date: Date
    let value: Double
}

struct TrendTimeAxis: Equatable {
    private(set) var selection: ClosedRange<Date>?

    init(selection: ClosedRange<Date>? = nil) {
        self.selection = selection
    }

    static func bufferedRange(for visible: DateInterval) -> DateInterval {
        let block = min(6 * 3600, 300 * pow(2, floor(log2(max(1, visible.duration / 600)))))
        let lower = floor(visible.start.timeIntervalSince1970 / block) * block - block
        let upper = ceil(visible.end.timeIntervalSince1970 / block) * block + block
        return HistoryCalendar.coveringMinutes(DateInterval(
            start: max(.distantPast, Date(timeIntervalSince1970: lower)),
            end: min(.distantFuture, Date(timeIntervalSince1970: upper))
        ))
    }

    static func uncoveredRanges(in target: DateInterval, retaining retained: DateInterval?) -> [DateInterval] {
        guard let retained, let overlap = target.intersection(with: retained), overlap.duration > 0 else { return [target] }
        return [(target.start, overlap.start), (overlap.end, target.end)].compactMap { start, end in
            start < end ? DateInterval(start: start, end: end) : nil
        }
    }

    static func availableRange(in range: DateInterval, firstSample: Date?, minimumSpan: TimeInterval) -> DateInterval {
        guard let firstSample else { return range }
        let start = max(range.start, min(firstSample, range.end.addingTimeInterval(-minimumSpan)))
        return DateInterval(start: start, end: range.end)
    }

    func visibleRange(in bounds: ClosedRange<Date>) -> ClosedRange<Date> {
        guard let selection else { return bounds }
        return clamped(start: selection.lowerBound, span: selection.upperBound.timeIntervalSince(selection.lowerBound),
                       in: bounds)
    }

    mutating func zoom(by factor: Double, anchor: Double, in bounds: ClosedRange<Date>, minimumSpan: TimeInterval) {
        guard factor.isFinite, factor > 0, anchor.isFinite else { return }
        let current = visibleRange(in: bounds)
        let span = current.upperBound.timeIntervalSince(current.lowerBound)
        let limit = bounds.upperBound.timeIntervalSince(bounds.lowerBound)
        let zoomedSpan = min(max(span / factor, minimumSpan), limit)
        if zoomedSpan == limit {
            reset()
        } else {
            let fraction = min(max(anchor, 0), 1)
            let start = current.lowerBound.addingTimeInterval((span - zoomedSpan) * fraction)
            selection = clamped(start: start, span: zoomedSpan, in: bounds)
        }
    }

    mutating func pan(by fraction: Double, in bounds: ClosedRange<Date>) {
        guard selection != nil, fraction.isFinite else { return }
        let current = visibleRange(in: bounds)
        let span = current.upperBound.timeIntervalSince(current.lowerBound)
        selection = clamped(start: current.lowerBound.addingTimeInterval(span * fraction), span: span, in: bounds)
    }

    mutating func reset() {
        selection = nil
    }

    private func clamped(start: Date, span: TimeInterval, in bounds: ClosedRange<Date>) -> ClosedRange<Date> {
        if span >= bounds.upperBound.timeIntervalSince(bounds.lowerBound) { return bounds }
        let lower = min(max(start, bounds.lowerBound), bounds.upperBound.addingTimeInterval(-span))
        return lower...min(lower.addingTimeInterval(span), bounds.upperBound)
    }
}

struct Hardware: Equatable, Sendable {
    var cpu: Int?
    var memoryUsed: UInt64?
    var memoryTotal: UInt64 = ProcessInfo.processInfo.physicalMemory
    var memoryPressure: MemoryPressure?
    var swapUsed: UInt64?
    var gpu: Int?
    var battery: Battery?

    var memoryPercent: Int? {
        memoryUsed.map { Int((Double($0) / Double(memoryTotal) * 100).rounded()) }
    }
}

enum TrafficSource: String, CaseIterable, Identifiable, Sendable {
    case interfaces, processes, mihomo, applications

    static let collectors: [Self] = [.interfaces, .processes, .mihomo]

    var id: Self { self }

    var title: String {
        switch self {
        case .interfaces: L10n.text("物理网卡")
        case .processes: L10n.text("系统进程")
        case .mihomo: L10n.text("Mihomo 连接")
        case .applications: L10n.text("应用流量估算")
        }
    }

    var interval: TimeInterval {
        self == .interfaces ? 1 : 2
    }
}

struct Application: Equatable, Hashable, Sendable, Encodable {
    private static let bundlePrefix = "bundle:"

    var id: String
    var name: String

    static let all = Self(id: "", name: "合计")
    static let unknown = Self(id: "unknown", name: "未知应用")
    static let unattributed = Self(id: "unattributed", name: "未归因流量")
    static let unattributedProxy = Self(id: "proxy-unattributed", name: "未归因代理流量")
    static let unexplainedLink = Self(id: "link-unexplained", name: "未解释网卡流量")

    var isMihomoForwarder: Bool {
        bundleIdentifier == nil && ["mihomo", "verge-mihomo", "clash-meta"].contains(name.lowercased())
    }

    var hasKnownIdentity: Bool {
        id != Self.unknown.id && id != Self.unattributed.id && id != Self.unattributedProxy.id
            && id != Self.unexplainedLink.id && id != Self.all.id
    }

    static func bundled(_ identifier: String, name: String) -> Self {
        Self(id: bundlePrefix + identifier, name: name)
    }

    var bundleIdentifier: String? {
        guard id.hasPrefix(Self.bundlePrefix), id.count > Self.bundlePrefix.count else { return nil }
        return String(id.dropFirst(Self.bundlePrefix.count))
    }
}

struct TrafficRow: Equatable, Identifiable, Sendable, Encodable {
    var app: Application
    var bytes: Bytes
    var destinations: [DestinationTraffic] = []
    // nil denotes legacy samples without interface classification.
    var direct: TrafficBreakdown? = nil
    // Collector evidence is a subset of the executor's bytes, never a second source of traffic.
    var initiators: [Application: TrafficBreakdown] = [:]
    var executors: [TrafficRow]? = nil
    var id: String { app.id }

    private enum CodingKeys: String, CodingKey {
        case app, bytes, destinations, executors
    }

    var traffic: TrafficBreakdown {
        .init(bytes: bytes, targets: Dictionary(destinations.map { ($0.endpoint, $0.bytes) }, uniquingKeysWith: +))
    }

    func subtracting(_ portions: [Application: TrafficBreakdown]) -> Self? {
        var remaining = bytes
        var targets = traffic.targets
        for (owner, portion) in portions {
            guard owner.hasKnownIdentity, owner.id != id, let rest = remaining.difference(from: portion.bytes)
            else { return nil }
            remaining = rest
            for (endpoint, amount) in portion.targets {
                guard let value = targets[endpoint] else { continue }
                targets[endpoint] = value.residual(after: amount)
            }
        }
        return Self(app: app, bytes: remaining, destinations: targets.compactMap {
            $0.value == Bytes() ? nil : DestinationTraffic(endpoint: $0.key, bytes: $0.value)
        })
    }

    var executionBreakdown: [Self] {
        guard let executors, !executors.isEmpty else { return [] }
        var portions: [Application: TrafficBreakdown] = [:]
        for child in executors {
            portions[child.app, default: .init()].add(child.traffic)
        }
        guard let own = subtracting(portions) else { return [] }
        return (own.bytes == Bytes() ? [] : [own]) + executors.sorted {
            $0.bytes.total == $1.bytes.total ? $0.id < $1.id : $0.bytes.total > $1.bytes.total
        }
    }

    func destinationBreakdown(_ details: [DestinationTraffic]) -> (known: [DestinationTraffic], unattributed: Bytes) {
        guard let remaining = details.reduce(Optional(bytes), { $0?.difference(from: $1.bytes) }) else {
            return ([], bytes)
        }
        return (details, remaining)
    }
}

enum ApplicationTraffic {
    // Only the verified physical-socket subset of classified native samples is external traffic evidence.
    // Legacy samples and same-app proxy overlap retain the conservative maximum rule.
    static func merge(native: [TrafficRow], proxy: [TrafficRow]?, physical: Bytes? = nil) -> [TrafficRow] {
        let native = native.map { row in
            guard let direct = row.direct else { return row }
            let bytes = Bytes(down: min(direct.bytes.down, row.bytes.down),
                              up: min(direct.bytes.up, row.bytes.up))
            return TrafficRow(app: row.app, bytes: bytes, destinations: direct.destinations, initiators: row.initiators)
        }.filter { $0.bytes != Bytes() }
        var rows: [String: TrafficRow] = [:]
        if let proxy {
            let direct = native.filter { !$0.app.isMihomoForwarder }
            for row in direct where row.app.hasKnownIdentity {
                rows[row.id] = row
            }
            for row in proxy where row.bytes != Bytes() && row.app.hasKnownIdentity && !row.app.isMihomoForwarder {
                if let existing = rows[row.id] {
                    var merged = TrafficRow(app: existing.app, bytes: maximum(existing.bytes, row.bytes),
                                            destinations: row.destinations, initiators: row.initiators)
                    if row.bytes.down == 0 || row.bytes.up == 0 {
                        // Proxy evidence supersedes native evidence only in directions it observed.
                        var traffic = row.traffic
                        traffic.add(existing.traffic.excludingDirections(in: row.bytes))
                        merged.destinations = traffic.destinations
                        for (owner, portion) in existing.initiators {
                            let independent = portion.excludingDirections(in: row.bytes)
                            if independent.bytes != Bytes() {
                                merged.initiators[owner, default: .init()].add(independent)
                            }
                        }
                    }
                    rows[row.id] = merged
                } else {
                    rows[row.id] = row
                }
            }
            let known = rows.values.reduce(Bytes()) { $0 + $1.bytes }
            let proxyTotal = proxy.reduce(Bytes()) { $0 + $1.bytes }
            // Unidentified native bytes may contain proxy forwarding in both directions.
            // Only the proxy's global counter can establish an additional residual here.
            let estimate = maximum(known, proxyTotal)
            if let remaining = estimate.difference(from: known), remaining != Bytes() {
                rows[Application.unattributed.id] = .init(app: .unattributed, bytes: remaining)
            }
        } else {
            for row in native {
                if row.app.isMihomoForwarder {
                    let app = Application.unattributedProxy
                    let total = (rows[app.id]?.bytes ?? Bytes()) + row.bytes
                    rows[app.id] = .init(app: app, bytes: total)
                } else {
                    rows[row.id] = row
                }
            }
        }
        if let physical {
            let accounted = rows.values.reduce(Bytes()) { $0 + $1.bytes }
            let unexplained = physical.residual(after: accounted)
            if unexplained != Bytes() {
                let app = Application.unexplainedLink
                rows[app.id] = .init(app: app, bytes: unexplained)
            }
        }
        // Resolve overlap by executor first, including when only one collector saw the parent.
        var delegated: [TrafficRow] = []
        for row in rows.values where !row.initiators.isEmpty {
            guard let remainder = row.subtracting(row.initiators) else { continue }
            rows[row.id] = remainder.bytes == Bytes() ? nil : remainder
            delegated.append(row)
        }
        for row in delegated {
            for (initiator, traffic) in row.initiators {
                var owner = rows[initiator.id] ?? TrafficRow(app: initiator, bytes: Bytes())
                var combined = owner.traffic
                combined.add(traffic)
                owner.bytes = combined.bytes
                owner.destinations = combined.destinations
                if owner.executors == nil { owner.executors = [] }
                owner.executors?.append(.init(app: row.app, bytes: traffic.bytes, destinations: traffic.destinations))
                rows[initiator.id] = owner
            }
        }
        return Array(rows.values)
    }

    private static func maximum(_ lhs: Bytes, _ rhs: Bytes) -> Bytes {
        .init(down: max(lhs.down, rhs.down), up: max(lhs.up, rhs.up))
    }
}

struct TrafficTargetGroup: Identifiable {
    let endpoint: String?
    let rows: [TrafficRow]
    var id: String { endpoint.map { "target:" + $0 } ?? "unattributed" }
    var bytes: Bytes { rows.reduce(Bytes()) { $0 + $1.bytes } }

    static func ranked(_ rows: [TrafficRow], targets: [String: [DestinationTraffic]]) -> [Self] {
        var groups: [String?: [TrafficRow]] = [:]
        for row in rows {
            let breakdown = row.destinationBreakdown(targets[row.id] ?? [])
            for target in breakdown.known {
                groups[target.endpoint, default: []].append(.init(app: row.app, bytes: target.bytes))
            }
            if breakdown.unattributed != Bytes() {
                groups[nil, default: []].append(.init(app: row.app, bytes: breakdown.unattributed))
            }
        }
        return groups.map { Self(endpoint: $0.key, rows: $0.value.sorted { $0.bytes.total > $1.bytes.total }) }
            .sorted { $0.bytes.total == $1.bytes.total ? $0.id < $1.id : $0.bytes.total > $1.bytes.total }
    }
}

struct DestinationTraffic: Equatable, Identifiable, Sendable, Encodable {
    let endpoint: String
    var bytes: Bytes
    var id: String { endpoint }
}

struct ConnectionCounter: Sendable {
    var endpoint: String?
    var bytes: Bytes
    var interface: String? = nil
}

struct TrafficBreakdown: Equatable, Sendable {
    var bytes = Bytes()
    var targets: [String: Bytes] = [:]

    var destinations: [DestinationTraffic] {
        targets.map { .init(endpoint: $0.key, bytes: $0.value) }
    }

    func rate(over seconds: TimeInterval) -> Self {
        Self(bytes: bytes.rate(over: seconds), targets: targets.mapValues { $0.rate(over: seconds) })
    }

    func excludingDirections(in proxy: Bytes) -> Self {
        func keep(_ bytes: Bytes) -> Bytes {
            .init(down: proxy.down == 0 ? bytes.down : 0, up: proxy.up == 0 ? bytes.up : 0)
        }
        return .init(bytes: keep(bytes), targets: targets.mapValues(keep).filter { $0.value != Bytes() })
    }

    mutating func add(_ other: Self) {
        bytes = bytes + other.bytes
        for (endpoint, amount) in other.targets {
            targets[endpoint, default: Bytes()] = targets[endpoint, default: Bytes()] + amount
        }
    }

    static func measure(_ connections: [ConnectionCounter], physical: Set<String>, budget: Bytes) -> Self {
        let total = connections.reduce(Bytes()) { $0 + $1.bytes }
        var result = Self()
        for connection in connections where connection.interface.map(physical.contains) == true {
            let bytes = Bytes(down: total.down <= budget.down ? connection.bytes.down : 0,
                              up: total.up <= budget.up ? connection.bytes.up : 0)
            result.bytes = result.bytes + bytes
            if let endpoint = connection.endpoint, bytes != Bytes() {
                result.targets[endpoint, default: Bytes()] = result.targets[endpoint, default: Bytes()] + bytes
            }
        }
        return result
    }
}

struct Counter: Sendable {
    var app: Application
    var bytes: Bytes
    var start: Date?
    var connections: [String: ConnectionCounter]? = nil
    var target: String? = nil
    var initiator: Application? = nil

    func stableInitiator(previous: Counter?) -> Application? {
        guard let initiator, start != nil, app.hasKnownIdentity else { return nil }
        if let previous, previous.start == start, previous.initiator != initiator { return nil }
        return initiator
    }
}

struct CounterSnapshot: Sendable {
    var wallTime: Date
    var uptime: TimeInterval
    var counters: [String: Counter]
    var proxyTotals: Bytes?
    var physicalInterfaces: Set<String>?

    init(counters: [String: Counter], proxyTotals: Bytes? = nil,
         wallTime: Date = .now, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
         physicalInterfaces: Set<String>? = nil) {
        self.counters = counters
        self.proxyTotals = proxyTotals
        self.wallTime = wallTime
        self.uptime = uptime
        self.physicalInterfaces = physicalInterfaces
    }
}

struct TrafficInterval: Sendable {
    var start: Date
    var end: Date
    var elapsed: TimeInterval
    var rows: [TrafficRow]
}

struct CounterTracker {
    var source: TrafficSource
    private var previous: CounterSnapshot?

    init(source: TrafficSource) {
        self.source = source
    }

    mutating func reset() {
        previous = nil
    }

    mutating func accept(_ current: CounterSnapshot) -> TrafficInterval? {
        let earlier = previous
        previous = current
        guard let earlier else { return nil }
        let elapsed = current.uptime - earlier.uptime
        let wallElapsed = current.wallTime.timeIntervalSince(earlier.wallTime)
        guard elapsed > 0, elapsed <= source.interval * 3,
              wallElapsed > 0, abs(elapsed - wallElapsed) < 1 else { return nil }

        var proxyDelta: Bytes?
        if source == .mihomo {
            guard let old = earlier.proxyTotals, let new = current.proxyTotals,
                  let delta = new.difference(from: old) else { return nil }
            proxyDelta = delta
        }

        var amounts: [String: TrafficRow] = [:]
        var destinations: [String: [String: Bytes]] = [:]
        var remaining = proxyDelta
        var hasBaseline = current.counters.isEmpty && earlier.counters.isEmpty
        for (id, counter) in current.counters {
            let delta: Bytes
            var app = counter.app
            if let old = earlier.counters[id], old.start == counter.start {
                if source == .processes {
                    guard counter.start != nil else { continue }
                    guard let connections = counter.connections, let previous = old.connections else { continue }
                    // A fresh nettop snapshot excludes closed sockets, so the process total can decrease.
                    delta = connections.reduce(Bytes()) { total, entry in
                        let change = previous[entry.key].map { entry.value.bytes.difference(from: $0.bytes) ?? Bytes() }
                            ?? entry.value.bytes
                        return total + change
                    }
                } else {
                    guard let value = counter.bytes.difference(from: old.bytes) else { continue }
                    delta = value
                }
                if old.app.id != app.id { app = .unknown }
            } else if let start = counter.start, start >= earlier.wallTime, start <= current.wallTime {
                delta = counter.bytes
            } else {
                continue
            }
            hasBaseline = true
            guard delta != Bytes() else { continue }
            if let budget = remaining {
                guard let rest = budget.difference(from: delta) else {
                    // Mihomo reads global and connection counters separately, so their deltas can disagree.
                    amounts.removeAll()
                    destinations.removeAll()
                    remaining = proxyDelta
                    break
                }
                remaining = rest
            }
            var row = amounts[app.id] ?? TrafficRow(app: app, bytes: Bytes())
            row.bytes = row.bytes + delta
            if source == .processes, let physical = current.physicalInterfaces {
                var direct = row.direct ?? TrafficBreakdown()
                if app.hasKnownIdentity, app.id == counter.app.id {
                    let old = earlier.counters[id]
                    let newProcess = old?.start != counter.start
                    let connections = (counter.connections ?? [:]).compactMap { id, connection -> ConnectionCounter? in
                        if newProcess { return connection }
                        guard let previous = old?.connections?[id], previous.endpoint == connection.endpoint,
                              let bytes = connection.bytes.difference(from: previous.bytes) else { return nil }
                        return .init(endpoint: connection.endpoint, bytes: bytes,
                                     interface: previous.interface == connection.interface ? connection.interface : nil)
                    }
                    let measured = TrafficBreakdown.measure(connections, physical: physical, budget: delta)
                    direct.add(measured)
                    if let initiator = counter.stableInitiator(previous: old), measured.bytes != Bytes() {
                        row.initiators[initiator, default: TrafficBreakdown()].add(measured)
                    }
                }
                row.direct = direct
            }
            if source == .processes, app.id == counter.app.id {
                for (endpoint, bytes) in Self.destinationDeltas(
                    counter, previous: earlier.counters[id], budget: delta, since: earlier.wallTime
                ) {
                    let existing = destinations[app.id]?[endpoint] ?? Bytes()
                    destinations[app.id, default: [:]][endpoint] = existing + bytes
                }
            } else if source == .mihomo, app.id == counter.app.id {
                let old = earlier.counters[id]
                var traffic = TrafficBreakdown(bytes: delta)
                if let target = counter.target, old?.start != counter.start || old?.target == target {
                    destinations[app.id, default: [:]][target, default: Bytes()] =
                        destinations[app.id, default: [:]][target, default: Bytes()] + delta
                    traffic.targets[target] = delta
                }
                if let initiator = counter.stableInitiator(previous: old) {
                    row.initiators[initiator, default: TrafficBreakdown()].add(traffic)
                }
            }
            amounts[app.id] = row
        }
        if let remaining, remaining != Bytes() {
            let app = Application.unattributed
            amounts[app.id] = TrafficRow(app: app, bytes: remaining)
        }
        guard hasBaseline || proxyDelta != nil else { return nil }
        for (id, details) in destinations {
            amounts[id]?.destinations = details.map { DestinationTraffic(endpoint: $0.key, bytes: $0.value) }
        }
        return TrafficInterval(start: earlier.wallTime, end: current.wallTime, elapsed: elapsed,
                               rows: Array(amounts.values))
    }

    private static func destinationDeltas(_ counter: Counter, previous: Counter?, budget: Bytes,
                                          since: Date) -> [String: Bytes] {
        guard let connections = counter.connections, let start = counter.start else { return [:] }
        let newProcess = previous?.start != start
        if newProcess {
            guard start >= since else { return [:] }
        } else {
            guard previous?.app.id == counter.app.id, previous?.connections != nil else { return [:] }
        }

        var remaining = budget
        var details: [String: Bytes] = [:]
        for (id, connection) in connections {
            guard let endpoint = connection.endpoint else { continue }
            let delta: Bytes
            if newProcess {
                delta = connection.bytes
            } else {
                // shortcut: first sightings lack socket creation times; attribute them only with flow events.
                guard let old = previous?.connections?[id], old.endpoint == connection.endpoint,
                      let change = connection.bytes.difference(from: old.bytes) else { continue }
                delta = change
            }
            guard delta != Bytes() else { continue }
            guard let rest = remaining.difference(from: delta) else { return [:] }
            remaining = rest
            details[endpoint, default: Bytes()] = details[endpoint, default: Bytes()] + delta
        }
        return details
    }
}

struct HistoryPeriod: Equatable, Sendable {
    var range: DateInterval
}

struct TrafficHistory: Sendable {
    var rows: [TrafficRow] = []
    var missing: [DateInterval] = []
    var observedSeconds: TimeInterval = 0
    var reconciliation: TrafficReconciliation?

    var total: Bytes { rows.reduce(Bytes()) { $0 + $1.bytes } }
    var recordedTotal: Bytes? { observedSeconds > 0 || !rows.isEmpty ? total : nil }
}

struct TrafficReconciliation: Sendable, Encodable {
    var comparedMinutes = 0
    var physical = Bytes()
    var unexplained = Bytes()
    var excess = Bytes()

    mutating func include(physical: Bytes, accounted: Bytes) {
        comparedMinutes += 1
        self.physical = self.physical + physical
        unexplained = unexplained + physical.residual(after: accounted)
        excess = excess + accounted.residual(after: physical)
    }
}

enum DisplayMetric: String, CaseIterable, Identifiable {
    case download, upload, cpu, memory, battery, ai

    var id: Self { self }

    var title: String {
        switch self {
        case .download: L10n.text("下载网速")
        case .upload: L10n.text("上传网速")
        case .cpu: "CPU"
        case .memory: L10n.text("内存")
        case .battery: L10n.text("电池")
        case .ai: L10n.text("AI 额度")
        }
    }

    var symbol: String {
        switch self {
        case .download: "arrow.down"
        case .upload: "arrow.up"
        case .cpu: "cpu"
        case .memory: "memorychip"
        case .battery: "battery.75percent"
        case .ai: "gauge.with.dots.needle.67percent"
        }
    }

    var isNetwork: Bool { self == .download || self == .upload }

    static func restoredOrder(_ saved: [String]) -> [Self] {
        var seen: Set<Self> = []
        return (saved.compactMap(Self.init(rawValue:)) + allCases).filter { seen.insert($0).inserted }
    }

    static func reordered(_ order: [Self], moving metric: Self, to destination: Int) -> [Self] {
        guard order.indices.contains(destination), let source = order.firstIndex(of: metric),
              source != destination else { return order }
        var result = order
        result.remove(at: source)
        result.insert(metric, at: destination)
        return result
    }
}

struct MetricOrder<Metric: Equatable> {
    private(set) var metric: Metric
    private(set) var descending = true

    init(_ metric: Metric) {
        self.metric = metric
    }

    mutating func select(_ metric: Metric) {
        if self.metric == metric {
            descending.toggle()
        } else {
            self.metric = metric
            descending = true
        }
    }

    func sorted<Row, Value: Comparable>(_ rows: [Row], app: (Row) -> Application,
                                       value: (Row, Metric) -> Value?) -> [Row] {
        rows.sorted { lhs, rhs in
            switch (value(lhs, metric), value(rhs, metric)) {
            case let (left?, right?) where left != right:
                return descending ? left > right : left < right
            case (_?, nil): return true
            case (nil, _?): return false
            default:
                let left = app(lhs)
                let right = app(rhs)
                let order = left.displayName.localizedStandardCompare(right.displayName)
                return order == .orderedSame ? left.id < right.id : order == .orderedAscending
            }
        }
    }
}

enum AppLanguage: String, CaseIterable, Sendable {
    case system, english = "en", simplifiedChinese = "zh-Hans", traditionalChinese = "zh-Hant"
    case japanese = "ja", spanish = "es"

    var title: String {
        switch self {
        case .system: L10n.text("跟随系统")
        case .english: "English"
        case .simplifiedChinese: "简体中文"
        case .traditionalChinese: "繁體中文"
        case .japanese: "日本語"
        case .spanish: "Español"
        }
    }

    var locale: Locale {
        if self == .system {
            return Bundle.main.preferredLocalizations.first.map(Locale.init(identifier:)) ?? .current
        }
        return Locale(identifier: rawValue)
    }
}

@Observable final class L10n: Sendable {
    static let shared = L10n()
    // Background readers and SwiftUI use the same language without changing AppleLanguages.
    private let choice = Mutex(AppLanguage.system)

    var language: AppLanguage {
        get {
            access(keyPath: \.language)
            return choice.withLock { $0 }
        }
        set {
            withMutation(keyPath: \.language) { choice.withLock { $0 = newValue } }
        }
    }

    static func text(_ key: String) -> String {
        let language = shared.language
        guard language != .system else { return NSLocalizedString(key, comment: "") }
        return Bundle.main.localizedString(forKey: key, value: nil, table: nil, localizations: [language.locale.language])
    }

    static var locale: Locale { shared.language.locale }
}

extension Application {
    var displayName: String {
        switch id {
        case Self.unknown.id: L10n.text(Self.unknown.name)
        case Self.unattributed.id: L10n.text(Self.unattributed.name)
        case Self.unattributedProxy.id: L10n.text(Self.unattributedProxy.name)
        case Self.unexplainedLink.id: L10n.text(Self.unexplainedLink.name)
        default: name
        }
    }
}
