// swiftc -swift-version 6 Coronagraph/AIUsageSnapshot.swift Coronagraph/UsageSessions.swift Coronagraph/CodexQuotaClient.swift tools/tests/NativeAIUsageFixture.swift -o /tmp/test-native-ai-usage
import Foundation

@main struct NativeAIUsageFixture {
    static func check(_ condition: Bool, _ reason: String) { precondition(condition, reason) }

    static func main() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("coronagraph-native-fixture-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        func write(_ name: String, _ value: String) throws -> URL {
            let path = dir.appendingPathComponent(name)
            try Data(value.utf8).write(to: path)
            return path
        }

        let rollout = try write("rollout-one.jsonl", [
            #"{"timestamp":"2026-12-18T09:00:00Z","type":"session_meta","payload":{"id":"fixture-session","model_provider":"openai","instructions":"do not access test private text"}}"#,
            #"{"timestamp":"2026-12-18T09:00:00Z","type":"turn_context","payload":{"model":"fixture-model","cwd":"/private/fixture"}}"#,
            #"{"timestamp":"2026-12-18T09:00:00Z","type":"response_item","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":888888}}}}"#,
            #"{"timestamp":"2026-12-18T10:00:00.123Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":450},"last_token_usage":{"total_tokens":210}},"rate_limits":{"limit_id":"codex","primary":{"used_percent":1,"window_minutes":300,"resets_at":4102444800},"credits":{"balance":"99"}}}}"#,
            #"{"timestamp":"2026-12-18T11:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":450},"last_token_usage":{"total_tokens":210}},"rate_limits":{"limit_id":"codex","primary":null,"secondary":{"used_percent":85,"window_minutes":10080,"resets_at":"2099-01-01T08:51:37.876641+00:00"}}}}"#,
            #"{"timestamp":"2026-12-18T12:00:00Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":"codex_other","limit_name":"Other model","primary":{"used_percent":100,"window_minutes":300}}}}"#,
            // A writer has not completed the next line.
            #"{"timestamp":"2026-12-18T12:01:00Z","type":"event_msg","payload":{"type":"token_count""#
        ].joined(separator: "\n"))
        let initial = try Data(contentsOf: rollout)
        let quota = try AIUsageSnapshot.read(rollout)
        check(quota.providers.map(\.id) == ["codex", "codex_other"], "distinct true metered buckets")
        check(quota.providers[0].windows.count == 1, "old 5h window must not be spliced into weekly-only view")
        check(quota.providers[0].windows[0].minutes == 10080 && quota.providers[0].windows[0].remaining == 15, "weekly limit and remainder")
        check(quota.providers[0].windows[0].resets != nil, "legacy fractional ISO timestamp")
        check(quota.providers[1].windows[0].remaining == 0, "actual zero must not be unknown")
        check(quota.providers.allSatisfy { $0.cards == nil && $0.cardExpiry == nil }, "workspace credits are not reset cards")
        let logs = try UsageSessions.read(from: rollout)
        check(logs.count == 1 && logs[0].agent == "Codex" && logs[0].provider == "OpenAI" && logs[0].canonicalProvider == .openAI && logs[0].totalTokens == 450 && logs[0].model == "fixture-model", "latest absolute session total; agent and provider separated")
        check(logs[0].model != "/private/fixture" && logs[0].estimatedSessionCostUSD == nil, "no private content or guessed costs")
        check(try Data(contentsOf: rollout) == initial, "no source writes")

