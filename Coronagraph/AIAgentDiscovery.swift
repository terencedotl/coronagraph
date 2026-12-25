import Darwin
import Foundation

struct AIAccountReadings: Sendable {
    var openCodeGo: Result<AIUsageSnapshot.Provider, AIAgentDiscovery.QuotaState>?
    var deepSeek: Result<DeepSeekBalance, AIAgentDiscovery.QuotaState>?
    /// Last successful OpenCode Go reading kept in memory for temporary failures.
    var cachedOpenCodeGo: AIUsageSnapshot.Provider? = nil
}

struct DeepSeekBalance: Sendable {
    struct Amount: Sendable, Identifiable {
        let currency: String
        let total: String
        let granted: String
        let toppedUp: String
        var id: String { currency }
    }
    let available: Bool
    let amounts: [Amount]
    let observed: Date
}

enum AIAgentDiscovery {
    enum Agent: String, CaseIterable, Codable, Sendable {
        case codex, claude, pi, gemini, antigravity, cursor, opencode, copilot, kimi, qwen
        var name: String {
            switch self {
            case .codex: "Codex"
            case .claude: "Claude Code"
            case .pi: "Pi"
            case .gemini: "Gemini CLI"
            case .antigravity: "Antigravity CLI"
            case .cursor: "Cursor"
            case .opencode: "OpenCode"
            case .copilot: "GitHub Copilot CLI"
            case .kimi: "Kimi CLI"
            case .qwen: "Qwen Code"
            }
        }
        /// Canonical subscription provider whose quota this agent can probe, if any.
        /// Quota ownership belongs to `AIProvider`; agents serve only as probe transports and usage originators.
        var quotaProbeProvider: AIProvider? {
            switch self {
            case .codex: .openAI
            case .claude: .anthropic
            case .antigravity: .antigravity
            case .pi, .gemini, .cursor, .opencode, .copilot, .kimi, .qwen: nil
            }
        }
        fileprivate var commands: [String] {
            switch self {
            case .claude: ["claude"]
            case .antigravity: ["agy"]
            case .cursor: ["cursor-agent"]
            case .kimi: ["kimi"]
            case .qwen: ["qwen"]
            default: [rawValue]
            }
        }
        fileprivate var application: String? {
            switch self {
            case .codex: "Codex.app"
            case .cursor: "Cursor.app"
            default: nil
            }
        }
    }
    enum Presence: String, Sendable { case installed, localRecords }
    enum QuotaState: String, Codable, Sendable, Error {
        case invalidKey, keyUnavailable, accessDenied, invalidResponse, rateLimited
        case ready, lastKnown, waitingForData, signInRequired, accountUnsupported
        case unavailable, unreadable, timedOut, paused, notSupported

        /// Temporary request or connectivity failures may keep the last observed quota visible.
        var isTemporaryFailure: Bool { self == .timedOut || self == .unavailable }
    }
    enum SessionState: String, Sendable { case ready, waitingForData, unreadable, notSupported }

    struct Detection: Identifiable, Sendable {
        let agent: Agent
        let presence: Presence
        let executable: URL?
        var codexHome: URL? = nil
        var id: String { agent.rawValue }
        var name: String { agent.name }
    }
    struct Finding: Identifiable, Sendable {
        let agent: Agent
        let presence: Presence
        let quota: QuotaState
        let session: SessionState
        var id: String { agent.rawValue }
        var name: String { agent.name }
        var quotaProvider: AIProvider? { agent.quotaProbeProvider }
        var hasSubscriptionQuota: Bool { quotaProvider?.hasSubscriptionQuota == true }
    }
    struct Report: Sendable {
        struct SubscriptionQuotaGroup: Identifiable, Sendable {
            let provider: AIProvider
            let probeAgent: Agent?
            let state: QuotaState
            let buckets: [AIUsageSnapshot.Provider]

            var id: String { provider.id }
            var fallbackTitle: String { provider.displayName }
        }

        let findings: [Finding]
        let snapshot: AIUsageSnapshot
        let sessions: [AISessionStat]
        let refreshedAt: Date
        var accounts = AIAccountReadings()

        var hasAccountData: Bool {
            accounts.deepSeek != nil || !subscriptionQuotaGroups.isEmpty
        }

