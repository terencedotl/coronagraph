import Foundation
#if PULSE_NATIVE_ACTIVITY
import ActivityKit
#endif

@Observable @MainActor
final class LiveActivity {
    private(set) var isRunning = false
    private(set) var notice: String?

    var isSupported: Bool {
        #if PULSE_NATIVE_ACTIVITY
        if #available(macOS 27.3, *) { return true }
        #endif
        return false
    }

    var availability: String? {
        #if PULSE_NATIVE_ACTIVITY
        if #available(macOS 27.3, *), !ActivityAuthorizationInfo().areActivitiesEnabled {
            return L10n.text("请在系统设置中允许 Coronagraph 显示实时活动。")
        }
        #endif
        return nil
    }

    #if PULSE_NATIVE_ACTIVITY
    private var updateTask: Task<Void, Never>?
    private var stopActivity: (@MainActor () async -> Void)?
    #endif

    func start(snapshot: @escaping @MainActor () -> ActivitySnapshot?) async {
        #if PULSE_NATIVE_ACTIVITY
        guard #available(macOS 27.3, *), availability == nil, !isRunning else { return }
        guard let reading = snapshot() else {
            notice = L10n.text("正在等待第一组完整样本。")
            return
        }

        do {
            let id = try Activity<MonitorActivityData>.request(
                attributes: MonitorActivityData(),
                content: ActivityContent(state: reading, staleDate: reading.sampledAt.addingTimeInterval(40)),
                pushType: nil
            ).id
            // Capture the ID so the update and stop closures do not share a non-Sendable activity.
            nonisolated func currentActivity() -> Activity<MonitorActivityData>? {
                Activity<MonitorActivityData>.activities.first { $0.id == id }
            }
            notice = nil
            isRunning = true
            stopActivity = {
                await currentActivity()?.end(nil, dismissalPolicy: .immediate)
            }
            updateTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(15)) } catch { break }
                    guard let activity = currentActivity(),
                          activity.activityState != .ended, activity.activityState != .dismissed else {
                        self?.isRunning = false
                        self?.stopActivity = nil
                        self?.notice = L10n.text("实时活动已结束。")
                        break
                    }
                    if let reading = snapshot() {
                        await activity.update(ActivityContent(
                            state: reading, staleDate: reading.sampledAt.addingTimeInterval(40)
                        ))
                    }
                }
            }
        } catch {
            notice = L10n.text("无法启动实时活动。请检查系统设置后重试。")
        }
        #endif
    }

    func stop() async {
        #if PULSE_NATIVE_ACTIVITY
        let task = updateTask
        task?.cancel()
        updateTask = nil
        let end = stopActivity
        stopActivity = nil
        isRunning = false
        await task?.value
        await end?()
        #endif
    }

    func clearPreviousSessions() async {
        #if PULSE_NATIVE_ACTIVITY
        guard #available(macOS 27.3, *) else { return }
        for activity in Activity<MonitorActivityData>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        #endif
    }
}
