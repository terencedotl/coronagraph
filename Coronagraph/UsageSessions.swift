import Foundation
import SQLite3

/// Source-reported observations only; never combine counts with unlike meanings.
struct AISessionStat: Identifiable, Equatable, Sendable {
    let agent: String
    let provider: String
    let canonicalProvider: AIProvider
    let sessionID: String
    let totalTokens: Int64
    let updatedAt: Date?
    let model: String?
    let tokenMetricLabel: String
    let estimatedSessionCostUSD: Double?
    var id: String { agent + ":" + canonicalProvider.id + ":" + sessionID }

    init(agent: String, provider: String, canonicalProvider: AIProvider? = nil,
         sessionID: String, totalTokens: Int64, updatedAt: Date?,
         model: String?, tokenMetricLabel: String, estimatedSessionCostUSD: Double?) {
        let resolved = canonicalProvider ?? AIProvider.normalized(provider)
        self.agent = agent
        self.canonicalProvider = resolved
        self.provider = resolved == .unrecorded && !provider.isEmpty ? provider : resolved.displayName
        self.sessionID = sessionID
        self.totalTokens = totalTokens
        self.updatedAt = updatedAt
        self.model = model
        self.tokenMetricLabel = tokenMetricLabel
        self.estimatedSessionCostUSD = estimatedSessionCostUSD
    }
}

enum UsageSessions {
    enum SourceError: LocalizedError {
        case unreadable, incompatible, oversized
        var errorDescription: String? {
            switch self {
            case .unreadable: return NSLocalizedString("无法读取所选会话用量文件。", comment: "")
            case .incompatible: return NSLocalizedString("请选择 Codex 会话、目录或状态数据库，Claude Code 状态栏 JSON，或 Pi 会话 JSONL。", comment: "")
            case .oversized: return NSLocalizedString("所选用量文件超过 8 MiB，请选择较小的会话文件。", comment: "")
            }
        }
    }

    /// Only the selected local source is inspected. Nothing discovers home directories by default.
    static func read(from url: URL, limit: Int = 100) throws -> [AISessionStat] {
        let format: NativeAIUsage.Kind
        do { format = try NativeAIUsage.kind(url) }
        catch { throw mappedSourceError(error) }
        let maxRows = min(max(limit, 1), 1000)
        switch format {
        case .codexDatabase: return try codex(url, maxRows)
        case .claude:
            let states: [NativeAIUsage.ClaudeStatus]
            do { states = try NativeAIUsage.claudeStates(NativeAIUsage.claudeBytes(url)) }
            catch { throw mappedSourceError(error) }
            return try ordered(states.map { try claudeRow($0) }, maxRows)
        case .codexFile, .codexDirectory:
            if format == .codexFile, let pi = try piSession(url) { return pi }
            let logs: [NativeAIUsage.CodexLog]
            do { logs = try NativeAIUsage.codexLogs(url, format: format) }
            catch { throw mappedSourceError(error) }
            return codexRolloutRows(logs, limit: maxRows)
        }
    }

    static func codexRolloutRows(_ logs: [NativeAIUsage.CodexLog], limit: Int) -> [AISessionStat] {
        let rows = logs.compactMap { log -> AISessionStat? in
            guard let id = log.sessionID, let total = log.total else { return nil }
            let canonical = AIProvider.normalized(log.provider)
            return .init(agent: "Codex", provider: canonical.displayName, canonicalProvider: canonical,
                sessionID: id, totalTokens: total, updatedAt: log.measuredAt,
                model: log.model, tokenMetricLabel: "会话已记录累计 token", estimatedSessionCostUSD: nil)
        }
        var seen = Set<String>()
        return Array(ordered(rows, rows.count).filter { seen.insert($0.id).inserted }.prefix(limit))
    }

    private static func mappedSourceError(_ error: any Error) -> SourceError {
        switch error as? AIUsageSnapshot.Failure {
        case .format: .incompatible
        case .size: .oversized
        default: .unreadable
        }
    }

    private static func ordered(_ rows: [AISessionStat], _ limit: Int) -> [AISessionStat] {
        Array(rows.sorted {
            let a = $0.updatedAt ?? .distantPast, b = $1.updatedAt ?? .distantPast
            return a == b ? $0.id < $1.id : a > b
        }.prefix(limit))
    }