        var subscriptionQuotaFindings: [Finding] {
            findings.filter { $0.quotaProvider?.hasSubscriptionQuota == true }
        }

        private var apiBuckets: [AIUsageSnapshot.Provider] {
            guard let openCodeGo = accounts.openCodeGo else { return [] }
            switch openCodeGo {
            case .success(let go):
                return [go]
            case .failure(let issue):
                guard issue.isTemporaryFailure, let cached = accounts.cachedOpenCodeGo else { return [] }
                return [cached]
            }
        }

        /// Returns the latest successful OpenCode Go reading, including an in-memory fallback.
        private var openCodeGoProvider: AIUsageSnapshot.Provider? {
            if let openCodeGo = accounts.openCodeGo, case .success(let provider) = openCodeGo {
                return provider
            }
            return accounts.cachedOpenCodeGo
        }

        var subscriptionQuotaProviders: [AIUsageSnapshot.Provider] {
            snapshot.providers.filter(\.hasSubscriptionQuota) + apiBuckets
        }

        /// Combines local quota probes with independently configured subscription APIs.
        var subscriptionQuotaGroups: [SubscriptionQuotaGroup] {
            var seen = Set<AIProvider>()
            var groups: [SubscriptionQuotaGroup] = []
            for finding in subscriptionQuotaFindings {
                guard let provider = finding.quotaProvider, provider.hasSubscriptionQuota,
                      seen.insert(provider).inserted else { continue }
                groups.append(SubscriptionQuotaGroup(
                    provider: provider,
                    probeAgent: finding.agent,
                    state: finding.quota,
                    buckets: providers(for: provider)
                ))
            }
            if let go = accounts.openCodeGo {
                let state: QuotaState
                switch go {
                case .success: state = .ready
                case .failure(let issue): state = issue
                }
                groups.append(.init(provider: .openCodeGo, probeAgent: nil, state: state,
                                    buckets: providers(for: .openCodeGo)))
            }
            return groups
        }

        /// Returns quota buckets belonging to the given canonical provider.
        ///
        /// - Parameter provider: Canonical subscription provider.
        /// - Returns: Matching quota bucket snapshots.
        func providers(for provider: AIProvider) -> [AIUsageSnapshot.Provider] {
            (snapshot.providers + apiBuckets).filter { $0.provider == provider }
        }

        /// Returns quota buckets probed through the specified agent's associated provider.
        ///
        /// - Parameter agent: Discovery/probe agent.
        /// - Returns: Matching quota bucket snapshots, or empty when the agent probes no subscription provider.
        func providers(for agent: Agent) -> [AIUsageSnapshot.Provider] {
            guard let provider = agent.quotaProbeProvider else { return [] }
            return providers(for: provider)
        }
    }

    struct Paths: Sendable {
        let home: URL
        let executableDirectories: [URL]
        let applicationDirectories: [URL]
        var codexOverride: URL? = nil
        var claudeOverride: URL? = nil
        var piOverride: URL? = nil

        static var current: Self {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let environment = ProcessInfo.processInfo.environment
            // Finder's PATH is intentionally not used for discovery. No shell or shell startup scripts.
            return .init(home: home, executableDirectories: [
                directory("/opt/homebrew/bin"), directory("/usr/local/bin"), directory("/usr/bin"),
                home.appendingPathComponent(".local/bin"), home.appendingPathComponent(".npm-global/bin"),
                home.appendingPathComponent(".bun/bin")
            ], applicationDirectories: [directory("/Applications"), home.appendingPathComponent("Applications")],
                codexOverride: currentHomeOverride(environment["CODEX_HOME"], home: home),
                claudeOverride: currentHomeOverride(environment["CLAUDE_CONFIG_DIR"], home: home),
                piOverride: currentHomeOverride(environment["PI_CODING_AGENT_DIR"], home: home))
        }
        private static func directory(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }
        private static func currentHomeOverride(_ value: String?, home: URL) -> URL? {
            guard let value, value.hasPrefix("/") else { return nil }
            let url = directory(value).resolvingSymlinksInPath().standardizedFileURL
            return url.path.hasPrefix(home.resolvingSymlinksInPath().path + "/") ? url : nil
        }
        fileprivate var codex: URL { codexOverride ?? home.appendingPathComponent(".codex") }
        fileprivate var claude: URL { claudeOverride ?? home.appendingPathComponent(".claude") }
        fileprivate var pi: URL { piOverride ?? home.appendingPathComponent(".pi/agent") }
        fileprivate var claudeStatusLine: URL {
            home.appendingPathComponent("Library/Application Support/Coronagraph/claude-usage.json")
        }
    }

