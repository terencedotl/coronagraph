import QuartzCore
import SwiftUI

enum QuotaEffectTrigger: String {
    case off, replenished, exhausted
}

/// Only compare observations from this awake session, never restored display snapshots.
struct QuotaResetTracker {
    private struct Key: Hashable {
        let provider: AIProvider
        let bucket: String
        let window: String
        let minutes: Int?
    }

    private struct Reading {
        let observed: Date
        let reset: Date
        let remaining: Double
    }

    private var readings: [Key: Reading] = [:]

    mutating func forget(_ provider: AIProvider) {
        readings = readings.filter { $0.key.provider != provider }
    }

    mutating func accept(_ report: AIAgentDiscovery.Report?, selection: AIMenuBarConfiguration,
                         trigger: QuotaEffectTrigger, now: Date) -> Bool {
        var next: [Key: Reading] = [:]
        var play = false
        for group in report?.subscriptionQuotaGroups ?? [] {
            if group.state.isTemporaryFailure {
                for (key, reading) in readings where key.provider == group.provider { next[key] = reading }
                continue
            }
            guard group.state == .ready || group.state == .lastKnown else { continue }
            for bucket in group.buckets where !bucket.hasError {
                guard let observed = bucket.observed, observed <= now else { continue }
                for window in bucket.windows {
                    let key = Key(provider: group.provider, bucket: bucket.id, window: window.id, minutes: window.minutes)
                    let previous = readings[key]
                    guard let reset = window.resets, reset > now,
                          let remaining = window.remaining, (0...100).contains(remaining),
                          previous.map({ $0.observed < observed }) ?? true else {
                        // A provider can repeat the expired window before reporting the new one.
                        next[key] = previous
                        continue
                    }
                    next[key] = Reading(observed: observed, reset: reset, remaining: remaining)
                    guard let previous, previous.reset <= observed, remaining > previous.remaining,
                          trigger != .off, trigger != .exhausted || previous.remaining == 0,
                          selection.includes(bucket), selection.window.matches(window) else { continue }
                    play = true
                }
            }
        }
        readings = next
        return play
    }
}

final class PassivePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class QuotaEffectPresenter {
    private(set) var panel: NSPanel?
    private var dismissal: Task<Void, Never>?

    func show(_ effect: QuotaEffect?) {
        dismissal?.cancel()
        dismissal = nil
        panel?.orderOut(nil)
        panel = nil
        guard let effect, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }

        let overlay = Self.makePanel(effect, frame: screen.frame)
        panel = overlay
        overlay.orderFrontRegardless()
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(QuotaEffectFrame.duration)) } catch { return }
            self?.show(nil)
        }
    }

    static func makePanel(_ effect: QuotaEffect, frame: NSRect) -> NSPanel {
        let overlay = PassivePanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: false)
        overlay.backgroundColor = .clear
        overlay.isOpaque = false
        overlay.hasShadow = false
        overlay.ignoresMouseEvents = true
        overlay.hidesOnDeactivate = false
        overlay.isExcludedFromWindowsMenu = true
        overlay.animationBehavior = .none
        overlay.level = .statusBar
        overlay.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        overlay.setAccessibilityElement(false)
        let start = CACurrentMediaTime()
        let content = NSHostingView(rootView: TimelineView(.animation(minimumInterval: 1.0 / 60)) { _ in
            QuotaEffectFrame(effect: effect, elapsed: CACurrentMediaTime() - start)
        }.ignoresSafeArea().accessibilityHidden(true))
        content.sizingOptions = []
        overlay.contentView = content
        return overlay
    }
}
