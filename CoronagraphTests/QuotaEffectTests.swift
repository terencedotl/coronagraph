import SwiftUI
import XCTest

final class QuotaEffectTests: XCTestCase {
    private let reset = Date(timeIntervalSince1970: 1_700_000_000)

    private func report(_ observed: TimeInterval, _ remaining: Double?, end: TimeInterval,
                        state: AIAgentDiscovery.QuotaState = .ready, agent: AIAgentDiscovery.Agent = .codex,
                        ids: [String] = ["codex"], minutes: Int = 300) -> AIAgentDiscovery.Report {
        let timestamp = reset.addingTimeInterval(observed)
        let window = AIUsageSnapshot.Window(id: "primary", label: "Primary", minutes: minutes,
                                           remaining: remaining, resets: reset.addingTimeInterval(end))
        let buckets = ids.map {
            AIUsageSnapshot.Provider(id: $0, name: $0, provider: agent.quotaProbeProvider, observed: timestamp,
                                     windows: [window], cards: nil, cardExpiry: nil, hasError: false)
        }
        return .init(findings: [.init(agent: agent, presence: .installed, quota: state, session: .notSupported)],
                     snapshot: .init(providers: buckets), sessions: [], refreshedAt: timestamp)
    }

    func testResetNeedsAFreshObservationAndReplenishment() {
        var tracker = QuotaResetTracker()
        func accept(_ report: AIAgentDiscovery.Report, at time: TimeInterval) -> Bool {
            tracker.accept(report, selection: .init(), trigger: .replenished, now: reset.addingTimeInterval(time))
        }
        let initial = report(-90, 12, end: 0)
        XCTAssertFalse(accept(initial, at: -90))
        XCTAssertFalse(accept(report(-50, 20, end: 0), at: -50))
        XCTAssertFalse(accept(initial, at: 1))
        XCTAssertFalse(accept(report(2, 100, end: 0), at: 2))
        XCTAssertFalse(accept(report(3, nil, end: 600), at: 3))
        XCTAssertFalse(accept(report(4, 100, end: 600, state: .timedOut), at: 4))
        XCTAssertFalse(accept(report(11, 100, end: 600), at: 5))
        XCTAssertFalse(accept(report(7, 10, end: 600), at: 7))
        XCTAssertFalse(accept(report(8, 100, end: 600), at: 8))
        XCTAssertFalse(accept(report(500, 0, end: 600), at: 500))
        XCTAssertFalse(accept(report(601, 0, end: 600), at: 601))
        XCTAssertTrue(accept(report(602, 98, end: 1200), at: 602))
        XCTAssertFalse(accept(initial, at: 603))
        XCTAssertFalse(accept(report(602, 98, end: 1200), at: 604))
        XCTAssertFalse(accept(report(605, 100, end: 1200), at: 605))
    }

    func testScopeAndExhaustionAreCheckedPerBucketAndPeriod() {
        let matching = AIMenuBarConfiguration(provider: .antigravity, window: .fiveHour, bucketID: "antigravity:A")
        func plays(_ selection: AIMenuBarConfiguration, from remaining: Double = 0,
                   newIDs: [String] = ["antigravity:A"], minutes: Int = 300,
                   trigger: QuotaEffectTrigger = .exhausted) -> Bool {
            var tracker = QuotaResetTracker()
            let old = report(-30, remaining, end: 0, agent: .antigravity, ids: ["antigravity:A"])
            let new = report(0, 90, end: 600, agent: .antigravity, ids: newIDs, minutes: minutes)
            XCTAssertFalse(tracker.accept(old, selection: selection, trigger: trigger, now: old.refreshedAt))
            return tracker.accept(new, selection: selection, trigger: trigger, now: reset)
        }
        XCTAssertTrue(plays(matching))
        XCTAssertTrue(plays(.init(), from: 10, trigger: .replenished))
        XCTAssertFalse(plays(matching, from: 10))
        XCTAssertFalse(plays(matching, trigger: .off))
        XCTAssertFalse(plays(.init(provider: .openAI)))
        XCTAssertFalse(plays(.init(window: .weekly)))
        XCTAssertFalse(plays(.init(provider: .antigravity, bucketID: "antigravity:B")))
        XCTAssertFalse(plays(.init(), newIDs: ["antigravity:B"]))
        XCTAssertFalse(plays(.init(), minutes: 10_080))
    }

    func testLocalStatusAndFailedProbesCannotReplayOldQuotas() {
        var tracker = QuotaResetTracker()
        let first = report(-3, 0, end: 0, state: .lastKnown, agent: .claude, ids: ["claude-code"])
        let fresh = report(2, 97, end: 400, state: .lastKnown, agent: .claude, ids: ["claude-code"])
        XCTAssertFalse(tracker.accept(first, selection: .init(), trigger: .exhausted, now: first.refreshedAt))
        XCTAssertFalse(tracker.accept(first, selection: .init(), trigger: .exhausted, now: reset))
        XCTAssertTrue(tracker.accept(fresh, selection: .init(), trigger: .exhausted, now: fresh.refreshedAt))
        for state in [AIAgentDiscovery.QuotaState.timedOut, .unavailable, .signInRequired, .invalidKey] {
            var tracker = QuotaResetTracker()
            for reading in [report(-20, 0, end: 0), report(1, nil, end: 0, state: state, ids: [])] {
                XCTAssertFalse(tracker.accept(reading, selection: .init(), trigger: .replenished, now: reading.refreshedAt))
            }
            let next = report(5, 99, end: 500)
            XCTAssertEqual(tracker.accept(next, selection: .init(), trigger: .replenished, now: next.refreshedAt),
                           state.isTemporaryFailure)
        }
    }