    static func detect(in paths: Paths = .current) -> [Detection] {
        Agent.allCases.compactMap { agent in
            var executable = paths.executableDirectories.lazy.flatMap { directory in
                agent.commands.map { directory.appendingPathComponent($0) }
            }.first(where: { knownExecutable($0, paths: paths) })
            let app = agent.application.flatMap { bundle in
                paths.applicationDirectories.lazy.map { $0.appendingPathComponent(bundle) }
                    .first(where: isDirectory)
            }
            if agent == .codex, executable == nil, let app {
                let binary = app.appendingPathComponent("Contents/Resources/codex")
                if knownExecutable(binary, paths: paths) { executable = binary }
            }
            if executable != nil || app != nil { return .init(agent: agent, presence: .installed, executable: executable,
                    codexHome: agent == .codex && localDirectory(paths.codex, in: paths) ? paths.codex : nil) }
            if hasLocalRecords(agent, paths: paths) { return .init(agent: agent, presence: .localRecords, executable: nil) }
            return nil
        }
    }

    private static func hasLocalRecords(_ agent: Agent, paths: Paths) -> Bool {
        switch agent {
        case .codex: return localDirectory(paths.codex.appendingPathComponent("sessions"), in: paths) ||
            (localDirectory(paths.codex, in: paths) && !stateDatabases(paths.codex).isEmpty)
        case .claude: return localDirectory(paths.claude.appendingPathComponent("projects"), in: paths) || localFile(paths.claudeStatusLine, in: paths)
        case .pi: return localDirectory(paths.pi.appendingPathComponent("sessions"), in: paths)
        case .gemini: return localDirectory(paths.home.appendingPathComponent(".gemini/tmp"), in: paths)
        case .antigravity: return localDirectory(paths.home.appendingPathComponent(".gemini/antigravity-cli"), in: paths)
        case .opencode: return localDirectory(paths.home.appendingPathComponent(".local/share/opencode"), in: paths)
        default: return false
        }
    }

    private static func knownExecutable(_ url: URL, paths: Paths) -> Bool {
        let target = url.resolvingSymlinksInPath().standardizedFileURL
        // Permit packaged installations (e.g. Homebrew and npm symlinks), never a working
        // directory, PATH shim, other user's home, or temporary-file target.
        let packaged = ["/opt/homebrew", "/usr/local", "/usr/bin"]
            + paths.applicationDirectories.map(\.path)
            + [".local", ".npm-global", ".bun", ".pi/agent/bin"].map { paths.home.appendingPathComponent($0).path }
            + paths.executableDirectories.map(\.path)
        return packaged.contains { target.path.hasPrefix($0 + "/") }
            && isRegular(target) && FileManager.default.isExecutableFile(atPath: target.path)
    }