    // Codex state schema: https://github.com/openai/codex/blob/main/codex-rs/state/src/runtime/threads.rs
    // tokens_used = the last observed usage, not a number to subtract from a subscription allowance.
    // Fixed-column read; no title, transcript, filesystem paths or user content.
    private static func codex(_ url: URL, _ limit: Int) throws -> [AISessionStat] {
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { if let handle { sqlite3_close(handle) } }
        guard opened == SQLITE_OK, let db = handle else { throw SourceError.unreadable }
        sqlite3_busy_timeout(db, 350)
        sqlite3_exec(db, "PRAGMA trusted_schema=OFF", nil, nil, nil)
        func prepare(_ sql: String) throws -> OpaquePointer {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw SourceError.incompatible
            }
            return stmt
        }
        func text(_ row: OpaquePointer, _ i: Int32) -> String? {
            guard sqlite3_column_type(row, i) == SQLITE_TEXT, let p = sqlite3_column_text(row, i) else { return nil }
            return String(cString: p)
        }
        // Only accept ordinary SQLite tables, not views or virtual tables pointing elsewhere.
        let table = try prepare("SELECT 1 FROM pragma_table_list WHERE schema='main' AND name='threads' AND type='table'")
        defer { sqlite3_finalize(table) }
        guard sqlite3_step(table) == SQLITE_ROW else { throw SourceError.incompatible }
        let fields = try prepare("SELECT name FROM pragma_table_xinfo('threads') WHERE hidden=0")
        defer { sqlite3_finalize(fields) }
        var names = Set<String>()
        var status = sqlite3_step(fields)
        while status == SQLITE_ROW {
            if let name = text(fields, 0) { names.insert(name) }
            status = sqlite3_step(fields)
        }
        guard status == SQLITE_DONE, names.isSuperset(of: ["id", "tokens_used", "model_provider"]) else { throw SourceError.incompatible }
        let milliseconds = names.contains("updated_at_ms")
        let time = milliseconds ? "updated_at_ms" : (names.contains("updated_at") ? "updated_at" : "NULL")
        let model = names.contains("model") ? "model" : "NULL"
        let query = try prepare("""
            SELECT id, tokens_used, \(time), \(model), model_provider FROM main.threads
            WHERE typeof(tokens_used)='integer' AND tokens_used>=0 AND typeof(id)='text' AND length(id)>0
            ORDER BY \(time) DESC, id ASC LIMIT ?
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_int64(query, 1, Int64(limit))
        var rows: [AISessionStat] = []
        status = sqlite3_step(query)
        while status == SQLITE_ROW {
            if let id = text(query, 0) {
                let date: Date? = sqlite3_column_type(query, 2) == SQLITE_INTEGER
                    ? Date(timeIntervalSince1970: Double(sqlite3_column_int64(query, 2)) / (milliseconds ? 1000 : 1)) : nil
                let backend = text(query, 4) ?? ""
                let canonical = AIProvider.normalized(backend.isEmpty ? nil : backend)
                rows.append(AISessionStat(agent: "Codex", provider: canonical.displayName,
                    canonicalProvider: canonical,
                    sessionID: id, totalTokens: sqlite3_column_int64(query, 1), updatedAt: date,
                    model: text(query, 3), tokenMetricLabel: "已记录 token", estimatedSessionCostUSD: nil))
            }
            status = sqlite3_step(query)
        }
        guard status == SQLITE_DONE else { throw SourceError.unreadable }
        return rows
    }

    // https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/session-format.md
    // No Pi process, plug-in, settings or parent session paths are opened.
    private struct PiHeader: Decodable { let type: String; let version: Int?; let id: String? }
    private struct PiEntry: Decodable {
        let type: String
        let id: String?
        let timestamp: String?
        let provider: String?
        let model: String?
        let usage: Usage?
        let message: Message?
        struct Message: Decodable { let role: String; let provider: String?; let model: String?; let usage: Usage? }
        struct Usage: Decodable {
            let input: Int64?, output: Int64?, cacheRead: Int64?, cacheWrite: Int64?, totalTokens: Int64?
            let cost: Cost?
            struct Cost: Decodable { let total: Double? }

            var total: Int64? {
                let parts = [input, output, cacheRead, cacheWrite]
                let present = parts.compactMap { $0 }
                if present.count != parts.count { return totalTokens.flatMap { $0 >= 0 ? $0 : nil } }
                var sum: Int64 = 0
                for n in present {
                    let (next, overflow) = sum.addingReportingOverflow(n)
                    guard n >= 0 && !overflow else { return nil }
                    sum = next
                }
                return sum
            }
        }
    }

    private static func piSession(_ url: URL) throws -> [AISessionStat]? {
        guard let file = try? FileHandle(forReadingFrom: url) else { throw SourceError.unreadable }
        defer { try? file.close() }
        let decoder = JSONDecoder()
        let head = try file.read(upToCount: 16 * 1024) ?? Data()
        guard let end = head.firstIndex(of: 10),
              let header = try? decoder.decode(PiHeader.self, from: head[..<end]),
              header.type == "session" else { return nil }
        guard let version = header.version, (1...3).contains(version),
              let sessionID = NativeAIUsage.label(header.id) else { throw SourceError.incompatible }
        try file.seek(toOffset: 0)
        let size = 8 * 1024 * 1024
        let bytes = try file.read(upToCount: size + 1) ?? Data()
        guard bytes.count <= size else { throw SourceError.oversized }
        let usageKey = Data(#""usage""#.utf8)
        var used = false, hasAllCosts = true
        var total: Int64 = 0, cost: Double = 0
        var ids = Set<String>(), models = Set<String>(), providers = Set<AIProvider>()
        var updated: Date?
        for line in bytes.split(separator: 10, omittingEmptySubsequences: false).dropFirst().dropLast() {
            guard line.range(of: usageKey) != nil, let entry = try? decoder.decode(PiEntry.self, from: line) else { continue }
            let metering: PiEntry.Usage?
            let rawProvider: String?
            let model: String?
            switch entry.type {
            case "message":
                guard let message = entry.message, ["assistant", "toolResult"].contains(message.role) else { continue }
                metering = message.usage
                rawProvider = message.provider
                model = message.model
            case "usage", "compaction", "branch_summary":
                metering = entry.usage
                rawProvider = entry.provider
                model = entry.model
            default: continue
            }
            guard let metering, let tokens = metering.total else { continue }
            if let id = entry.id, !ids.insert(id).inserted { continue }
            let (sum, overflow) = total.addingReportingOverflow(tokens)
            guard !overflow else { throw SourceError.incompatible }
            used = true
            total = sum
            if let amount = metering.cost?.total, amount.isFinite, amount >= 0, (cost + amount).isFinite {
                cost += amount
            } else { hasAllCosts = false }
            let canonical = AIProvider.normalized(rawProvider)
            if canonical != .unrecorded { providers.insert(canonical) }
            if let model = NativeAIUsage.label(model) { models.insert(model) }
            if let stamp = entry.timestamp,
               let time = (try? Date(stamp, strategy: .iso8601.time(includingFractionalSeconds: true))) ??
                          (try? Date(stamp, strategy: .iso8601)), time > (updated ?? .distantPast) { updated = time }
        }
        guard used else { return [] }
        let resolvedProvider: AIProvider
        if providers.count == 1, let single = providers.first {
            resolvedProvider = single
        } else if providers.count > 1 {
            let names = providers.map(\.displayName).sorted()
            resolvedProvider = .custom(names.joined(separator: ", "))
        } else {
            resolvedProvider = .unrecorded
        }
        return [.init(agent: "Pi", provider: resolvedProvider.displayName, canonicalProvider: resolvedProvider,
            sessionID: sessionID, totalTokens: total, updatedAt: updated,
            model: models.count == 1 ? models.first : nil,
            tokenMetricLabel: "会话已记录累计 token", estimatedSessionCostUSD: hasAllCosts ? cost : nil)]
    }

    private static func claudeRow(_ status: NativeAIUsage.ClaudeStatus) throws -> AISessionStat {
        let input = status.context_window.total_input_tokens, output = status.context_window.total_output_tokens
        let (sum, overflow) = input.addingReportingOverflow(output)
        guard !overflow, input >= 0, output >= 0 else { throw SourceError.incompatible }
        let cost = status.cost?.total_cost_usd.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        return AISessionStat(agent: "Claude Code", provider: "Anthropic", canonicalProvider: .anthropic,
            sessionID: status.session_id, totalTokens: sum,
            updatedAt: status.observed, model: NativeAIUsage.label(status.model?.id),
            tokenMetricLabel: "最近一次上下文 token", estimatedSessionCostUSD: cost)
    }
}