        _ = try write("auth.json", #"{"secret":"must not open"}"#)
        let quotaFromFolder = try AIUsageSnapshot.read(dir)
        check(quotaFromFolder.providers.map(\.id) == ["codex", "codex_other"], "folder reads only rollout names")
        try fm.createSymbolicLink(at: dir.appendingPathComponent("rollout-unselected.jsonl"), withDestinationURL: rollout)
        check(try UsageSessions.read(from: dir).count == 1, "folder skips symlinks")
        let oldExport = try write("old.json", #"{"entries":[{"provider":"codex","primary":{"windowMinutes":300,"usedPercent":10}}]}"#)
        do { _ = try AIUsageSnapshot.read(oldExport); fatalError("old third-party snapshot was accepted") }
        catch AIUsageSnapshot.Failure.format {}

        let claude = try write("claude.json", #"{"session_id":"claude-fixture","observed_at":1700000000,"context_window":{"total_input_tokens":12,"total_output_tokens":3},"cost":{"total_cost_usd":1.9},"rate_limits":{"five_hour":{"used_percentage":23.5,"resets_at":4102444800},"seven_day":{"resets_at":4102444801},"spend_limit":{"used_percentage":7,"limit_usd":500}}}"#)
        let claudeEntry = try AIUsageSnapshot.read(claude).providers[0]
        check(claudeEntry.windows.count == 2 && claudeEntry.windows[0].remaining == 76.5, "Claude official rate windows")
        check(claudeEntry.windows[1].remaining == nil && claudeEntry.windows[1].resets != nil, "reset alone is not zero usage")
        let claudeRow = try UsageSessions.read(from: claude)[0]
        check(claudeRow.totalTokens == 15 && claudeRow.estimatedSessionCostUSD == 1.9, "context + estimated cost, no quota subtraction")
        let missingLimits = try write("missing.json", #"{"session_id":"claude-no-limits","context_window":{"total_input_tokens":3,"total_output_tokens":4}}"#)
        check(try AIUsageSnapshot.read(missingLimits).providers[0].windows.isEmpty, "missing subscription fields not inferred")

        let pi = try write("pi-session.jsonl", [
            #"{"type":"session","version":3,"id":"fi-pi","timestamp":"2026-12-18T00:00:00Z","cwd":"/not/a/source","parentSession":"/private/do-not-follow.jsonl"}"#,
            #"{"type":"message","id":"user","message":{"role":"user","usage":{"totalTokens":777777},"content":"not a metric"}}"#,
            #"{"type":"message","id":"a","timestamp":"2026-12-18T00:01:00Z","message":{"role":"assistant","model":"model-1","usage":{"input":12,"output":3,"cacheRead":5,"cacheWrite":2,"totalTokens":22,"cost":{"total":1}}}}"#,
            #"{"type":"message","id":"tool","message":{"role":"toolResult","usage":{"totalTokens":5,"cost":{"total":0.25}}}}"#,
            #"{"type":"usage","id":"b","kind":"fixture","model":"model-2","usage":{"totalTokens":8,"cost":{"total":0.5}}}"#,
            #"{"type":"compaction","id":"c","summary":"private","usage":{"totalTokens":4,"cost":{"total":0.25}}}"#,
            #"{"type":"branch_summary","id":"d","usage":{"totalTokens":1,"cost":{"total":0.125}}}"#,
            #"{"type":"branch_summary","id":"d","usage":{"totalTokens":1,"cost":{"total":0.125}}}"#,
            ""
        ].joined(separator: "\n"))
        let piRows = try UsageSessions.read(from: pi)
        check(piRows.count == 1 && piRows[0].agent == "Pi" && piRows[0].canonicalProvider == .unrecorded && piRows[0].sessionID == "fi-pi", "detect official Pi schema with agent separated from provider")
        check(piRows[0].totalTokens == 40 && piRows[0].estimatedSessionCostUSD == 2.125 && piRows[0].model == nil,
            "Pi source-only counts and recorded estimates: assistant, tool, explicit usage, summaries, no duplicates or single-model attribution")

        // An executable fixture speaks the public stdio protocol but has no network or credentials.
        let fixture = try write("codex-fixture", #"""
        #!/usr/bin/python3
        import json, os, sys
        assert sys.argv[1:] == ["app-server", "--listen", "stdio://"]
        assert "OPENAI_API_KEY" not in os.environ and "ANTHROPIC_API_KEY" not in os.environ
        i = json.loads(input()); assert i["method"] == "initialize" and i["id"] == 1
        print(json.dumps({"method": "account/updated", "params": {"planType": "fixture"}}), flush=True)
        print(json.dumps({"id": i["id"], "result": {"userAgent": "fixture"}}), flush=True)
        assert json.loads(input())["method"] == "initialized"
        r = json.loads(input()); assert r["method"] == "account/rateLimits/read" and r["id"] == 2
        t = {"limitId": "codex", "primary": None, "secondary": {"usedPercent": 42, "windowDurationMins": 10080, "resetsAt": 4102444800}}
        multi = {"codex_other": {"limitId": "codex_other", "limitName": "Different bucket", "primary": {"usedPercent": 100, "windowDurationMins": 300}}, "codex": t}
        c = {"availableCount": 5, "credits": [{"status": "available", "expiresAt": 4102444810}, {"status": "available", "expiresAt": 4102444800}, {"status": "redeemed", "expiresAt": 4102444790}, {"status": "available", "expiresAt": 1}]}
        print(json.dumps({"id": 2, "result": {"rateLimits": t, "rateLimitsByLimitId": multi, "rateLimitResetCredits": c}}), flush=True)
        assert sys.stdin.read() == ""
        """#)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        let executable = dir.appendingPathComponent("codex")
        try fm.createSymbolicLink(at: executable, withDestinationURL: fixture)
        let live = try AIUsageSnapshot.readCodexCLI(at: executable)
        check(live.providers.map(\.id) == ["codex", "codex_other"], "current app-server multi-bucket")
        check(live.providers[0].compact.map(\.minutes) == [10080] && live.providers[0].windows[0].remaining == 58, "weekly-only not treated as 5h")
        check(live.providers[0].cards == 5 && live.providers[0].cardExpiry == Date(timeIntervalSince1970: 4102444800),
              "server's authoritative count and earliest known available expiration")
        let unknownResponse = Data(#"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":-7,"windowDurationMins":null,"resetsAt":4102444800},"secondary":null},"rateLimitResetCredits":{"availableCount":2,"credits":null}}}"#.utf8)
        let unknown = try CodexQuotaClient.decodeReply(unknownResponse, observed: Date(timeIntervalSince1970: 1700000000))
        check(unknown.providers[0].windows[0].remaining == nil && unknown.providers[0].windows[0].minutes == nil, "invalid fields not invented")
        check(unknown.providers[0].cards == 2 && unknown.providers[0].cardExpiry == nil, "count-only card data")
        let zeroCardsResponse = Data(#"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":4102444800}},"rateLimitResetCredits":{"availableCount":0,"credits":[]}}}"#.utf8)
        let zeroCards = try CodexQuotaClient.decodeReply(zeroCardsResponse, observed: Date(timeIntervalSince1970: 1700000000))
        check(zeroCards.providers[0].cards == 0 && zeroCards.providers[0].cardExpiry == nil, "explicit zero reset cards preserved")
        let omittedCardsResponse = Data(#"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":4102444800}}}}"#.utf8)
        let omittedCards = try CodexQuotaClient.decodeReply(omittedCardsResponse, observed: Date(timeIntervalSince1970: 1700000000))
        check(omittedCards.providers[0].cards == nil && omittedCards.providers[0].cardExpiry == nil, "absent reset cards remain nil")
        let offline = try write("fixture-offline", "#!/bin/sh\nexit 1\n")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: offline.path)
        try fm.removeItem(at: executable)
        try fm.createSymbolicLink(at: executable, withDestinationURL: offline)
        do { _ = try CodexQuotaClient.read(executable: executable, timeout: 1); fatalError("offline state must be an error") }
        catch CodexQuotaClient.Failure.connection {}
        let timeout = try write("fixture-timeout", "#!/usr/bin/python3\nimport time\ntime.sleep(2)\n")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: timeout.path)
        try fm.removeItem(at: executable)
        try fm.createSymbolicLink(at: executable, withDestinationURL: timeout)
        do { _ = try CodexQuotaClient.read(executable: executable, timeout: 0.25); fatalError("silent process must have a deadline") }
        catch CodexQuotaClient.Failure.timeout {}
        print("PASS: native Codex rollout and stdio quota, Claude statusline, weekly-only, cards, unknown, EOF, deadline")
    }
}