    static func assemble(_ detections: [Detection], in paths: Paths, online: LiveQuota?, antigravity: LiveQuota? = nil, now: Date = .now) -> Report {
        var findings: [Finding] = [], providers: [AIUsageSnapshot.Provider] = [], sessions: [AISessionStat] = []
        for item in detections {
            var quota: QuotaState = .notSupported
            var rows = LocalRows()
            switch item.agent {
            case .codex:
                var localSnapshot: AIUsageSnapshot?
                let root = paths.codex.appendingPathComponent("sessions")
                if localDirectory(root, in: paths) {
                    do {
                        let logs = try NativeAIUsage.codexLogs(root, format: .codexDirectory)
                        localSnapshot = AIUsageSnapshot.codex(logs)
                        rows.items = UsageSessions.codexRolloutRows(logs, limit: 100)
                    } catch { rows.failed = true }
                }
                for db in localDirectory(paths.codex, in: paths) ? stateDatabases(paths.codex) : [] {
                    do {
                        let fallback = try UsageSessions.read(from: db)
                        let have = Set(rows.items.map(\.sessionID))
                        rows.items += fallback.filter { !have.contains($0.sessionID) }
                        break
                    } catch { rows.failed = true }
                }
                let localProviders = localSnapshot?.providers.filter { !$0.windows.isEmpty } ?? []
                switch online {
                case .success(let account):
                    providers += account.providers
                    quota = account.providers.contains { !$0.windows.isEmpty || $0.cards != nil } ? .ready : .waitingForData
                case .failure(let error):
                    // Show explicit reason and last-known clock when offline. Never claim a fresh quota.
                    providers += localProviders
                    quota = error
                case nil:
                    providers += localProviders
                    if item.executable != nil { quota = .paused }
                    else if !localProviders.isEmpty { quota = .lastKnown }
                    else { quota = rows.failed ? .unreadable : .waitingForData }
                }
            case .claude:
                let status = paths.claudeStatusLine
                if localFile(status, in: paths) {
                    do {
                        let latest = try AIUsageSnapshot.read(status)
                        providers += latest.providers
                        quota = latest.providers.contains { !$0.windows.isEmpty } ? .lastKnown : .waitingForData
                    } catch { quota = .unreadable }
                } else { quota = .waitingForData }
                let base = paths.claude.appendingPathComponent("projects")
                if localDirectory(base, in: paths) {
                    rows = sessionLogs(base, now: now, project: { _ in true },
                        file: { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil },
                        row: readClaude)
                }
                if rows.items.isEmpty && localFile(status, in: paths) {
                    do { rows.items = try UsageSessions.read(from: status) }
                    catch { rows.failed = true }
                }
            case .antigravity:
                switch antigravity {
                case .success(let account):
                    providers += account.providers
                    quota = account.providers.isEmpty ? .waitingForData : .ready
                case .failure(let status): quota = status
                case nil: quota = item.executable == nil ? .notSupported : .paused
                }
            case .pi:
                let base = paths.pi.appendingPathComponent("sessions")
                if localDirectory(base, in: paths) {
                    rows = sessionLogs(base, now: now,
                        project: { $0.hasPrefix("--") && $0.hasSuffix("--") },
                        file: { $0.lastPathComponent.contains("_") },
                        row: { try UsageSessions.read(from: $0, limit: 1).first })
                }
            default: break
            }
            let session: SessionState
            if [.codex, .claude, .pi].contains(item.agent) {
                session = !rows.items.isEmpty ? .ready : (rows.failed ? .unreadable : .waitingForData)
            } else { session = .notSupported }
            sessions += rows.items
            findings.append(.init(agent: item.agent, presence: item.presence, quota: quota, session: session))
        }
        var ids = Set<String>()
        let recent = sessions.sorted {
            let a = $0.updatedAt ?? .distantPast, b = $1.updatedAt ?? .distantPast
            return a == b ? $0.id < $1.id : a > b
        }.filter { ids.insert($0.id).inserted }.prefix(100)
        return .init(findings: findings, snapshot: .init(providers: providers),
                     sessions: Array(recent), refreshedAt: now)
    }

    enum LiveQuota: Sendable {
        case success(AIUsageSnapshot)
        case failure(QuotaState)
    }

    fileprivate static func loadCodex(_ detection: Detection) -> LiveQuota {
        guard let executable = detection.executable else { return .failure(.notSupported) }
        do { return .success(try CodexQuotaClient.read(executable: executable, timeout: 8, checkSignIn: true, configHome: detection.codexHome)) }
        catch let error as CodexQuotaClient.Failure {
            switch error {
            case .notSignedIn: return .failure(.signInRequired)
            case .accountUnsupported, .version: return .failure(.accountUnsupported)
            case .timeout: return .failure(.timedOut)
            case .unexpected: return .failure(.unreadable)
            default: return .failure(.unavailable)
            }
        } catch { return .failure(.unavailable) }
    }

    private struct LocalRows { var items: [AISessionStat] = []; var failed = false }

