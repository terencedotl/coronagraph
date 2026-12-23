import Foundation

/// Billing channel classification distinguishing subscription allowances from pay-per-use API calls.
enum AIBillingMode: String, Hashable, Sendable, CaseIterable {
    case subscription
    case api
    case unknown

    var sortRank: Int {
        switch self {
        case .subscription: 0
        case .api: 1
        case .unknown: 2
        }
    }
}

/// Canonical AI service provider identity shared across quota probes and local usage ledgers.
enum AIProvider: Hashable, Sendable {
    case openAI
    case anthropic
    case antigravity
    case openCodeGo
    case deepSeek
    case openRouter
    case google
    case xAI
    case mistral
    case groq
    case together
    case unrecorded
    case custom(String)

    var id: String {
        switch self {
        case .openAI: "openai"
        case .anthropic: "anthropic"
        case .antigravity: "antigravity"
        case .openCodeGo: "opencode-go"
        case .deepSeek: "deepseek"
        case .openRouter: "openrouter"
        case .google: "google"
        case .xAI: "xai"
        case .mistral: "mistral"
        case .groq: "groq"
        case .together: "together"
        case .unrecorded: "unrecorded"
        case .custom(let raw): "custom:" + raw.lowercased()
        }
    }

    var displayName: String {
        switch self {
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic"
        case .antigravity: "Antigravity"
        case .openCodeGo: "OpenCode Go"
        case .deepSeek: "DeepSeek"
        case .openRouter: "OpenRouter"
        case .google: "Google"
        case .xAI: "xAI"
        case .mistral: "Mistral"
        case .groq: "Groq"
        case .together: "Together"
        case .unrecorded: "未记录服务商"
        case .custom(let raw): raw
        }
    }

    /// Whether this canonical provider offers a subscription quota tracked by Coronagraph.
    var hasSubscriptionQuota: Bool {
        switch self {
        case .openAI, .anthropic, .antigravity, .openCodeGo: true
        case .deepSeek, .openRouter, .google, .xAI, .mistral, .groq, .together, .unrecorded, .custom: false
        }
    }

    /// Normalizes a raw provider string emitted by an agent or log format into a canonical provider.
    ///
    /// - Parameter raw: Raw provider identifier from a session log or probe.
    /// - Returns: Canonical provider value preserving unknown custom names cleanly.
    static func normalized(_ raw: String?) -> AIProvider {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty || trimmed == "未记录服务商" {
            return .unrecorded
        }
        switch trimmed.lowercased() {
        case "openai", "openai-codex", "chatgpt", "codex":
            return .openAI
        case "anthropic", "claude", "claude-code":
            return .anthropic
        case "antigravity", "google-antigravity", "antigravity-cli":
            return .antigravity
        case "opencode-go":
            return .openCodeGo
        case "deepseek":
            return .deepSeek
        case "openrouter":
            return .openRouter
        case "google", "gemini", "google-gemini":
            return .google
        case "xai", "x.ai", "grok":
            return .xAI
        case "mistral", "mistral-ai", "mistralai":
            return .mistral
        case "groq":
            return .groq
        case "together", "together-ai", "togetherai":
            return .together
        default:
            return .custom(trimmed)
        }
    }

    /// Classifies how a usage record is billed based on the originating agent and raw provider channel.
    ///
    /// - Parameters:
    ///   - agent: Originating agent display name (for example, `"Codex"`, `"Claude Code"`, or `"Pi"`).
    ///   - rawProvider: Raw provider label recorded by that agent.
    /// - Returns: Billing mode classification (`subscription`, `api`, or `unknown`).
    static func billingMode(agent: String, rawProvider: String?) -> AIBillingMode {
        let providerKey = rawProvider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if providerKey.isEmpty || providerKey == "未记录服务商" {
            return .unknown
        }
        let agentKey = agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch agentKey {
        case "codex":
            return ["openai", "openai-codex", "chatgpt", "codex"].contains(providerKey) ? .subscription : .api
        case "claude code", "claude":
            return ["anthropic", "claude", "claude-code"].contains(providerKey) ? .subscription : .api
        case "antigravity", "antigravity cli":
            return ["antigravity", "google-antigravity", "antigravity-cli"].contains(providerKey) ? .subscription : .api
        case "pi":
            if providerKey == "openai-codex" {
                return .subscription
            }
            if ["antigravity", "google-antigravity", "antigravity-cli"].contains(providerKey) {
                return .subscription
            }
            if providerKey == "anthropic" {
                return .unknown
            }
            return .api
        default:
            return .unknown
        }
    }
}

