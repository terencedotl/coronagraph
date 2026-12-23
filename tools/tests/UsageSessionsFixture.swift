// swiftc -swift-version 6 Coronagraph/AIUsageSnapshot.swift Coronagraph/UsageSessions.swift tools/tests/UsageSessionsFixture.swift -o /tmp/test-usage-sessions
import Foundation
import SQLite3

@main struct UsageSessionsFixture {
    static func check(_ condition: Bool, _ note: String) {
        precondition(condition, note)
    }
    static func reject(_ url: URL) throws {
        do { _ = try UsageSessions.read(from: url); fatalError("expected rejection") }
        catch is UsageSessions.SourceError {}
    }
    static func main() throws {
        let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        func db(_ name: String, _ sql: String) throws -> URL {
            let url = dir.appendingPathComponent(name)
            var handle: OpaquePointer?
            check(sqlite3_open(url.path, &handle) == SQLITE_OK, "test db")
            defer { sqlite3_close(handle) }
            check(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK, "fixture db")
            return url
        }
        let original = try db("fixture.sqlite", """
          CREATE TABLE threads (id TEXT PRIMARY KEY, tokens_used INTEGER, model_provider TEXT, updated_at INTEGER, title TEXT, model TEXT);
          INSERT INTO threads VALUES('first',100,'test-a',100,'private title','model-a'),('last',201,'test-b',300,'private title','model-b'),('weird',-8,'test-a',400,'unused',NULL),('unknown',NULL,'test-a',500,'unused',NULL);
          """)
        let before = try Data(contentsOf: original)
        let rows = try UsageSessions.read(from: original)
        check(rows.map(\.sessionID) == ["last", "first"], "order and invalid rows")
        let r = rows[0]
        check(r.totalTokens == 201 && r.agent == "Codex" && r.provider == "test-b" && r.id == "Codex:custom:test-b:last" && r.updatedAt == Date(timeIntervalSince1970:300), "codex agent/provider separation and seconds")
        check(r.model == "model-b" && r.estimatedSessionCostUSD == nil, "codex metadata")
        check(try UsageSessions.read(from: original, limit: 1).count == 1, "limit")
        check(try Data(contentsOf: original) == before, "source was mutated")
        let ms = try db("ms.db", "CREATE TABLE threads (id TEXT, tokens_used INTEGER, updated_at_ms INTEGER, model_provider TEXT); INSERT INTO threads VALUES('thread',8,12345,'openai');")
        let d = try UsageSessions.read(from: ms)[0].updatedAt!
        check(abs(d.timeIntervalSince1970 - 12.345) < 0.001, "ms format")
        let wrong = try db("wrong.db", "CREATE TABLE other (value INTEGER);")
        try reject(wrong)
        let view = try db("view.db", "CREATE VIEW threads AS SELECT 'fake' AS id, 3 AS tokens_used, 'openai' AS model_provider;")
        try reject(view)
        let json = dir.appendingPathComponent("usage.json")
        let status = #"{"session_id":"unit","context_window":{"total_input_tokens":12,"total_output_tokens":3},"cost":{"total_cost_usd":0.75},"model":{"id":"test"},"transcript_path":"/must/not/follow"}"#
        try Data(status.utf8).write(to: json)
        let claude = try UsageSessions.read(from: json)[0]
        check(claude.totalTokens == 15 && claude.tokenMetricLabel == "最近一次上下文 token" && claude.estimatedSessionCostUSD == 0.75, "Claude is context, not session total")
        try Data("{\"format\":\"coronagraph.claude-status.v1\",\"sessions\":[\(status)]}".utf8).write(to: json)
        check(try UsageSessions.read(from: json) == [claude], "batch")
        try Data("{\"format\":\"coronagraph.claude-status.v1\",\"sessions\":[\(status),\(status)]}".utf8).write(to: json)
        try reject(json)
        try Data(#"{"session_id":"x","context_window":{}}"#.utf8).write(to: json)
        try reject(json)
        try Data(repeating: 32, count: 8 * 1024 * 1024 + 1).write(to: json)
        try reject(json)
        print("PASS: fixture-only SQLite and Claude status-line schema, accounting semantics, limits and read-only integrity")
    }
}