    private static let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
    private static func properties(_ url: URL) -> URLResourceValues? {
        guard let attributes = try? url.resourceValues(forKeys: keys), attributes.isSymbolicLink != true else { return nil }
        return attributes
    }
    private static func insideHome(_ url: URL, in paths: Paths) -> Bool {
        url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(
            paths.home.resolvingSymlinksInPath().standardizedFileURL.path + "/")
    }
    private static func localDirectory(_ url: URL, in paths: Paths) -> Bool {
        insideHome(url, in: paths) && isDirectory(url)
    }
    private static func localFile(_ url: URL, in paths: Paths) -> Bool {
        insideHome(url, in: paths) && isRegular(url)
    }
    private static func isDirectory(_ url: URL) -> Bool { properties(url)?.isDirectory == true }
    private static func isRegular(_ url: URL) -> Bool { properties(url)?.isRegularFile == true }

    private static func contents(_ directory: URL) throws -> [URL] {
        guard isDirectory(directory) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants])
    }

    private static func stateDatabases(_ directory: URL) -> [URL] {
        guard isDirectory(directory), let filenames = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return []
        }
        return filenames.compactMap { name -> (URL, Int)? in
            guard name.hasPrefix("state_"), name.hasSuffix(".sqlite"),
                  let version = Int(name.dropFirst(6).dropLast(7)) else { return nil }
            let file = directory.appendingPathComponent(name)
            return isRegular(file) ? (file, version) : nil
        }.sorted { $0.1 > $1.1 }.prefix(3).map(\.0)
    }

    private static func sessionLogs(_ base: URL, now: Date, project: (String) -> Bool,
                                    file: (URL) -> Bool, row: (URL) throws -> AISessionStat?) -> LocalRows {
        var result = LocalRows()
        let projects: [(URL, Date)]
        do {
            projects = try contents(base).compactMap { url in
                guard project(url.lastPathComponent), let a = properties(url), a.isDirectory == true else { return nil }
                return (url, a.contentModificationDate ?? .distantPast)
            }
        } catch { result.failed = true; return result }
        // Examine just one level of known project/session roots. Keep paths/filenames in memory only.
        let cutoff = now.addingTimeInterval(-14 * 86400)
        var files: [(URL, Date)] = []
        for (directory, _) in projects.sorted(by: { $0.1 > $1.1 }).prefix(64) {
            do {
                files += try contents(directory).compactMap { url in
                    guard url.pathExtension == "jsonl", file(url), let a = properties(url), a.isRegularFile == true,
                          let date = a.contentModificationDate, date >= cutoff else { return nil }
                    return (url, date)
                }
            } catch { result.failed = true }
        }
        for (url, _) in files.sorted(by: { $0.1 == $1.1 ? $0.0.path > $1.0.path : $0.1 > $1.1 }).prefix(12) {
            do { if let value = try row(url) { result.items.append(value) } }
            catch { result.failed = true }
        }
        return result
    }

    // https://code.claude.com/docs/en/how-claude-code-works#work-with-sessions
    // https://code.claude.com/docs/en/agent-sdk/cost-tracking
    private struct ClaudeRecord: Decodable {
        let type: String
        let requestId: String?, sessionId: String?, timestamp: String?
        let message: Record?
        struct Record: Decodable {
            let id: String?, model: String?, usage: Usage?
        }
        struct Usage: Decodable {
            let input_tokens: Int64, output_tokens: Int64
            let cache_creation_input_tokens: Int64?, cache_read_input_tokens: Int64?

            var total: Int64? {
                var total: Int64 = 0
                for count in [input_tokens, output_tokens, cache_creation_input_tokens ?? 0, cache_read_input_tokens ?? 0] {
                    let (partial, overflow) = total.addingReportingOverflow(count)
                    guard count >= 0, !overflow else { return nil }
                    total = partial
                }
                return total
            }
        }
    }

    private static func readClaude(_ url: URL) throws -> AISessionStat? {
        guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 8 * 1024 * 1024
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw UsageSessions.SourceError.oversized }
        let decoder = JSONDecoder()
        let marker = Data(#""usage""#.utf8)
        var records: [String: (count: Int64, model: String?, date: Date?)] = [:]
        for line in data.split(separator: 10, omittingEmptySubsequences: false).dropLast() {
            guard line.range(of: marker) != nil,
                  let item = try? decoder.decode(ClaudeRecord.self, from: line), item.type == "assistant",
                  item.sessionId.flatMap(UUID.init(uuidString:)) == id,
                  let message = item.message, let total = message.usage?.total else { continue }
            let key = NativeAIUsage.label(message.id).map { "m:" + $0 } ??
                      NativeAIUsage.label(item.requestId).map { "r:" + $0 }
            guard let key, total >= (records[key]?.count ?? -1) else { continue }
            // Transcript blocks can repeat usage or have early counts. Keep one per API response.
            let date = item.timestamp.flatMap {
                (try? Date($0, strategy: .iso8601.time(includingFractionalSeconds: true))) ??
                (try? Date($0, strategy: .iso8601))
            }
            records[key] = (total, NativeAIUsage.label(message.model), date)
        }
        guard !records.isEmpty else { return nil }
        var total: Int64 = 0
        for value in records.values {
            let (next, overflow) = total.addingReportingOverflow(value.count)
            guard !overflow else { throw UsageSessions.SourceError.incompatible }
            total = next
        }
        let models = Set(records.values.compactMap(\.model))
        return .init(agent: "Claude Code", provider: "Anthropic", canonicalProvider: .anthropic,
            sessionID: id.uuidString.lowercased(), totalTokens: total,
            updatedAt: records.values.compactMap(\.date).max(), model: models.count == 1 ? models.first : nil,
            tokenMetricLabel: "本地主会话已记录累计 token", estimatedSessionCostUSD: nil)
    }
}