/// Read-only projection of a user's selected native usage source. Never fetches an account.
struct AIUsageSnapshot: Sendable {
    struct Window: Sendable, Identifiable, Codable {
        private enum CodingKeys: String, CodingKey { case id, label, minutes, remaining, resets }

        let id: String
        let label: String
        let minutes: Int?
        let remaining: Double?
        let resets: Date?
    }
    struct Provider: Sendable, Identifiable {
        let id: String
        let name: String
        let provider: AIProvider
        let observed: Date?
        let windows: [Window]
        let cards: Int?
        let cardExpiry: Date?
        let hasError: Bool

        var hasSubscriptionQuota: Bool { provider.hasSubscriptionQuota }

        init(id: String, name: String, provider: AIProvider? = nil, observed: Date?,
             windows: [Window], cards: Int?, cardExpiry: Date?, hasError: Bool) {
            self.id = id
            self.name = name
            self.provider = provider ?? Self.resolveProvider(forBucketID: id)
            self.observed = observed
            self.windows = windows
            self.cards = cards
            self.cardExpiry = cardExpiry
            self.hasError = hasError
        }

        /// Resolves the canonical provider owning a quota bucket identifier.
        ///
        /// - Parameter id: Raw bucket identifier such as `"codex"`, `"claude-code"`, or `"antigravity:Gemini Models"`.
        /// - Returns: Canonical provider value.
        static func resolveProvider(forBucketID id: String) -> AIProvider {
            let key = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if key == "claude-code" || key.hasPrefix("claude:") || key.hasPrefix("anthropic:") {
                return .anthropic
            }
            if key == "antigravity" || key.hasPrefix("antigravity:") {
                return .antigravity
            }
            if key == "codex" || key.hasPrefix("codex_") || key.hasPrefix("codex:") || key.hasPrefix("openai:") {
                return .openAI
            }
            return AIProvider.normalized(id)
        }

        var compact: [Window] {
            if provider == .openCodeGo { return windows }
            let priority = [300, 10080]
            return Array(windows.enumerated().sorted {
                let a = priority.firstIndex(of: $0.element.minutes ?? -1) ?? 2
                let b = priority.firstIndex(of: $1.element.minutes ?? -1) ?? 2
                return a == b ? $0.offset < $1.offset : a < b
            }.prefix(2).map(\.element))
        }
    }
    let providers: [Provider]

    enum Failure: LocalizedError {
        case format, unreadable, size
        var errorDescription: String? {
            switch self {
            case .format: NSLocalizedString("请选择 Codex 本地会话 JSONL、其目录或 Claude Code 状态栏 JSON。", comment: "")
            case .unreadable: NSLocalizedString("无法读取所选 AI 用量来源。", comment: "")
            case .size: NSLocalizedString("状态栏 JSON 超过 8 MiB，未读取。", comment: "")
            }
        }
    }

    static func read(_ url: URL) throws -> Self {
        let format = try NativeAIUsage.kind(url)
        switch format {
        case .claude:
            return try decode(NativeAIUsage.claudeBytes(url))
        case .codexFile, .codexDirectory:
            return codex(try NativeAIUsage.codexLogs(url, format: format))
        case .codexDatabase: throw Failure.format
        }
    }

