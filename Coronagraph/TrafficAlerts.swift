import Foundation
import UserNotifications

enum TrafficAlertThreshold: Int, CaseIterable {
    case mb50 = 50
    case mb100 = 100
    case mb250 = 250
    case mb500 = 500
    case mb1000 = 1000

    static let standard = Self.mb100
    var bytes: UInt64 { UInt64(rawValue) * 1_000_000 }
    var title: String { MetricText.size(bytes) }
}

struct TrafficBurst: Equatable {
    let app: Application
    let bytes: Bytes
}

struct TrafficBurstTracker {
    static let window: TimeInterval = 60
    static let cooldown: TimeInterval = 5 * 60
    private static let sampleLimit = 60
    private static let rowLimit = 16_384

    private struct Sample {
        let start: Date
        let rows: [TrafficBurst]
    }

    private var samples: [Sample] = []
    private var lastEnd: Date?
    private var notifiedAt: [String: TimeInterval] = [:]

    mutating func interrupt() {
        samples.removeAll()
        lastEnd = nil
    }

    mutating func accept(_ interval: TrafficInterval, threshold: UInt64, uptime: TimeInterval) -> [TrafficBurst] {
        guard threshold > 0, interval.elapsed > 0, interval.end > interval.start,
              interval.end.timeIntervalSince(interval.start) <= Self.window else {
            interrupt()
            return []
        }
        if let lastEnd {
            if interval.end <= lastEnd { return [] }
            if interval.start < lastEnd {
                interrupt()
                self.lastEnd = interval.end
                return []
            }
            if interval.start != lastEnd { interrupt() }
        }
        lastEnd = interval.end
        let cutoff = interval.end.addingTimeInterval(-Self.window)
        // Only count measured intervals fully inside the window; do not estimate boundary bytes.
        samples.removeAll { $0.start < cutoff }
        let rows = interval.rows.compactMap { row -> TrafficBurst? in
            guard !row.app.id.isEmpty, row.app.id != Application.unknown.id,
                  row.app.id != Application.unattributed.id, row.bytes.total > 0 else { return nil }
            return TrafficBurst(app: row.app, bytes: row.bytes)
        }
        if !rows.isEmpty {
            let retained = rows.count <= Self.rowLimit ? rows :
                Array(rows.sorted { $0.bytes.total > $1.bytes.total }.prefix(Self.rowLimit))
            samples.append(Sample(start: interval.start, rows: retained))
        }
        // Keep the in-memory window bounded even when process counts or sample frequency spike.
        while samples.count > Self.sampleLimit || samples.reduce(0, { $0 + $1.rows.count }) > Self.rowLimit {
            samples.removeFirst()
        }

        notifiedAt = notifiedAt.filter { uptime >= $0.value && uptime - $0.value < Self.cooldown }
        var totals: [String: TrafficBurst] = [:]
        for sample in samples {
            for row in sample.rows {
                totals[row.app.id] = TrafficBurst(app: row.app,
                    bytes: (totals[row.app.id]?.bytes ?? Bytes()) + row.bytes)
            }
        }
        let alerts = totals.values.filter { $0.bytes.total >= threshold && notifiedAt[$0.app.id] == nil }
            .sorted {
                $0.bytes.total == $1.bytes.total ? $0.app.id < $1.app.id : $0.bytes.total > $1.bytes.total
            }
        for alert in alerts { notifiedAt[alert.app.id] = uptime }
        return alerts
    }
}

@Observable @MainActor
final class TrafficAlerts {
    enum Authorization: Equatable {
        case checking, notDetermined, denied, allowed, quiet, unavailable

        var canDeliver: Bool { self == .allowed || self == .quiet }

        var message: String {
            switch self {
            case .checking: L10n.text("正在检查通知权限")
            case .notDetermined: L10n.text("尚未授权通知")
            case .denied: L10n.text("通知被系统关闭，请在系统设置的通知中允许 Coronagraph。")
            case .allowed: L10n.text("通知已授权")
            case .quiet: L10n.text("通知已授权，但系统横幅已关闭。")
            case .unavailable: L10n.text("暂时无法发送通知，请检查系统通知设置。")
            }
        }
    }