/// The popover and main window share refreshes. Manual rescan bypasses only local detection;
/// it cannot turn rapid clicks or multiple panels into repeated authenticated account requests.
actor AIAgentRefresh {
    static let shared = AIAgentRefresh()
    private typealias Report = AIAgentDiscovery.Report
    private typealias Live = AIAgentDiscovery.LiveQuota
    private var state: (allowAccount: Bool, started: ContinuousClock.Instant, task: Task<Report, Never>)?
    private var online: [AIAgentDiscovery.Agent: (key: URL, started: ContinuousClock.Instant, task: Task<Live, Never>)] = [:]
    private let paths: AIAgentDiscovery.Paths
    private let account: @Sendable (AIAgentDiscovery.Detection) -> Live
    private let antigravityAccount: @Sendable (AIAgentDiscovery.Detection) -> Live

    init(paths: AIAgentDiscovery.Paths = .current,
         antigravityAccount: @escaping @Sendable (AIAgentDiscovery.Detection) -> AIAgentDiscovery.LiveQuota = AIAgentDiscovery.loadAntigravity,
         account: @escaping @Sendable (AIAgentDiscovery.Detection) -> AIAgentDiscovery.LiveQuota = AIAgentDiscovery.loadCodex) {
        self.paths = paths
        self.account = account
        self.antigravityAccount = antigravityAccount
    }

    func refresh(accountReadsEnabled: Bool, rescan: Bool = false) async -> AIAgentDiscovery.Report {
        if !rescan, let state, state.allowAccount == accountReadsEnabled,
           state.started.advanced(by: .seconds(60)) > .now { return await state.task.value }
        let paths = paths
        let task = Task.detached(priority: .utility) {
            let detections = AIAgentDiscovery.detect(in: paths)
            let codex = detections.first { $0.agent == .codex }
            let antigravity = detections.first { $0.agent == .antigravity }
            async let c = self.accountQuota(accountReadsEnabled ? codex : nil)
            async let a = self.accountQuota(accountReadsEnabled ? antigravity : nil)
            return await AIAgentDiscovery.assemble(detections, in: paths, online: c, antigravity: a)
        }
        state = (accountReadsEnabled, .now, task)
        return await task.value
    }

    private func accountQuota(_ detection: AIAgentDiscovery.Detection?) async -> Live? {
        guard let detection, let path = detection.executable else { return nil }
        if let cached = online[detection.agent], cached.key == path, cached.started.advanced(by: .seconds(60)) > .now {
            return await cached.task.value
        }
        let reader = detection.agent == .codex ? account : antigravityAccount
        let task = Task.detached(priority: .utility) { reader(detection) }
        online[detection.agent] = (path, .now, task)
        return await task.value
    }
}