    static func codex(_ logs: [NativeAIUsage.CodexLog]) -> Self {
        var newest: [String: NativeAIUsage.CodexQuota] = [:]
        for quota in logs.flatMap(\.quotas) {
            if let prior = newest[quota.id], let oldTime = prior.observed,
               (quota.observed ?? .distantPast) <= oldTime { continue }
            newest[quota.id] = quota
        }
        if newest.isEmpty {
            return .init(providers: [.init(id: "codex", name: "Codex", provider: .openAI, observed: nil,
                windows: [], cards: nil, cardExpiry: nil, hasError: false)])
        }
        let entries = newest.values.sorted { lhs, rhs in
            if lhs.id == rhs.id { return false }
            if lhs.id == "codex" { return true }
            if rhs.id == "codex" { return false }
            return lhs.id < rhs.id
        }.map { quota in
            Provider(id: quota.id, name: quota.id == "codex" ? "Codex" : "Codex · " + (quota.name ?? quota.id),
                     provider: .openAI, observed: quota.observed, windows: quota.windows, cards: nil,
                     cardExpiry: nil, hasError: false)
        }
        return .init(providers: entries)
    }

    /// Accepts Claude's official status-line JSON or this app's metrics-only collector output.
    static func decode(_ data: Data) throws -> Self {
        let states = try NativeAIUsage.claudeStates(data)
        // Do not fill a missing window with measurements from a different session or login.
        let latest = states.max {
            ($0.observed ?? .distantPast) < ($1.observed ?? .distantPast)
        }
        return .init(providers: [.init(id: "claude-code", name: "Claude Code", provider: .anthropic, observed: latest?.observed,
            windows: latest?.windows ?? [], cards: nil, cardExpiry: nil, hasError: false)])
    }
}

/// Codable models include only metering fields. Conversation text, titles, commands and billing
/// credentials are not decoded or retained, and quota snapshots are not aggregated across sessions.
enum NativeAIUsage {
    enum Kind { case codexFile, codexDirectory, codexDatabase, claude }
    typealias Failure = AIUsageSnapshot.Failure
    typealias Window = AIUsageSnapshot.Window

