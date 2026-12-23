// swiftc -swift-version 6 Coronagraph/{AIUsageSnapshot,UsageSessions,CodexQuotaClient,AIAgentDiscovery}.swift tools/tests/AIAgentDiscoveryFixture.swift -o /tmp/test-ai-agent-discovery
import Foundation

@main struct AIAgentDiscoveryFixture {
    static func check(_ condition: Bool, _ reason: String) { precondition(condition, reason) }

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func hit() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    static func main() async throws {
        if CommandLine.arguments.contains("--detect-only") {
            // Never assemble or run any account request. Print only agent label and evidence category.
            for found in AIAgentDiscovery.detect() { print(found.name + ": " + found.presence.rawValue) }
            return
        }

        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("home"), bin = home.appendingPathComponent(".local/bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let paths = AIAgentDiscovery.Paths(home: home, executableDirectories: [bin], applicationDirectories: [])
        func write(_ filename: String, _ text: String, executable: Bool = false, relative: URL? = nil) throws -> URL {
            let target = (relative ?? home).appendingPathComponent(filename)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: target)
            if executable { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path) }
            return target
        }

        let noLaunch = "#!/bin/sh\nexit 70\n"
        let installed = try write(".local/bin/codex", noLaunch, executable: true)
        _ = try write(".local/bin/agy", noLaunch, executable: true)
        let outside = try write("outside/kimi", noLaunch, executable: true, relative: root)
        try fm.createSymbolicLink(at: bin.appendingPathComponent("kimi"), withDestinationURL: outside)
        let outsideClaude = root.appendingPathComponent("foreign/claude")
        _ = try write("projects/project/test.jsonl", "{\"private\":true}", relative: outsideClaude)
        try fm.createSymbolicLink(at: home.appendingPathComponent(".claude"), withDestinationURL: outsideClaude)
        check(AIAgentDiscovery.detect(in: paths).map(\.id) == ["codex", "antigravity"],
              "do not discover another home, escaping links, or CWD")
        try fm.removeItem(at: home.appendingPathComponent(".claude"))