extension AIAgentDiscovery.Report {
    // Only bridge temporary failures. Never carry buckets across sign-out or an account change.
    func carryingForwardQuota(from previous: Self?) -> Self {
        guard let previous else { return self }
        let carried = subscriptionQuotaGroups.flatMap { group -> [AIUsageSnapshot.Provider] in
            guard group.probeAgent != nil, group.buckets.isEmpty, group.state.isTemporaryFailure else { return [] }
            return previous.providers(for: group.provider)
        }
        var accounts = accounts
        if case .failure(let issue) = accounts.openCodeGo, issue.isTemporaryFailure {
            accounts.cachedOpenCodeGo = previous.openCodeGoProvider
        } else {
            accounts.cachedOpenCodeGo = nil
        }
        return Self(findings: findings, snapshot: .init(providers: snapshot.providers + carried),
                    sessions: sessions, refreshedAt: refreshedAt, accounts: accounts)
    }
}

/// Persist only subscription quota fields. Discovery reports also contain private session data.
struct AIQuotaSnapshotCache: Codable {
    static let defaultsKey = "aiQuotaSnapshotCache.v1"

    private struct Group: Codable {
        let agent: AIAgentDiscovery.Agent
        let state: AIAgentDiscovery.QuotaState
        let buckets: [Bucket]
    }

    private struct Bucket: Codable {
        let id: String
        let name: String
        let observed: Date?
        let windows: [AIUsageSnapshot.Window]
        let cards: Int?
        let cardExpiry: Date?
        let hasError: Bool
    }

    private let refreshedAt: Date
    private let groups: [Group]

    static func store(_ report: AIAgentDiscovery.Report?, in defaults: UserDefaults) {
        // API keys can be removed or replaced between launches. Keep API readings in memory only.
        guard let report, report.snapshot.providers.contains(where: { $0.hasSubscriptionQuota && (!$0.windows.isEmpty || $0.cards != nil) }) else {
            defaults.removeObject(forKey: defaultsKey)
            return
        }
        let groups = report.subscriptionQuotaGroups.compactMap { group -> Group? in
            guard let agent = group.probeAgent else { return nil }
            return Group(agent: agent, state: group.state, buckets: group.buckets.map {
                Bucket(id: $0.id, name: $0.name, observed: $0.observed, windows: $0.windows,
                       cards: $0.cards, cardExpiry: $0.cardExpiry, hasError: $0.hasError)
            })
        }
        let cache = Self(refreshedAt: report.refreshedAt, groups: groups)
        if let data = try? JSONEncoder().encode(cache) {
            defaults.set(data, forKey: defaultsKey)
        }
    }

    static func restore(from defaults: UserDefaults) -> AIAgentDiscovery.Report? {
        guard let data = defaults.data(forKey: defaultsKey),
              let cache = try? JSONDecoder().decode(Self.self, from: data),
              cache.refreshedAt <= .now else { return nil }
        var findings: [AIAgentDiscovery.Finding] = []
        var providers: [AIUsageSnapshot.Provider] = []
        var seen = Set<AIProvider>()
        for group in cache.groups {
            guard let provider = group.agent.quotaProbeProvider, seen.insert(provider).inserted,
                  Set(group.buckets.map(\.id)).count == group.buckets.count else { return nil }
            findings.append(.init(agent: group.agent, presence: .localRecords, quota: group.state, session: .notSupported))
            providers += group.buckets.map {
                .init(id: $0.id, name: $0.name, provider: provider, observed: $0.observed, windows: $0.windows,
                      cards: $0.cards, cardExpiry: $0.cardExpiry, hasError: $0.hasError)
            }
        }
        guard !providers.isEmpty else { return nil }
        return .init(findings: findings, snapshot: .init(providers: providers), sessions: [], refreshedAt: cache.refreshedAt)
    }
}

extension AIAgentDiscovery {
    fileprivate static func loadAntigravity(_ detection: Detection) -> LiveQuota {
        guard let url = detection.executable else { return .failure(.notSupported) }
        return AntigravityQuota.read(url)
    }
}

enum AntigravityQuota {
    // Interface: https://antigravity.google/docs/cli/commands/usage/#checking-usage-from-your-shell
    // Wire fixture checked against documented CLI output shape, not a locally authenticated account.
    private struct Payload: Decodable {
        let status: String?
        let command: Command?
        let groups: [Group]?
        let error: Failure?
        struct Command: Decodable { let name: String; let data: PayloadData? }
        struct PayloadData: Decodable { let groups: [Group]? }
        struct Failure: Decodable { let message: String? }
        struct Group: Decodable { let name: String; let buckets: [Bucket] }
        struct Bucket: Decodable {
            let id: String?
            let bucketId: String?
            let name: String?
            let displayName: String?
            let window: String?
            let remainingFraction: Double?
            let remaining: Remaining?
            let resetTime: String?
            let disabled: Bool?
            struct Remaining: Decodable { let fraction: Double?; let remainingFraction: Double? }
        }
    }