    private static let enabledKey = "trafficAlertsEnabled"
    private static let thresholdKey = "trafficAlertThresholdMB"
    private static let permissionRefreshInterval: TimeInterval = 60
    private let defaults: UserDefaults
    var enabled: Bool {
        didSet {
            guard oldValue != enabled else { return }
            defaults.set(enabled, forKey: Self.enabledKey)
            tracker = TrafficBurstTracker()
            permissionTask?.cancel()
            permissionTask = nil
            authorization = .checking
            if enabled { refreshAuthorization(requestIfNeeded: true) }
        }
    }
    var threshold: TrafficAlertThreshold {
        didSet {
            defaults.set(threshold.rawValue, forKey: Self.thresholdKey)
            if oldValue != threshold { tracker.interrupt() }
        }
    }
    private(set) var authorization: Authorization = .checking
    @ObservationIgnored private var tracker = TrafficBurstTracker()
    @ObservationIgnored private var permissionTask: Task<Void, Never>?
    @ObservationIgnored private var lastPermissionCheck: TimeInterval = -.infinity

    init(defaults: UserDefaults) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: Self.enabledKey)
        threshold = TrafficAlertThreshold(rawValue: defaults.integer(forKey: Self.thresholdKey)) ?? .standard
    }

    isolated deinit { permissionTask?.cancel() }

    func interrupt() { tracker.interrupt() }

    func refreshAuthorization(requestIfNeeded: Bool = false) {
        guard enabled else { return }
        if requestIfNeeded {
            permissionTask?.cancel()
            permissionTask = nil
        }
        guard permissionTask == nil else { return }
        lastPermissionCheck = ProcessInfo.processInfo.systemUptime
        permissionTask = Task { [weak self] in
            let center = UNUserNotificationCenter.current()
            var settings = await center.notificationSettings()
            if requestIfNeeded, settings.authorizationStatus == .notDetermined {
                do {
                    _ = try await center.requestAuthorization(options: [.alert, .sound])
                    settings = await center.notificationSettings()
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    self.authorization = .unavailable
                    self.permissionTask = nil
                    return
                }
            }
            guard !Task.isCancelled, let self, self.enabled else { return }
            switch settings.authorizationStatus {
            case .notDetermined: self.authorization = .notDetermined
            case .denied: self.authorization = .denied
            case .authorized, .provisional:
                self.authorization = settings.alertSetting == .enabled && settings.alertStyle != .none ? .allowed : .quiet
            @unknown default: self.authorization = .unavailable
            }
            if !self.authorization.canDeliver { self.tracker.interrupt() }
            self.permissionTask = nil
        }
    }

    func accept(_ interval: TrafficInterval) {
        guard enabled else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        if uptime - lastPermissionCheck >= Self.permissionRefreshInterval { refreshAuthorization() }
        guard authorization.canDeliver else { return }
        let alerts = tracker.accept(interval, threshold: threshold.bytes, uptime: uptime)
        guard !alerts.isEmpty else { return }
        let request = UNNotificationRequest(identifier: "traffic-alert-\(UUID().uuidString)",
                                            content: Self.content(for: alerts), trigger: nil)
        Task { [weak self] in
            guard self?.enabled == true, self?.authorization.canDeliver == true else { return }
            do {
                try await UNUserNotificationCenter.current().add(request)
            } catch {
                if let self, self.enabled { self.authorization = .unavailable }
            }
        }
    }

    static func content(for alerts: [TrafficBurst]) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = L10n.text("应用流量提醒")
        var lines = alerts.prefix(3).map { alert in
            String(format: L10n.text("%@：%@（下载 %@，上传 %@）"), alert.app.displayName,
                   MetricText.size(alert.bytes.total), MetricText.size(alert.bytes.down), MetricText.size(alert.bytes.up))
        }
        if alerts.count > 3 {
            lines.append(String(format: L10n.text("另有 %lld 个应用超过阈值"), Int64(alerts.count - 3)))
        }
        content.subtitle = L10n.text("最近 60 秒内的应用流量")
        content.body = lines.joined(separator: "\n")
        content.sound = .default
        return content
    }
}