    func testGoMonthlyResetAndCredentialReplacement() {
        func go(_ time: TimeInterval, _ percent: Double, _ end: TimeInterval) -> AIAgentDiscovery.Report {
            let observed = reset.addingTimeInterval(time)
            let window = AIUsageSnapshot.Window(id: "monthly", label: "monthly", minutes: nil,
                                               remaining: percent, resets: reset.addingTimeInterval(end))
            let bucket = AIUsageSnapshot.Provider(id: "go", name: "Go", provider: .openCodeGo, observed: observed,
                                                  windows: [window], cards: nil, cardExpiry: nil, hasError: false)
            return .init(findings: [], snapshot: .init(providers: []), sessions: [], refreshedAt: observed,
                         accounts: .init(openCodeGo: .success(bucket)))
        }
        let selection = AIMenuBarConfiguration(provider: .openCodeGo, window: .monthly)
        for replacedKey in [false, true] {
            var tracker = QuotaResetTracker()
            let first = go(-1, 0, 0)
            XCTAssertFalse(tracker.accept(first, selection: selection, trigger: .exhausted, now: first.refreshedAt))
            if replacedKey { tracker.forget(.openCodeGo) }
            XCTAssertEqual(tracker.accept(go(0, 100, 500), selection: selection, trigger: .exhausted, now: reset), !replacedKey)
        }
    }

    @MainActor func testMonitoringCoalescesAndClearsOnDisableAndSleep() throws {
        let suite = "QuotaEffects." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = try HistoryDatabase(path: ":memory:", dates: HistoryCalendar(timeZone: .gmt))
        let old = report(-10, 0, end: 0, ids: ["codex", "codex-extra"])
        let new = report(2, 100, end: 400, ids: ["codex", "codex-extra"])
        AIQuotaSnapshotCache.store(old, in: defaults)
        let monitor = Monitor(defaults: defaults, database: db)
        XCTAssertEqual(monitor.quotaEffectTrigger, .off)
        XCTAssertEqual(monitor.quotaEffect, .corona)
        var played: [QuotaEffect] = []
        monitor.showQuotaEffect = { if let effect = $0 { played.append(effect) } }
        monitor.quotaEffectTrigger = .replenished
        monitor.updateAIQuotaReport(new, now: new.refreshedAt)
        XCTAssertTrue(played.isEmpty)
        monitor.quotaEffect = .meteorShower
        monitor.suspend()
        monitor.updateAIQuotaReport(old, now: old.refreshedAt)
        monitor.updateAIQuotaReport(new, now: new.refreshedAt)
        monitor.updateAIQuotaReport(new, now: new.refreshedAt)
        XCTAssertEqual(played, [.meteorShower])
        let restored = Monitor(defaults: defaults, database: db)
        XCTAssertEqual(restored.quotaEffect, .meteorShower)
        XCTAssertEqual(restored.quotaEffectTrigger, .replenished)
        for sleep in [true, false] {
            monitor.suspend()
            monitor.updateAIQuotaReport(old, now: old.refreshedAt)
            if sleep {
                monitor.suspend()
            } else {
                monitor.automaticAIUsageEnabled = false
                monitor.automaticAIUsageEnabled = true
            }
            monitor.updateAIQuotaReport(new, now: new.refreshedAt)
        }
        XCTAssertEqual(played.count, 1)
        monitor.quotaEffectTrigger = .off
        monitor.quotaEffect = nil
        monitor.playQuotaEffect()
        XCTAssertEqual(played.count, 2)
        XCTAssertNil(Monitor(defaults: defaults, database: db).quotaEffect)
    }

    @MainActor func testOverlayIsTransparentAndPassive() {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 450)
        let panel = QuotaEffectPresenter.makePanel(.corona, frame: frame)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertFalse(panel.isOpaque)
        XCTAssertEqual(panel.backgroundColor.alphaComponent, 0)
        XCTAssertTrue(panel.collectionBehavior.contains([.fullScreenAuxiliary, .canJoinAllApplications, .ignoresCycle]))
        XCTAssertEqual(panel.contentView?.bounds.size, frame.size)
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor func testAllEffectsDrawDistinctTransientFrames() throws {
        func pixels(_ effect: QuotaEffect, at t: Double) throws -> Data {
            let renderer = ImageRenderer(content: QuotaEffectFrame(effect: effect, elapsed: t).frame(width: 480, height: 270))
            // Compare the same gradients in a fixed linear color space.
            renderer.colorMode = .linear
            let image = try XCTUnwrap(renderer.cgImage)
            let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                                  bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            context.clear(bounds)
            context.draw(image, in: bounds)
            let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            return Data(stride(from: 3, to: context.bytesPerRow * image.height, by: 4).map { bytes[$0] })
        }
        var unique = Set<Data>()
        for effect in QuotaEffect.allCases {
            let visible = try pixels(effect, at: 0.84)
            XCTAssertTrue(visible.contains(where: { $0 > 32 }), effect.rawValue)
            XCTAssertTrue(visible.contains(0), effect.rawValue)
            XCTAssertTrue(unique.insert(visible).inserted, effect.rawValue)
            XCTAssertFalse(try pixels(effect, at: 0.38) == visible, effect.rawValue)
            XCTAssertEqual(try pixels(effect, at: 0.84), visible, effect.rawValue)
            XCTAssertTrue(try pixels(effect, at: QuotaEffectFrame.duration).allSatisfy { $0 == 0 }, effect.rawValue)
        }
    }
}