        let day = Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash)).replacingOccurrences(of: "-", with: "/")
        let rollout = try write(".codex/sessions/\(day)/rollout-fixture.jsonl", [
            #"{"timestamp":"2026-12-18T00:00:00Z","type":"session_meta","payload":{"id":"codex-fixture","model_provider":"openai","instructions":"private"}}"#,
            #"{"timestamp":"2026-12-18T02:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":1250}},"rate_limits":{"limit_id":"codex","secondary":{"used_percent":89,"window_minutes":10080,"resets_at":4102444800}}}}"#,
            ""
        ].joined(separator: "\n"))
        let fixtureId = "3bacc8a0-24d6-4415-9b2e-a2635c02e54c"
        let claude = try write(".claude/projects/project/\(fixtureId).jsonl", [
            #"{"type":"user","sessionId":"\#(fixtureId)","message":{"id":"private-ignored","content":"not formatted for accounting","usage":{"input_tokens":90000,"output_tokens":3999999}}}"#,
            #"{"type":"assistant","sessionId":"\#(fixtureId)","requestId":"r","timestamp":"2026-12-18T01:00:00Z","message":{"id":"m","model":"claude-fixture","content":"not read","usage":{"input_tokens":12,"output_tokens":0,"cache_creation_input_tokens":40,"cache_read_input_tokens":5}}}"#,
            #"{"type":"assistant","sessionId":"\#(fixtureId)","requestId":"r","timestamp":"2026-12-18T01:01:00Z","message":{"id":"m","model":"claude-fixture","usage":{"input_tokens":12,"output_tokens":3,"cache_creation_input_tokens":40,"cache_read_input_tokens":5}}}"#,
            #"{"type":"assistant","sessionId":"\#(fixtureId)","requestId":"r","timestamp":"2026-12-18T01:02:00Z","message":{"id":"m","model":"claude-fixture","usage":{"input_tokens":12,"output_tokens":3,"cache_creation_input_tokens":40,"cache_read_input_tokens":5}}}"#,
            #"{"type":"assistant","sessionId":"\#(fixtureId)","requestId":"r2","timestamp":"2026-12-18T01:20:00Z","message":{"id":"m2","model":"claude-fixture","usage":{"input_tokens":4,"output_tokens":6}}}"#,
            ""
        ].joined(separator: "\n"))
        let pi = try write(".pi/agent/sessions/--fixture--/2026-12-18T01:00:00_pi-id.jsonl", [
            #"{"type":"session","version":3,"id":"pi-fixture"}"#,
            #"{"type":"message","id":"model","timestamp":"2026-12-18T01:00:00Z","message":{"role":"assistant","model":"fixture","usage":{"totalTokens":10,"cost":{"total":0.08}}}}"#,
            ""
        ].joined(separator: "\n"))
        _ = try write("Library/Application Support/Coronagraph/claude-usage.json",
            #"{"session_id":"claude-status","observed_at":1797560000,"context_window":{"total_input_tokens":15,"total_output_tokens":6},"rate_limits":{"five_hour":{"used_percentage":32,"resets_at":4102444800}}}"#)
        _ = try write(".codex/auth.json", "{\"must-never-open\":43}")
        try fm.createSymbolicLink(at: claude.deletingLastPathComponent().appendingPathComponent("23c8333a-31bb-4dd0-b9cf-78625d1b7ff4.jsonl"),
                                  withDestinationURL: outside)

        let found = AIAgentDiscovery.detect(in: paths)
        check(found.map(\.id) == ["codex", "claude", "pi", "antigravity"], "export and standard roots discovered without input")
        let statuses = found.map(\.presence)
        check(statuses == [.installed, .localRecords, .localRecords, .installed], "installation distinguished from history")
        let run = AIAgentDiscovery.assemble(found, in: paths, online: .failure(.signInRequired))
        check(run.findings.first?.quota == .signInRequired && run.providers(for: .codex).first?.windows.first?.remaining == 11,
             "no login inferred from local history; can still show last observation")
        check(run.findings[1].quota == .lastKnown && run.providers(for: .claude).first?.windows.first?.remaining == 68,
             "Claude's already-available statusline quota")
        check(run.findings[2].quota == .notSupported && run.findings[3].session == .notSupported, "Pi and Antigravity no quota")
        check(run.sessions.count == 3, "one row per recorded session")
        check(run.sessions.first(where: { $0.agent == "Claude Code" && $0.provider == "Anthropic" })?.totalTokens == 70,
              "only Claude request usage; duplicate blocks and user content not counted")
        check(run.sessions.first(where: { $0.agent == "Pi" && $0.canonicalProvider == .unrecorded })?.estimatedSessionCostUSD == 0.08,
              "Pi native estimates")
        for url in [rollout, claude, pi] { check(fm.fileExists(atPath: url.path), "input never removed") }

        let counter = Calls()
        let refresh = AIAgentRefresh(paths: paths) { _ in
            counter.hit()
            return .failure(.unavailable)
        }
        let offline = await refresh.refresh(accountReadsEnabled: false)
        check(counter.value == 0 && offline.findings.first?.quota == .paused && offline.sessions.count == 3,
              "pausing account reads never pauses local")
        async let main = refresh.refresh(accountReadsEnabled: true)
        async let popover = refresh.refresh(accountReadsEnabled: true)
        _ = await (main, popover)
        _ = await refresh.refresh(accountReadsEnabled: true, rescan: true)
        check(counter.value == 1, "one account attempt across panels and forced rescans")
        _ = await refresh.refresh(accountReadsEnabled: false, rescan: true)
        check(counter.value == 1, "switch off stays offline")

        func fakeAccount(_ account: String, mustGetLimits: Bool) throws {
            let content = #"""
            #!/usr/bin/python3
            import sys,json
            init=json.loads(input()); assert init["method"]=="initialize"
            print(json.dumps({"id":1,"result":{}}),flush=True)
            assert json.loads(input())["method"]=="initialized"
            auth=json.loads(input()); assert auth["method"]=="account/read" and auth["params"]=={"refreshToken":False}
            print('{"id":3,"result":{"account":\#(account)}}',flush=True)
            if \#(mustGetLimits ? "True" : "False"):
                fetch=json.loads(input()); assert fetch["method"]=="account/rateLimits/read"
                print('{"id":2,"result":{"rateLimits":{"secondary":{"usedPercent":23,"windowDurationMins":10080,"resetsAt":4102444800}}}}',flush=True)
            else:
                assert sys.stdin.read()==""
            """#
            try Data(content.utf8).write(to: installed)
        }
        try fakeAccount("null", mustGetLimits: false)
        do {
            _ = try CodexQuotaClient.read(executable: installed, timeout: 2, checkSignIn: true)
            fatalError("signed-out CLI must not attempt quota")
        } catch CodexQuotaClient.Failure.notSignedIn {}
        try fakeAccount(#"{"type":"apiKey"}"#, mustGetLimits: false)
        do {
            _ = try CodexQuotaClient.read(executable: installed, timeout: 2, checkSignIn: true)
            fatalError("API key mode must not attempt subscription query")
        } catch CodexQuotaClient.Failure.accountUnsupported {}
        try fakeAccount(#"{"type":"chatgpt","email":"never decoded"}"#, mustGetLimits: true)
        let official = try CodexQuotaClient.read(executable: installed, timeout: 2, checkSignIn: true)
        check(official.providers.first?.compact.first?.remaining == 77, "official auth-to-quota handshake")
        print("PASS: trusted detection, no path entry, metering, Claude dedup, pause, shared refresh, and offline auth/quotas")
    }
}
