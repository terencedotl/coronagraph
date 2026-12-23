// swiftc -swift-version 6 Coronagraph/{AIUsageSnapshot,UsageSessions,CodexQuotaClient,AIAgentDiscovery,AIUsageAnalytics}.swift tools/tests/AIUsageAnalyticsFixture.swift -o /tmp/test-ai-analytics
import Foundation

@main struct AIUsageAnalyticsFixture {
    static func check(_ condition: Bool, _ note: String) { precondition(condition, note) }
    static func bytes(_ lines: [String]) -> Data { Data((lines.joined(separator: "\n") + "\n").utf8) }

    static func main() async throws {
        if CommandLine.arguments.contains("--local-availability-only") {
            // Exercise the actual local read-only entry point without exposing local usage amounts, names, or paths.
            let report = await AIUsageAnalyticsCache.shared.report()
            let metered = Set(report.byProvider.compactMap { $0.totals.tokens > 0 ? $0.agent : nil })
            print("Native metering present: " + metered.sorted().joined(separator: ", "))
            print("Local analytics entry point returned; bounded/partial=\(report.partial)")
            return
        }
        let codex = bytes([
            #"{"timestamp":"2026-12-18T10:00:00Z","type":"session_meta","payload":{"id":"codex-a","model_provider":"openai","cwd":"/fixture/parent/alpha","instructions":"not a metering field"}}"#,
            #"{"timestamp":"2026-12-18T10:00:01Z","type":"turn_context","payload":{"model":"gpt-6.3-astra","service_tier":"priority"}}"#,
            #"{"timestamp":"2026-12-18T10:00:03Z","type":"token_usage_record","payload":{"thread_id":"codex-a","model":"gpt-6.3-astra","response_id":"resp_fixture","usage":{"input_tokens":1000,"cached_input_tokens":200,"output_tokens":200,"reasoning_output_tokens":90,"total_tokens":1200}}}"#,
            #"{"timestamp":"2026-12-18T10:00:04Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":200,"output_tokens":200,"reasoning_output_tokens":90,"total_tokens":1200},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":200,"output_tokens":200,"reasoning_output_tokens":90,"total_tokens":1200}}}}"#,
            #"{"timestamp":"2026-12-18T10:00:05Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":200,"output_tokens":200,"reasoning_output_tokens":90,"total_tokens":1200},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":200,"output_tokens":200,"reasoning_output_tokens":90,"total_tokens":1200}}}}"#
        ])
        let c = AIUsageLocalHistory.decode(codex, origin: .codex)
        check(c.records.count == 1, "native record supersedes mirrored snapshots")
        check(c.records[0].counts == .init(input: 800, cached: 200, write: 0, output: 200, reasoning: 90),
              "inclusive OpenAI cache/reasoning normalize to disjoint charge groups")
        check(abs((c.records[0].listPriceUSD ?? 0) - 0.02896) < 0.000_000_1, "verified Fast rate applied per request")
        check(c.records[0].project == "alpha" && c.records[0].projectID?.contains("/") == false, "project name only")

        let withoutTier = String(decoding: codex, as: UTF8.self)
            .replacingOccurrences(of: #","service_tier":"priority""#, with: "")
        let standard = AIUsageLocalHistory.decode(Data(withoutTier.utf8), origin: .codex)
        let today = AIUsageAnalytics.makeReport(standard.records, days: 1, now: c.records[0].at).todayTotals()
        check(standard.records.first?.tier == nil && today.pricedRecords == 1 &&
              abs((today.estimatedUSD ?? 0) - 0.01448) < 0.000_000_1,
              "missing Codex tier uses the bundled standard rate without inventing a reported tier")
        let unknownTier = String(decoding: codex, as: UTF8.self).replacingOccurrences(of: "priority", with: "unknown")
        check(AIUsageLocalHistory.decode(Data(unknownTier.utf8), origin: .codex).records[0].listPriceUSD == nil,
              "an explicit unsupported tier must not use the standard rate")

        let claude = bytes([
            #"{"timestamp":"2026-12-18T10:00:00Z","type":"assistant","sessionId":"claude-a","message":{"id":"msg_fixture","model":"claude-opus-4-6","usage":{"input_tokens":12,"output_tokens":0,"cache_creation_input_tokens":40,"cache_read_input_tokens":5}}}"#,
            #"{"timestamp":"2026-12-18T10:00:01Z","type":"assistant","sessionId":"claude-a","message":{"id":"msg_fixture","model":"claude-opus-4-6","usage":{"input_tokens":12,"output_tokens":13,"cache_creation_input_tokens":40,"cache_read_input_tokens":5}}}"#,
            #"{"timestamp":"2026-12-18T10:00:02Z","type":"assistant","sessionId":"claude-a","message":{"id":"msg_unmetered","model":"unknown"}}"#
        ])
        let pi = bytes([
            #"{"type":"session","version":3,"id":"pi-a","cwd":"/fixture/sibling/alpha"}"#,
            #"{"type":"message","timestamp":"2026-12-18T11:00:00Z","id":"pi1","message":{"role":"assistant","provider":"openrouter","model":"test-model-a","usage":{"input":30,"output":15,"cacheRead":10,"cacheWrite":5,"totalTokens":60,"cost":{"total":0.07}}}}"#,
            #"{"type":"message","timestamp":"2026-12-18T11:00:01Z","id":"pi2","message":{"role":"assistant","provider":"anthropic","model":"test-model-b","usage":{"totalTokens":2,"cost":{"total":0}}}}"#,
            #"{"type":"message","timestamp":"2026-12-18T11:00:02Z","id":"pi3","message":{"role":"assistant","responseId":"resp_fixture","provider":"openai-codex","model":"gpt-6.3-astra","usage":{"input":800,"output":200,"cacheRead":200,"cacheWrite":0,"totalTokens":1200,"cost":{"total":0.04}}}}"#
        ])
        let d = AIUsageLocalHistory.decode(claude, origin: .claude)
        let p = AIUsageLocalHistory.decode(pi, origin: .pi)
        let now = Date(timeIntervalSince1970: 1_797_606_000)
        let earlier = AIUsageAnalytics.Record(id: "old", at: now.addingTimeInterval(-9 * 86400), agent: "Codex",
            provider: "OpenAI", sessionID: "old-session", counts: .init(other: 4))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .gmt
        let r = AIUsageAnalytics.makeReport(c.records + c.records + d.records + p.records + [earlier],
                                           days: 7, now: now, calendar: cal)
        check(r.summary.tokens == 1332, "no archive, Claude block, or cross-agent mirrored double count")
        check(r.summary.pricedRecords == 2 && r.summary.unpricedRecords == 2 && r.summary.unmeteredRecords == 1,
              "known, unknown, and unmetered stay distinct")
        check(r.summary.sourceEstimatedUSD == 0.07 && abs((r.summary.estimatedUSD ?? 0) - 0.09896) < 0.000001,
              "native estimates and API estimates are separate summands, never billed charges")
        check(r.summary.reasoningTokens == 90 && r.summary.cacheWriteTokens == 45, "classification")
        check(r.priorSummary.tokens == 4 && r.priorCoverageDays == 1 && r.coverageDays == 1, "period compare and coverage")
        check(r.bySessionModel.filter { $0.sessionID == "pi-a" }.count == 2, "Pi splits underlying provider/model")
        check(r.estimate(from: now.addingTimeInterval(-7 * 86400), to: now, provider: .openAI, billingMode: .subscription).tokens == 1200,
              "interval scoped to canonical subscription provider; never use subscription percent to calculate cost")
        check(r.byProvider.first(where: { $0.canonicalProvider == .openRouter })?.provider == "OpenRouter",
              "canonical provider display normalization")

        let smallRange = AIUsageAnalytics.makeReport(c.records + [earlier], days: 1, now: now, calendar: cal)
        check(smallRange.priorSummary.tokens < smallRange.estimate(from: now.addingTimeInterval(-14 * 86400), to: now).tokens,
              "one-day chart retains the independent weekly comparison input")

        let legacy = bytes([
            #"{"timestamp":"2026-12-18T10:00:00Z","type":"session_meta","payload":{"id":"forked","model_provider":"openai","forked_from_id":"original"}}"#,
            #"{"timestamp":"2026-12-18T10:02:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":5},"last_token_usage":{"total_tokens":5}}}}"#
        ])
        let f = AIUsageLocalHistory.decode(legacy, origin: .codex)
        check(f.records.isEmpty && f.partial, "do not reattribute inherited fork snapshots")

        let agy = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"five","window":"5h","remaining_fraction":0.42,"reset_time":"2026-12-19T21:00:00Z"},{"bucketId":"week","window":"weekly","remaining":{"fraction":0.81},"resetTime":"2026-12-23T21:00:00.123Z"},{"id":"hidden","window":"weekly","remaining_fraction":0,"disabled":true}]}]}}}"#
        guard case .success(let google) = AntigravityQuota.decode(Data(agy.utf8)) else { fatalError("official Antigravity shape") }
        let group = google.providers[0]
        check(group.id == "antigravity:Gemini Models" && group.compact.map(\.minutes) == [300,10080],
              "time bounds and groups, not per-model individual quota")
        check(group.compact[0].remaining == 42 && group.compact[1].remaining == 81 && group.cards == nil &&
            group.compact[1].resets != nil && group.windows.count == 2, "fraction scale, reset parsing, disabled, no invented cards")

        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("coronagraph-cost-fixture-" + UUID().uuidString)
        let path = tmp.appendingPathComponent(".pi/agent/sessions/--fixture--")
        try fm.createDirectory(at: path, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let doc = path.appendingPathComponent("timestamp_pi.jsonl")
        try pi.write(to: doc)
        let untouched = try Data(contentsOf: doc)
        let cache = AIUsageAnalyticsCache(paths: .init(home: tmp, executableDirectories: [], applicationDirectories: []))
        let loaded = await cache.report()
        check(loaded.byProvider.contains { $0.canonicalProvider == .openRouter && $0.provider == "OpenRouter" }, "actual bounded history query path")
        check(try Data(contentsOf: doc) == untouched, "source unchanged")
        let cached = await cache.report(days: 7, refresh: true)
        check(cached.generatedAt == loaded.generatedAt, "rapid refresh shares source scan")

        let fxPayload = Data(#"[{"date":"2026-12-20","base":"USD","quote":"CNY","rate":6.7015},{"date":"2026-12-20","base":"USD","quote":"EUR","rate":0.93365},{"date":"2026-12-20","base":"USD","quote":"GBP","rate":0.78147},{"date":"2026-12-20","base":"USD","quote":"JPY","rate":161.66}]"#.utf8)
        let fxSnapshot = try FXRateService.parseFrankfurterV2(fxPayload, fetchedAt: now)
        check(fxSnapshot.source == "Frankfurter" && fxSnapshot.rateDate == "2026-12-20" && fxSnapshot.hasAllSupportedRates,
              "Frankfurter v2 FX parsing validates all currencies and provenance")
        let incompleteFX = Data(#"[{"date":"2026-12-20","base":"USD","quote":"CNY","rate":6.7015}]"#.utf8)
        do {
            _ = try FXRateService.parseFrankfurterV2(incompleteFX, fetchedAt: now)
            fatalError("incomplete FX response must fail validation")
        } catch FXRateService.FetchError.invalidPayload {}
        print("PASS: native token normalization, dedup, pricing scopes, period coverage, Antigravity windows, path, cache, and FX parsing")
    }
}