    static func decode(_ bytes: Data, now: Date = .now) -> AIAgentDiscovery.LiveQuota {
        let parser = JSONDecoder()
        parser.keyDecodingStrategy = .convertFromSnakeCase
        guard let root = try? parser.decode(Payload.self, from: bytes) else { return .failure(.unreadable) }
        if let status = root.status, status.uppercased() != "SUCCESS" {
            let message = (root.error?.message ?? "").lowercased()
            if message.contains("api key") { return .failure(.accountUnsupported) }
            if message.contains("sign in") || message.contains("log in") || message.contains("logged in") {
                return .failure(.signInRequired)
            }
            return .failure(.unavailable)
        }
        guard root.command == nil || (root.command?.name == "usage" && root.status?.uppercased() == "SUCCESS"),
              let groups = root.command?.data?.groups ?? root.groups else { return .failure(.unreadable) }
        var ids = Set<String>()
        let providers = groups.compactMap { group -> AIUsageSnapshot.Provider? in
            guard let label = NativeAIUsage.label(group.name),
                  ids.insert(label).inserted else { return nil }
            var windowIDs = Set<String>()
            let windows = group.buckets.compactMap { b -> AIUsageSnapshot.Window? in
                guard b.disabled != true, let id = NativeAIUsage.label(b.bucketId ?? b.id), windowIDs.insert(id).inserted else { return nil }
                let minutes: Int?
                switch b.window?.lowercased() {
                case "5h", "five_hour": minutes = 300
                case "weekly", "7d", "seven_day": minutes = 10080
                case "daily", "24h": minutes = 1440
                default: minutes = nil
                }
                let remaining = (b.remainingFraction ?? b.remaining?.fraction ?? b.remaining?.remainingFraction).flatMap { $0.isFinite && (0...1).contains($0) ? $0 * 100 : nil }
                let reset = b.resetTime.flatMap { (try? Date($0, strategy: .iso8601.time(includingFractionalSeconds: true))) ??
                    (try? Date($0, strategy: .iso8601)) }
                guard remaining != nil || reset != nil else { return nil }
                let name = minutes == 300 ? "5h" : minutes == 10080 ? "7d" : NativeAIUsage.label(b.displayName ?? b.name) ?? id
                return .init(id: id, label: name, minutes: minutes, remaining: remaining, resets: reset)
            }
            guard !windows.isEmpty else { return nil }
            return .init(id: "antigravity:" + label, name: "Antigravity · " + label, provider: .antigravity,
                observed: now, windows: windows, cards: nil, cardExpiry: nil, hasError: false)
        }
        return .success(.init(providers: providers))
    }

    static func read(_ executable: URL) -> AIAgentDiscovery.LiveQuota {
        let child = Process(), out = Pipe()
        child.executableURL = executable.resolvingSymlinksInPath()
        child.arguments = ["usage", "--json"]
        child.currentDirectoryURL = FileManager.default.temporaryDirectory
        child.environment = [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "NO_COLOR": "1"
        ]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = out
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch { return .failure(.unavailable) }
        let reader = out.fileHandleForReading
        defer {
            try? reader.close()
            if child.isRunning { child.terminate() }
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + 8_000_000_000
        var data = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { return .failure(.timedOut) }
            var p = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let result = Darwin.poll(&p, 1, Int32(max(1, (deadline - now) / 1_000_000)))
            if result == -1 && errno == EINTR { continue }
            guard result > 0 else { return .failure(result == 0 ? .timedOut : .unavailable) }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(reader.fileDescriptor, $0.baseAddress, $0.count) }
            if count == -1 && errno == EINTR { continue }
            guard count >= 0 else { return .failure(.unavailable) }
            if count == 0 { return data.isEmpty ? .failure(.unavailable) : decode(data) }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= 1024 * 1024 else { return .failure(.unreadable) }
        }
    }
}