    static func kind(_ url: URL) throws -> Kind {
        guard url.isFileURL, let attributes = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]) else {
            throw Failure.unreadable
        }
        guard attributes.isSymbolicLink != true else { throw Failure.format }
        if attributes.isDirectory == true { return .codexDirectory }
        guard attributes.isRegularFile == true else { throw Failure.format }
        switch url.pathExtension.lowercased() {
        case "jsonl": return .codexFile
        case "db", "sqlite", "sqlite3": return .codexDatabase
        case "json": return .claude
        default: throw Failure.format
        }
    }

    struct ClaudeStatus: Decodable {
        let session_id: String
        let model: Model?
        let context_window: Context
        let cost: Cost?
        let observed_at: Double?
        let rate_limits: Quota?
        struct Model: Decodable { let id: String? }
        struct Context: Decodable { let total_input_tokens: Int64; let total_output_tokens: Int64 }
        struct Cost: Decodable { let total_cost_usd: Double? }
        struct Quota: Decodable { let five_hour: Bucket?; let seven_day: Bucket? }
        struct Bucket: Decodable { let used_percentage: Double?; let resets_at: Double? }

        var observed: Date? { NativeAIUsage.epoch(observed_at) }
        var windows: [Window] {
            [("five_hour", 300, rate_limits?.five_hour), ("seven_day", 10080, rate_limits?.seven_day)].compactMap {
                guard let window = $0.2 else { return nil }
                return NativeAIUsage.window($0.0, $0.1, window.used_percentage, NativeAIUsage.epoch(window.resets_at))
            }
        }
    }

    private struct ClaudeEnvelope: Decodable { let format: String; let sessions: [ClaudeStatus] }

    static func claudeBytes(_ url: URL) throws -> Data {
        guard (try? kind(url)) == .claude, let file = try? FileHandle(forReadingFrom: url) else { throw Failure.unreadable }
        defer { try? file.close() }
        let limit = 8 * 1024 * 1024
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw Failure.size }
        return data
    }

    static func claudeStates(_ data: Data) throws -> [ClaudeStatus] {
        guard data.count <= 8 * 1024 * 1024 else { throw Failure.size }
        let decoder = JSONDecoder()
        let states: [ClaudeStatus]
        if let envelope = try? decoder.decode(ClaudeEnvelope.self, from: data) {
            guard envelope.format == "coronagraph.claude-status.v1" else { throw Failure.format }
            states = envelope.sessions
        } else if let status = try? decoder.decode(ClaudeStatus.self, from: data) {
            states = [status]
        } else { throw Failure.format }
        guard states.count <= 1000,
              states.allSatisfy({ label($0.session_id) != nil }),
              Set(states.map(\.session_id)).count == states.count else { throw Failure.format }
        return states
    }

    struct CodexQuota {
        let id: String
        let name: String?
        let observed: Date?
        let windows: [Window]
    }

    struct CodexLog {
        let sessionID: String?
        let provider: String?
        let model: String?
        let total: Int64?
        let measuredAt: Date?
        let quotas: [CodexQuota]
    }

    // Codex's native persisted session schema:
    // https://github.com/openai/codex/blob/main/codex-rs/thread-store/src/local/rollout_migration/line_parser_tests.rs
    private struct RolloutMetadata: Decodable {
        let type: String
        let payload: Fields
        struct Fields: Decodable { let id: String?; let model_provider: String? }
    }
    private struct RolloutTurn: Decodable {
        let type: String
        let payload: Fields
        struct Fields: Decodable { let model: String? }
    }
    private struct RolloutEvent: Decodable {
        let timestamp: SourceDate?
        let type: String
        let payload: Fields
        struct Fields: Decodable {
            let type: String
            let info: Info?
            let rate_limits: Quota?
        }
        struct Info: Decodable {
            let total_token_usage: Total?
        }
        struct Total: Decodable { let total_tokens: Int64? }
        struct Quota: Decodable {
            let limit_id: String?
            let limit_name: String?
            let primary: Bucket?
            let secondary: Bucket?
        }
        struct Bucket: Decodable {
            let used_percent: Double?
            let window_minutes: Int?
            let resets_at: SourceDate?
        }
    }

    private struct SourceDate: Decodable {
        let date: Date?
        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let seconds = try? value.decode(Double.self) { date = NativeAIUsage.epoch(seconds) }
            else if let string = try? value.decode(String.self) {
                date = (try? Date(string, strategy: .iso8601.time(includingFractionalSeconds: true)))
                    ?? (try? Date(string, strategy: .iso8601))
            } else { date = nil }
        }
    }

    static func codexLogs(_ url: URL, format: Kind) throws -> [CodexLog] {
        if format == .codexFile { return [try codexRollout(url)] }
        guard format == .codexDirectory else { throw Failure.format }
        let days: [URL]
        if url.lastPathComponent == "sessions" {
            // Restrict an explicitly selected Codex root to seven dated folders; no tree walk.
            let cal = Calendar(identifier: .gregorian)
            days = (0..<7).compactMap { offset in
                guard let day = cal.date(byAdding: .day, value: -offset, to: .now) else { return nil }
                let date = cal.dateComponents([.year, .month, .day], from: day)
                guard let y = date.year, let m = date.month, let d = date.day else { return nil }
                var dir = url
                for part in [String(format: "%04d", y), String(format: "%02d", m), String(format: "%02d", d)] {
                    dir.appendPathComponent(part, isDirectory: true)
                    guard (try? kind(dir)) == .codexDirectory else { return nil }
                }
                return dir
            }
        } else { days = [url] }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        var candidates: [(file: URL, modified: Date)] = []
        for day in days {
            guard let contents = try? FileManager.default.contentsOfDirectory(
                at: day, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            for file in contents where file.lastPathComponent.hasPrefix("rollout-") && file.pathExtension == "jsonl" {
                guard let attributes = try? file.resourceValues(forKeys: keys),
                      attributes.isRegularFile == true, attributes.isSymbolicLink != true else { continue }
                candidates.append((file, attributes.contentModificationDate ?? .distantPast))
            }
        }
        guard !candidates.isEmpty else { return [] }
        // Modification time limits which logs are read; recommendations use their *event* timestamps.
        let recent = candidates.sorted {
            $0.modified == $1.modified ? $0.file.path > $1.file.path : $0.modified > $1.modified
        }.prefix(24)
        let logs = recent.compactMap { try? codexRollout($0.file) }
        guard !logs.isEmpty else { throw Failure.format }
        return logs
    }

    private static func codexRollout(_ url: URL) throws -> CodexLog {
        guard (try? kind(url)) == .codexFile, let file = try? FileHandle(forReadingFrom: url) else { throw Failure.unreadable }
        defer { try? file.close() }
        let decoder = JSONDecoder()
        let head = try file.read(upToCount: 256 * 1024) ?? Data()
        let first = head.firstIndex(of: 10)
        guard let first, let meta = try? decoder.decode(RolloutMetadata.self, from: head[..<first]),
              meta.type == "session_meta" else { throw Failure.format }
        let end = try file.seekToEnd()
        let start = end > 2 * 1024 * 1024 ? end - 2 * 1024 * 1024 : 0
        try file.seek(toOffset: start)
        let tail = try file.read(upToCount: Int(end - start)) ?? Data()
        let complete = tail.split(separator: 10, omittingEmptySubsequences: false)
            .dropFirst(start == 0 ? 0 : 1).dropLast() // concurrent appends may leave an incomplete line
        let tokenMarker = Data(#""token_count""#.utf8)
        let modelMarker = Data(#""turn_context""#.utf8)
        var latestModel: String?
        var tokens: Int64?
        var measuredAt: Date?
        var quotas: [String: CodexQuota] = [:]

        for line in complete where line.count <= 128 * 1024 {
            if line.range(of: modelMarker) != nil,
               let row = try? decoder.decode(RolloutTurn.self, from: line), row.type == "turn_context",
               let model = label(row.payload.model) { latestModel = model }
            guard line.range(of: tokenMarker) != nil,
                  let row = try? decoder.decode(RolloutEvent.self, from: line),
                  row.type == "event_msg", row.payload.type == "token_count" else { continue }
            if let total = row.payload.info?.total_token_usage?.total_tokens, total >= 0 {
                // A TokenCount can re-emit the same absolute total on quota-only updates.
                // The last recorded absolute total is the metric, not a sum of events.
                tokens = total
                measuredAt = row.timestamp?.date
            }
            if let rate = row.payload.rate_limits {
                let id = label(rate.limit_id)?.lowercased() ?? "codex"
                let windows = [("primary", rate.primary), ("secondary", rate.secondary)].compactMap {
                    guard let bucket = $0.1 else { return nil as Window? }
                    return window($0.0, bucket.window_minutes, bucket.used_percent, bucket.resets_at?.date)
                }
                // A new snapshot of the same bucket replaces it; never splice two windows from different events.
                if let prev = quotas[id]?.observed, (row.timestamp?.date ?? .distantPast) < prev { continue }
                quotas[id] = .init(id: id, name: label(rate.limit_name), observed: row.timestamp?.date, windows: windows)
            }
        }
        return .init(sessionID: label(meta.payload.id), provider: label(meta.payload.model_provider),
            model: latestModel, total: tokens, measuredAt: measuredAt, quotas: Array(quotas.values))
    }

    static func window(_ id: String, _ reportedMinutes: Int?, _ used: Double?, _ resets: Date?) -> Window? {
        let minutes = reportedMinutes.flatMap { (1...525_600).contains($0) ? $0 : nil }
        let left = used.flatMap { $0.isFinite && $0 >= 0 && $0 <= 100 ? 100 - $0 : nil }
        guard left != nil || resets != nil || minutes != nil else { return nil }
        let name: String
        switch minutes {
        case 300: name = "5h"
        case 10080: name = "7d"
        case 1440: name = "24h"
        case let minutes?: name = "\(minutes) min"
        case nil: name = id == "primary" ? "Primary" : "Secondary"
        }
        return Window(id: id, label: name, minutes: minutes, remaining: left, resets: resets)
    }

    static func epoch(_ seconds: Double?) -> Date? {
        guard let seconds, seconds.isFinite, seconds > 0, seconds < 32_503_680_000 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    static func label(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= 256,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return value
    }
}
