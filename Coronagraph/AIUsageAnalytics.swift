import CryptoKit
import Foundation

/// Supported display currencies for AI usage equivalent-cost conversion.
/// Non-USD rates use live/cached Frankfurter values with bundled static reference fallback.
enum AICurrency: String, CaseIterable, Identifiable, Sendable {
    case usd = "USD"
    case cny = "CNY"
    case eur = "EUR"
    case jpy = "JPY"
    case gbp = "GBP"

    static let defaultCurrency: Self = .usd
    static let nonUSD: [Self] = allCases.filter { $0 != .usd }
    static let storageKey = "aiUsageDisplayCurrency"
    static let referenceRateDate = "2026-12-19"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .usd: "$"
        case .cny: "¥"
        case .eur: "€"
        case .jpy: "¥"
        case .gbp: "£"
        }
    }

    var pickerLabel: String {
        "\(rawValue) (\(symbol))"
    }

    /// Static reference exchange rate from 1 USD to this currency.
    var usdToCurrencyRate: Double {
        switch self {
        case .usd: 1.0
        case .cny: 7.25
        case .eur: 0.92
        case .jpy: 154.0
        case .gbp: 0.79
        }
    }

    var rateText: String {
        if self == .jpy {
            return String(format: "%.0f", usdToCurrencyRate)
        }
        return String(format: "%.2f", usdToCurrencyRate)
    }

    func rate(in snapshot: FXRateSnapshot?) -> Double {
        guard self != .usd else { return 1.0 }
        return snapshot?.rate(for: self) ?? usdToCurrencyRate
    }

    func rateText(in snapshot: FXRateSnapshot?) -> String {
        let value = rate(in: snapshot)
        let fraction: ClosedRange<Int> = self == .jpy ? 0...2 : 2...4
        return value.formatted(
            .number
                .locale(Locale(identifier: "en_US_POSIX"))
                .grouping(.never)
                .precision(.fractionLength(fraction))
        )
    }

    static func restored(from defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? defaultCurrency
    }

    func persist(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.storageKey)
    }

    func convert(usd: Double) -> Double {
        guard usd.isFinite, usd >= 0 else { return 0 }
        return usd * usdToCurrencyRate
    }

    func convert(usd: Double, using snapshot: FXRateSnapshot?) -> Double {
        guard usd.isFinite, usd >= 0 else { return 0 }
        return usd * rate(in: snapshot)
    }

    func format(usd: Double?, locale: Locale = .current) -> String {
        format(usd: usd, using: nil, locale: locale)
    }

    func format(usd: Double?, using snapshot: FXRateSnapshot?, locale: Locale = .current) -> String {
        guard let usd, usd.isFinite, usd >= 0 else { return "—" }
        let amount = convert(usd: usd, using: snapshot)
        let style = FloatingPointFormatStyle<Double>.Currency(code: rawValue, locale: locale)
        if self == .jpy {
            return amount.formatted(style.precision(.fractionLength(amount < 10 ? 0...2 : 0...0)))
        }
        let precision: ClosedRange<Int> = amount >= 1 ? 2...2 : 2...4
        return amount.formatted(style.precision(.fractionLength(precision)))
    }
}

/// Automatic refresh cadence for USD-based FX rates.
enum FXRefreshSchedule: String, CaseIterable, Identifiable, Sendable {
    case daily = "daily"
    case weekly = "weekly"

    static let defaultSchedule: Self = .daily
    static let storageKey = "aiUsageFXRefreshSchedule"

    var id: Self { self }

    var ttl: TimeInterval {
        switch self {
        case .daily: 86_400
        case .weekly: 7 * 86_400
        }
    }

    static func restored(from defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? defaultSchedule
    }

    func persist(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.storageKey)
    }
}

/// Immutable snapshot of USD exchange rates and their provenance.
struct FXRateSnapshot: Codable, Equatable, Sendable {
    let base: String
    let rates: [String: Double]
    let source: String
    let rateDate: String
    let fetchedAt: Date?
    let isStaticFallback: Bool

    static let staticFallback = FXRateSnapshot(
        base: AICurrency.usd.rawValue,
        rates: Dictionary(uniqueKeysWithValues: AICurrency.allCases.map { ($0.rawValue, $0.usdToCurrencyRate) }),
        source: "Static Reference",
        rateDate: AICurrency.referenceRateDate,
        fetchedAt: nil,
        isStaticFallback: true
    )

    func rate(for currency: AICurrency) -> Double? {
        if currency == .usd { return 1.0 }
        guard let value = rates[currency.rawValue], value.isFinite, value > 0, value < 1_000_000 else {
            return nil
        }
        return value
    }

    var hasAllSupportedRates: Bool {
        base == AICurrency.usd.rawValue && AICurrency.nonUSD.allSatisfy { rate(for: $0) != nil }
    }
}

/// Persisted cache of fetched FX rates and recent failure timestamps for backoff.
struct FXRateCache: Codable, Equatable, Sendable {
    static let storageKey = "aiUsageFXRateCache"

    var snapshot: FXRateSnapshot?
    var lastFailureAt: Date?
    var lastFailureReason: String?

    init(snapshot: FXRateSnapshot? = nil, lastFailureAt: Date? = nil, lastFailureReason: String? = nil) {
        self.snapshot = snapshot
        self.lastFailureAt = lastFailureAt
        self.lastFailureReason = lastFailureReason
    }

    static func load(from defaults: UserDefaults = .standard) -> FXRateCache {
        guard let data = defaults.data(forKey: storageKey),
              var decoded = try? JSONDecoder().decode(FXRateCache.self, from: data) else {
            return FXRateCache()
        }
        if let cached = decoded.snapshot, (!cached.hasAllSupportedRates || cached.isStaticFallback || cached.fetchedAt == nil) {
            decoded.snapshot = nil
        }
        return decoded
    }

    func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    var effectiveSnapshot: FXRateSnapshot {
        snapshot ?? .staticFallback
    }

    func isExpired(for schedule: FXRefreshSchedule, now: Date) -> Bool {
        guard let fetchedAt = snapshot?.fetchedAt else { return true }
        let age = now.timeIntervalSince(fetchedAt)
        return age >= schedule.ttl || age < -86_400
    }

    func isInFailureCooldown(now: Date, cooldown: TimeInterval) -> Bool {
        guard let lastFailureAt, cooldown > 0 else { return false }
        let elapsed = now.timeIntervalSince(lastFailureAt)
        return elapsed >= 0 && elapsed < cooldown
    }
}

/// Effective FX snapshot together with fetch health metadata for UI disclosure.
struct FXRateStatus: Equatable, Sendable {
    let snapshot: FXRateSnapshot
    let lastFetchFailed: Bool
    let isStaleCache: Bool

    static let initialFallback = FXRateStatus(snapshot: .staticFallback, lastFetchFailed: false, isStaleCache: false)
}

/// Fetches, validates, coalesces, and caches USD exchange rates from Frankfurter v2.
actor FXRateService {
    static let shared = FXRateService()
    static let endpoint = URL(string: "https://api.frankfurter.dev/v2/rates?base=USD&quotes=CNY,EUR,JPY,GBP")!
    static let sourceName = "Frankfurter"
    static let defaultFailureCooldown: TimeInterval = 300

    enum FetchError: Error, Equatable, Sendable {
        case httpStatus(Int)
        case oversized
        case invalidPayload
    }

    private struct Quote: Decodable {
        let date: String
        let base: String
        let quote: String
        let rate: Double
    }

    private let session: URLSession
    private let defaultsSuiteName: String?
    private let failureCooldown: TimeInterval
    private let now: @Sendable () -> Date
    private var inFlightTask: Task<FXRateStatus, Never>?

    init(session: URLSession = FXRateService.makeDefaultSession(),
         defaultsSuiteName: String? = nil,
         failureCooldown: TimeInterval = FXRateService.defaultFailureCooldown,
         now: @escaping @Sendable () -> Date = { .now }) {
        self.session = session
        self.defaultsSuiteName = defaultsSuiteName
        self.failureCooldown = failureCooldown
        self.now = now
    }

    private var defaults: UserDefaults {
        defaultsSuiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    static func makeDefaultSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.waitsForConnectivity = false
        configuration.httpAdditionalHeaders = ["Accept": "application/json"]
        return URLSession(configuration: configuration)
    }

    static func parseFrankfurterV2(_ data: Data, fetchedAt: Date) throws -> FXRateSnapshot {
        guard data.count <= 256 * 1024 else { throw FetchError.oversized }
        let items: [Quote]
        do {
            items = try JSONDecoder().decode([Quote].self, from: data)
        } catch {
            throw FetchError.invalidPayload
        }
        guard !items.isEmpty else { throw FetchError.invalidPayload }

        var rates: [String: Double] = [AICurrency.usd.rawValue: 1.0]
        var dates: [String] = []
        let supported = Set(AICurrency.nonUSD.map(\.rawValue))

        for item in items {
            let quote = item.quote.uppercased()
            guard supported.contains(quote) else { continue }
            guard item.base.uppercased() == AICurrency.usd.rawValue,
                  item.rate.isFinite, item.rate > 0, item.rate < 1_000_000 else {
                throw FetchError.invalidPayload
            }
            let trimmedDate = item.date.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidRateDate(trimmedDate) else {
                throw FetchError.invalidPayload
            }
            rates[quote] = item.rate
            dates.append(trimmedDate)
        }

        guard let latestDate = dates.max() else {
            throw FetchError.invalidPayload
        }
        let snapshot = FXRateSnapshot(
            base: AICurrency.usd.rawValue,
            rates: rates,
            source: sourceName,
            rateDate: latestDate,
            fetchedAt: fetchedAt,
            isStaticFallback: false
        )
        guard snapshot.hasAllSupportedRates else {
            throw FetchError.invalidPayload
        }
        return snapshot
    }

    private static func isValidRateDate(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45 else { return false }
        for (index, byte) in bytes.enumerated() where index != 4 && index != 7 {
            guard byte >= 48 && byte <= 57 else { return false }
        }
        return true
    }

    func cachedStatus(schedule: FXRefreshSchedule) -> FXRateStatus {
        let cache = FXRateCache.load(from: defaults)
        let expired = cache.snapshot != nil && cache.isExpired(for: schedule, now: now())
        return FXRateStatus(
            snapshot: cache.effectiveSnapshot,
            lastFetchFailed: cache.lastFailureAt != nil,
            isStaleCache: expired
        )
    }

    func refreshIfNeeded(currency: AICurrency, schedule: FXRefreshSchedule, force: Bool = false) async -> FXRateStatus {
        let cache = FXRateCache.load(from: defaults)
        let currentNow = now()
        if !force {
            if currency == .usd {
                return FXRateStatus(snapshot: cache.effectiveSnapshot, lastFetchFailed: false, isStaleCache: false)
            }
            if !cache.isExpired(for: schedule, now: currentNow) {
                return FXRateStatus(snapshot: cache.effectiveSnapshot, lastFetchFailed: false, isStaleCache: false)
            }
            if cache.isInFailureCooldown(now: currentNow, cooldown: failureCooldown) {
                let stale = cache.snapshot != nil && cache.isExpired(for: schedule, now: currentNow)
                return FXRateStatus(snapshot: cache.effectiveSnapshot, lastFetchFailed: true, isStaleCache: stale)
            }
        }
        if let inFlightTask {
            return await inFlightTask.value
        }
        let task = Task<FXRateStatus, Never> {
            await self.performFetch(schedule: schedule)
        }
        inFlightTask = task
        let status = await task.value
        inFlightTask = nil
        return status
    }

    private func performFetch(schedule: FXRefreshSchedule) async -> FXRateStatus {
        let currentNow = now()
        var request = URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw FetchError.invalidPayload
            }
            guard (200...299).contains(http.statusCode) else {
                throw FetchError.httpStatus(http.statusCode)
            }
            let parsed = try Self.parseFrankfurterV2(data, fetchedAt: currentNow)
            var cache = FXRateCache.load(from: defaults)
            cache.snapshot = parsed
            cache.lastFailureAt = nil
            cache.lastFailureReason = nil
            cache.save(to: defaults)
            return FXRateStatus(snapshot: parsed, lastFetchFailed: false, isStaleCache: false)
        } catch {
            var cache = FXRateCache.load(from: defaults)
            cache.lastFailureAt = currentNow
            cache.lastFailureReason = reasonCode(error)
            cache.save(to: defaults)
            let stale = cache.snapshot != nil && cache.isExpired(for: schedule, now: currentNow)
            return FXRateStatus(snapshot: cache.effectiveSnapshot, lastFetchFailed: true, isStaleCache: stale)
        }
    }

    private func reasonCode(_ error: Error) -> String {
        switch error {
        case FetchError.httpStatus(let code): "http_\(code)"
        case FetchError.oversized: "oversized"
        case FetchError.invalidPayload: "invalid_payload"
        default: "network_error"
        }
    }
}

/// Shared compact token formatter using uppercase ASCII `K` / `M` / `B` / `T` tiers.
enum TokenFormatting {
    private static let tiers: [(divisor: Double, suffix: String)] = [
        (1_000, "K"),
        (1_000_000, "M"),
        (1_000_000_000, "B"),
        (1_000_000_000_000, "T")
    ]

    /// Formats a token count using the highest appropriate compact tier without `1000K`-style rollover.
    ///
    /// - Parameter count: Raw token count.
    /// - Returns: Compact ASCII string such as `"842"`, `"145K"`, `"6.1M"`, or `"1.2B"`.
    static func compact(_ count: Int64) -> String {
        let sign = count < 0 ? "-" : ""
        let magnitude = count.magnitude
        if magnitude < 1_000 {
            return sign + String(magnitude)
        }
        let value = Double(magnitude)
        var tierIndex = 0
        for (index, tier) in tiers.enumerated() {
            if value >= tier.divisor {
                tierIndex = index
            }
        }
        var scaled = value / tiers[tierIndex].divisor
        var rounded = scaled < 100 ? (scaled * 10).rounded() / 10 : scaled.rounded()
        while rounded >= 1_000, tierIndex + 1 < tiers.count {
            tierIndex += 1
            scaled = 1.0
            rounded = 1.0
        }
        let numberText: String
        if rounded == rounded.rounded(.towardZero), rounded < Double(Int64.max) {
            numberText = String(Int64(rounded))
        } else {
            numberText = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), rounded)
        }
        return sign + numberText + tiers[tierIndex].suffix
    }

    /// Formats the token total for a group of records, or `"—"` when all records are unmetered.
    ///
    /// - Parameter totals: Aggregated usage totals.
    /// - Returns: Compact token string or `"—"` if no metered records exist.
    static func compact(_ totals: AIUsageAnalytics.Totals) -> String {
        totals.recordCount > totals.unmeteredRecords ? compact(totals.tokens) : "—"
    }

    /// Formats an exact grouped integer count for tooltips and accessibility descriptions.
    ///
    /// - Parameters:
    ///   - count: Raw token count.
    ///   - locale: Locale used for grouping separators.
    /// - Returns: Localized exact integer string.
    static func exact(_ count: Int64, locale: Locale = .current) -> String {
        count.formatted(.number.locale(locale))
    }
}

/// Sort options for provider and session usage breakdowns.
enum AIUsageSortOrder: String, CaseIterable, Identifiable, Sendable {
    case tokens, cost, recent

    var id: Self { self }

    func sort(_ groups: [AIUsageAnalytics.Group]) -> [AIUsageAnalytics.Group] {
        groups.sorted { lhs, rhs in
            switch self {
            case .tokens:
                if lhs.totals.tokens != rhs.totals.tokens { return lhs.totals.tokens > rhs.totals.tokens }
                return lhs.id < rhs.id
            case .cost:
                let a = lhs.totals.estimatedUSD ?? -1
                let b = rhs.totals.estimatedUSD ?? -1
                if a != b { return a > b }
                if lhs.totals.tokens != rhs.totals.tokens { return lhs.totals.tokens > rhs.totals.tokens }
                return lhs.id < rhs.id
            case .recent:
                let a = lhs.lastActiveAt ?? .distantPast
                let b = rhs.lastActiveAt ?? .distantPast
                if a != b { return a > b }
                if lhs.totals.tokens != rhs.totals.tokens { return lhs.totals.tokens > rhs.totals.tokens }
                return lhs.id < rhs.id
            }
        }
    }
}

enum AIUsageAnalytics {
    struct Counts: Sendable, Equatable {
        var input: Int64 = 0       // Uncached input only.
        var cached: Int64 = 0      // Cache hits.
        var write: Int64 = 0       // Cache writes if the source reports them separately.
        var output: Int64 = 0      // Reasoning is a subset of output, not extra tokens.
        var reasoning: Int64 = 0
        var other: Int64 = 0       // Source total without a classified breakdown, never list-priced.

        var total: Int64 { [input, cached, write, output, other].reduce(0, AIUsageAnalytics.plus) }
    }

    struct Record: Sendable {
        var id: String
        var at: Date
        var agent: String
        var provider: String
        var canonicalProvider: AIProvider
        var billingMode: AIBillingMode
        var rawProvider: String?
        var model: String?
        var project: String?
        var projectID: String?
        var sessionID: String
        var tier: String?
        var counts: Counts?
        var sourceEstimatedUSD: Double?
        var listPriceUSD: Double?
        var nativeIdentity: String?

        init(id: String, at: Date, agent: String, provider: String,
             canonicalProvider: AIProvider? = nil, billingMode: AIBillingMode? = nil,
             rawProvider: String? = nil, model: String? = nil, project: String? = nil,
             projectID: String? = nil, sessionID: String, tier: String? = nil,
             counts: Counts? = nil, sourceEstimatedUSD: Double? = nil,
             listPriceUSD: Double? = nil, nativeIdentity: String? = nil) {
            let sourceProvider = rawProvider ?? provider
            let resolvedProvider = canonicalProvider ?? AIProvider.normalized(sourceProvider)
            let resolvedBilling = billingMode ?? AIProvider.billingMode(agent: agent, rawProvider: sourceProvider)
            self.id = id
            self.at = at
            self.agent = agent
            self.provider = resolvedProvider.displayName
            self.canonicalProvider = resolvedProvider
            self.billingMode = resolvedBilling
            self.rawProvider = sourceProvider
            self.model = model
            self.project = project
            self.projectID = projectID
            self.sessionID = sessionID
            self.tier = tier
            self.counts = counts
            self.sourceEstimatedUSD = sourceEstimatedUSD
            self.listPriceUSD = listPriceUSD
            self.nativeIdentity = nativeIdentity
        }
    }

    struct Totals: Sendable {
        var tokens: Int64 = 0
        var inputTokens: Int64 = 0
        var cachedInputTokens: Int64 = 0
        var cacheWriteTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var reasoningTokens: Int64 = 0
        var unclassifiedTokens: Int64 = 0
        var recordCount: Int = 0
        var pricedRecords: Int = 0
        var unpricedRecords: Int = 0
        var unmeteredRecords: Int = 0
        var estimatedUSD: Double? = nil
        var sourceEstimatedUSD: Double? = nil
        var listPriceUSD: Double? = nil

        mutating func add(_ row: Record) {
            recordCount += 1
            if let c = row.counts {
                tokens = AIUsageAnalytics.plus(tokens, c.total)
                inputTokens = AIUsageAnalytics.plus(inputTokens, c.input)
                cachedInputTokens = AIUsageAnalytics.plus(cachedInputTokens, c.cached)
                cacheWriteTokens = AIUsageAnalytics.plus(cacheWriteTokens, c.write)
                outputTokens = AIUsageAnalytics.plus(outputTokens, c.output)
                reasoningTokens = AIUsageAnalytics.plus(reasoningTokens, c.reasoning)
                unclassifiedTokens = AIUsageAnalytics.plus(unclassifiedTokens, c.other)
            } else { unmeteredRecords += 1 }
            // Each row uses at most one cost basis, even if the source reported both.
            if let usd = AIUsageAnalytics.usableUSD(row.sourceEstimatedUSD) {
                pricedRecords += 1
                sourceEstimatedUSD = (sourceEstimatedUSD ?? 0) + usd
                estimatedUSD = (estimatedUSD ?? 0) + usd
            } else if let usd = AIUsageAnalytics.usableUSD(row.listPriceUSD) {
                pricedRecords += 1
                listPriceUSD = (listPriceUSD ?? 0) + usd
                estimatedUSD = (estimatedUSD ?? 0) + usd
            } else if row.counts != nil { unpricedRecords += 1 }
        }
    }

    struct CostBucket: Identifiable, Sendable {
        var id: DateInterval { interval }
        let interval: DateInterval
        let totals: Totals
        let segment: Int

        var midpoint: Date { interval.start.addingTimeInterval(interval.duration / 2) }

        static func slot(at date: Date, in hour: DateInterval, minutes: Int) -> DateInterval {
            // Anchor to the actual local hour so repeated clock hours stay distinct.
            let span = TimeInterval(minutes * 60)
            let offset = floor(date.timeIntervalSince(hour.start) / span) * span
            return DateInterval(start: hour.start.addingTimeInterval(offset), duration: span)
        }
    }
    struct Group: Identifiable, Sendable {
        let id: String
        let label: String
        var agent: String? = nil
        var provider: String? = nil
        var canonicalProvider: AIProvider? = nil
        var billingMode: AIBillingMode? = nil
        var model: String? = nil
        var project: String? = nil
        var sessionID: String? = nil
        var tier: String? = nil
        var lastActiveAt: Date? = nil
        var models: [String] = []
        var agents: [String] = []
        var billingModes: [AIBillingMode] = []
        var totals: Totals = .init()
    }
    struct QuotaWindowPeriod: Identifiable, Sendable {
        let id: String
        let offset: Int
        let start: Date
        let end: Date
        let totals: Totals
        let isPartial: Bool
        let currentQuota: AIUsageSnapshot.Window?
    }

    struct ProviderWindowHistory: Identifiable, Sendable {
        let id: String
        let provider: AIProvider
        let providerName: String
        let windowLabel: String
        let contributingAgents: [String]
        let periods: [QuotaWindowPeriod]
    }

    struct Report: Sendable {
        let generatedAt: Date
        let summary: Totals
        let daily: [CostBucket]
        let hourly: [CostBucket]
        let quarterHourly: [CostBucket]
        let fiveMinute: [CostBucket]
        let byProvider: [Group]
        let byModel: [Group]
        let byProject: [Group]
        let bySession: [Group]
        let coverageDays: Int
        let partial: Bool
        var byAgent: [Group] = []
        var byTier: [Group] = []
        var bySessionModel: [Group] = []
        var priorSummary: Totals = .init()
        var priorCoverageDays: Int = 0
        var historyStart: Date = .distantPast
        /// Only normalized metering rows; contains no transcript text, path, title or account.
        fileprivate var history: [Record] = []

        func estimate(from start: Date, to end: Date, agent: String? = nil, model: String? = nil) -> Totals {
            guard end > start else { return .init() }
            return history.reduce(into: Totals()) { totals, row in
                if row.at >= start, row.at < end, agent == nil || row.agent == agent,
                   model == nil || row.model == model { totals.add(row) }
            }
        }

        /// Aggregates normalized usage within `[start, end)` scoped to a canonical provider across all agents.
        ///
        /// - Parameters:
        ///   - start: Inclusive start timestamp.
        ///   - end: Exclusive end timestamp.
        ///   - provider: Canonical provider identity.
        ///   - billingMode: Optional billing mode filter (for example, `.subscription`).
        ///   - model: Optional model name filter.
        /// - Returns: Aggregated usage totals matching the filter.
        func estimate(from start: Date, to end: Date, provider: AIProvider,
                      billingMode: AIBillingMode? = nil, model: String? = nil) -> Totals {
            guard end > start else { return .init() }
            return history.reduce(into: Totals()) { totals, row in
                if row.at >= start, row.at < end,
                   row.canonicalProvider == provider,
                   billingMode == nil || row.billingMode == billingMode,
                   model == nil || row.model == model {
                    totals.add(row)
                }
            }
        }

        /// Returns sorted agent names contributing records matching the given window filter.
        ///
        /// - Parameters:
        ///   - start: Inclusive start timestamp.
        ///   - end: Exclusive end timestamp.
        ///   - provider: Canonical provider identity.
        ///   - billingMode: Optional billing mode filter.
        /// - Returns: Sorted distinct agent names.
        func contributingAgents(from start: Date, to end: Date, provider: AIProvider,
                                billingMode: AIBillingMode? = nil) -> [String] {
            guard end > start else { return [] }
            var names = Set<String>()
            for row in history where row.at >= start && row.at < end
                && row.canonicalProvider == provider
                && (billingMode == nil || row.billingMode == billingMode) {
                names.insert(row.agent)
            }
            return names.sorted()
        }

        /// Returns aggregated totals for the calendar day of `generatedAt` up to `generatedAt`.
        ///
        /// - Parameter calendar: Calendar defining the start of the current day.
        /// - Returns: Aggregated usage totals recorded today.
        func todayTotals(calendar: Calendar = .current) -> Totals {
            let dayStart = calendar.startOfDay(for: generatedAt)
            return history.reduce(into: Totals()) { totals, row in
                if row.at >= dayStart, row.at <= generatedAt {
                    totals.add(row)
                }
            }
        }

        func costBucket(for period: DateInterval) -> CostBucket? {
            let buckets = switch period.duration {
            case 300: fiveMinute
            case 900: quarterHourly
            case 3600: hourly
            default: daily
            }
            return buckets.first { $0.interval == period }
        }

        /// Groups the selected interval by provider and model, excluding the next bucket's start.
        func modelBreakdown(in interval: DateInterval) -> [Group] {
            var groups: [String: Group] = [:]
            for row in history where row.at >= interval.start && row.at < interval.end {
                let id = row.canonicalProvider.id + "|" + (row.model ?? "?")
                var group = groups[id] ?? .init(
                    id: id,
                    label: row.model ?? "未记录模型",
                    provider: row.canonicalProvider.displayName,
                    canonicalProvider: row.canonicalProvider,
                    model: row.model
                )
                group.totals.add(row)
                if let existing = group.lastActiveAt {
                    if row.at > existing { group.lastActiveAt = row.at }
                } else {
                    group.lastActiveAt = row.at
                }
                if let model = row.model, !group.models.contains(model) {
                    group.models.append(model)
                    group.models.sort()
                }
                if !group.agents.contains(row.agent) {
                    group.agents.append(row.agent)
                    group.agents.sort()
                }
                if !group.billingModes.contains(row.billingMode) {
                    group.billingModes.append(row.billingMode)
                    group.billingModes.sort { $0.sortRank < $1.sortRank }
                }
                groups[id] = group
            }
            return groups.values.sorted { lhs, rhs in
                let a = lhs.totals.estimatedUSD ?? -1
                let b = rhs.totals.estimatedUSD ?? -1
                if a != b { return a > b }
                if lhs.totals.tokens != rhs.totals.tokens { return lhs.totals.tokens > rhs.totals.tokens }
                return lhs.id < rhs.id
            }
        }

        /// Computes recent quota window totals for subscription providers across all contributing agents.
        ///
        /// Excludes `.api` and `.unknown` billing channels so non-subscription calls never inflate subscription windows.
        /// Omits `.antigravity` because its buckets are split by model group and lack a native full local ledger.
        ///
        /// - Parameters:
        ///   - quota: Discovery report providing live or last-known quota window reset boundaries.
        ///   - windowCount: Maximum number of consecutive windows to compute backward from the active window.
        /// - Returns: Window histories containing only real observed subscription records within retained history bounds.
        func recentQuotaWindows(using quota: AIAgentDiscovery.Report, windowCount: Int = 3) -> [ProviderWindowHistory] {
            guard windowCount > 0 else { return [] }
            return quota.subscriptionQuotaGroups.compactMap { group in
                guard group.probeAgent != nil, group.provider != .antigravity else { return nil }
                let primaryBucket: AIUsageSnapshot.Provider?
                switch group.provider {
                case .openAI:
                    primaryBucket = group.buckets.first(where: { $0.id == "codex" })
                        ?? (group.buckets.count == 1 ? group.buckets.first : nil)
                case .anthropic:
                    primaryBucket = group.buckets.count == 1 ? group.buckets.first : nil
                default:
                    primaryBucket = group.buckets.count == 1 ? group.buckets.first : nil
                }
                guard let bucket = primaryBucket else { return nil }
                let eligible = bucket.windows.filter { window in
                    guard let minutes = window.minutes, minutes > 0, let reset = window.resets, reset > generatedAt else {
                        return false
                    }
                    return true
                }
                let selected = eligible.first(where: { $0.minutes == 10_080 }) ?? eligible.max(by: {
                    ($0.minutes ?? 0) < ($1.minutes ?? 0)
                })
                guard let window = selected, let minutes = window.minutes, let reset = window.resets else { return nil }
                let duration = Double(minutes) * 60
                var periods: [QuotaWindowPeriod] = []
                var agents = Set<String>()
                for offset in 0..<windowCount {
                    let windowEnd = reset.addingTimeInterval(-Double(offset) * duration)
                    let windowStart = windowEnd.addingTimeInterval(-duration)
                    guard windowStart < generatedAt, windowStart >= historyStart else { continue }
                    let effectiveEnd = min(windowEnd, generatedAt)
                    let totals = estimate(from: windowStart, to: effectiveEnd, provider: group.provider, billingMode: .subscription)
                    agents.formUnion(contributingAgents(from: windowStart, to: effectiveEnd, provider: group.provider, billingMode: .subscription))
                    let isPartial = partial || totals.unpricedRecords > 0
                    periods.append(.init(
                        id: group.id + ":" + window.id + ":\(offset)",
                        offset: offset,
                        start: windowStart,
                        end: windowEnd,
                        totals: totals,
                        isPartial: isPartial,
                        currentQuota: offset == 0 ? window : nil
                    ))
                }
                guard !periods.isEmpty, periods.contains(where: { $0.totals.recordCount > 0 }) else { return nil }
                return ProviderWindowHistory(
                    id: group.id + ":" + window.id,
                    provider: group.provider,
                    providerName: group.provider.displayName,
                    windowLabel: window.label,
                    contributingAgents: agents.sorted(),
                    periods: periods
                )
            }
        }
    }

    static func makeReport(_ records: [Record], days: Int = 30, now: Date = .now,
                           calendar: Calendar = .current, partial: Bool = false) -> Report {
        let days = max(1, min(days, 90)), today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: 1 - days, to: today) ?? today
        let prior = calendar.date(byAdding: .day, value: -days, to: start) ?? start
        // Retain three full weekly windows even when charting a shorter range.
        let quotaHistory = calendar.date(byAdding: .day, value: -21, to: today) ?? today
        let historyFrom = min(prior, quotaHistory)
        var daily: [DateInterval: Totals] = [:], hourly: [DateInterval: Totals] = [:]
        var quarterHourly: [DateInterval: Totals] = [:], fiveMinute: [DateInterval: Totals] = [:]
        var summary = Totals(), previous = Totals(), previousDays = Set<Date>()
        var p: [String: Group] = [:], ag: [String: Group] = [:], m: [String: Group] = [:], j: [String: Group] = [:]
        var s: [String: Group] = [:], t: [String: Group] = [:], sm: [String: Group] = [:]
        // An API response can occur in both a fork and archive, or in several streamed content blocks.
        var unique: [String: Record] = [:]
        for row in records where row.at >= historyFrom && row.at <= now {
            let key = row.nativeIdentity ?? row.agent + "\u{1F}" + row.id
            if let old = unique[key] {
                let a = old.counts?.total ?? -1, b = row.counts?.total ?? -1
                if a > b { continue }
                if a == b {
                    // Prefer native accounting over mirrored Pi events (only when a canonical vendor ID agrees).
                    if old.agent != "Pi" && row.agent == "Pi" { continue }
                    if old.agent == row.agent, old.at <= row.at { continue }
                }
            }
            unique[key] = row
        }
        for row in unique.values where row.at >= prior {
            if row.at < start {
                previous.add(row)
                if row.counts != nil { previousDays.insert(calendar.startOfDay(for: row.at)) }
                continue
            }
            summary.add(row)
            if let day = calendar.dateInterval(of: .day, for: row.at) {
                daily[day, default: Totals()].add(row)
            }
            if let hour = calendar.dateInterval(of: .hour, for: row.at) {
                hourly[hour, default: Totals()].add(row)
                quarterHourly[CostBucket.slot(at: row.at, in: hour, minutes: 15), default: Totals()].add(row)
                fiveMinute[CostBucket.slot(at: row.at, in: hour, minutes: 5), default: Totals()].add(row)
            }
            let canonical = row.canonicalProvider
            let provider = canonical.displayName
            let model = row.model, project = row.project, session = row.sessionID, tier = row.tier
            let pKey = canonical.id
            let modelKey = pKey + "|" + (model ?? "?") + "|" + (tier ?? "?")
            func put(_ target: inout [String: Group], _ id: String, _ label: String,
                     agent: String? = nil, billingMode: AIBillingMode? = nil,
                     model: String? = nil, project: String? = nil, session: String? = nil, tier: String? = nil) {
                var group = target[id] ?? .init(
                    id: id,
                    label: label,
                    agent: agent,
                    provider: provider,
                    canonicalProvider: canonical,
                    billingMode: billingMode,
                    model: model,
                    project: project,
                    sessionID: session,
                    tier: tier
                )
                group.totals.add(row)
                if let existing = group.lastActiveAt {
                    if row.at > existing { group.lastActiveAt = row.at }
                } else {
                    group.lastActiveAt = row.at
                }
                if let m = row.model, !group.models.contains(m) {
                    group.models.append(m)
                    group.models.sort()
                }
                if !group.agents.contains(row.agent) {
                    group.agents.append(row.agent)
                    group.agents.sort()
                }
                if !group.billingModes.contains(row.billingMode) {
                    group.billingModes.append(row.billingMode)
                    group.billingModes.sort { $0.sortRank < $1.sortRank }
                }
                if group.billingModes.count == 1 {
                    group.billingMode = group.billingModes.first
                }
                if group.project == nil, let proj = project {
                    group.project = proj
                }
                target[id] = group
            }
            put(&p, pKey, provider)
            put(&ag, pKey + "|" + row.agent + "|" + row.billingMode.rawValue, row.agent,
                agent: row.agent, billingMode: row.billingMode)
            put(&m, modelKey, model ?? "未记录模型", model: model, tier: tier)
            put(&j, pKey + "|" + (row.projectID ?? "?"), project ?? "未记录项目", project: project)
            put(&s, pKey + "|" + row.agent + "|" + session, session,
                agent: row.agent, project: project, session: session)
            put(&t, pKey + "|" + (tier ?? "?"), tier ?? "未记录速度", tier: tier)
            put(&sm, modelKey + "|" + row.agent + "|" + session, session,
                agent: row.agent, model: model, project: project, session: session, tier: tier)
        }
        for key in s.keys {
            if let list = s[key]?.models {
                s[key]?.model = list.count == 1 ? list.first : nil
            }
        }
        func buckets(_ totals: [DateInterval: Totals]) -> [CostBucket] {
            var segment = 0
            var previousEnd: Date?
            return totals.sorted { $0.key.start < $1.key.start }.map { interval, value in
                // A line must never bridge missing or entirely unpriced intervals.
                if previousEnd != interval.start { segment += 1 }
                previousEnd = value.estimatedUSD == nil ? nil : interval.end
                return CostBucket(interval: interval, totals: value, segment: segment)
            }
        }
        func groups(_ map: [String: Group]) -> [Group] {
            map.values.sorted { $0.totals.tokens == $1.totals.tokens ? $0.id < $1.id : $0.totals.tokens > $1.totals.tokens }
        }
        return .init(generatedAt: now, summary: summary, daily: buckets(daily), hourly: buckets(hourly),
            quarterHourly: buckets(quarterHourly), fiveMinute: buckets(fiveMinute),
            byProvider: groups(p), byModel: groups(m), byProject: groups(j), bySession: groups(s),
            coverageDays: daily.values.filter { $0.recordCount > $0.unmeteredRecords }.count,
            partial: partial, byAgent: groups(ag), byTier: groups(t), bySessionModel: groups(sm),
            priorSummary: previous, priorCoverageDays: previousDays.count, historyStart: historyFrom, history: Array(unique.values))
    }

    fileprivate static func usableUSD(_ amount: Double?) -> Double? {
        amount.flatMap { $0.isFinite && $0 >= 0 && $0 <= 100_000_000 ? $0 : nil }
    }
    fileprivate static func plus(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : sum
    }
}

private extension AIUsageAnalytics {
    // API equivalents, checked 2026-12-19. Codex can omit the tier, so use the model's standard rate in that case.
    // https://developers.openai.com/api/docs/models/gpt-6.3-astra
    // https://developers.openai.com/api/docs/models/gpt-6.2-astra
    // https://developers.openai.com/api/docs/models/gpt-6.2-sol
    // https://developers.openai.com/api/docs/models/gpt-6.1-sol
    // https://platform.claude.com/docs/en/about-claude/pricing
    static func estimate(provider: AIProvider, model: String?, tier: String?, counts: Counts) -> Double? {
        guard let model, counts.other == 0 else { return nil }
        let rates: (Double, Double, Double)
        let multiplier: Double
        switch (provider, model) {
        case (.openAI, "gpt-6.2-astra"), (.openAI, "gpt-6.3-astra"):
            guard counts.write == 0 else { return nil } // OpenAI charges different write retention rates.
            let long = plus(counts.input, counts.cached) > 272_000
            rates = long ? (16, 0.8, 60) : (8, 0.4, 40)
            switch tier {
            case nil, "standard": multiplier = 1
            case "fast": multiplier = 2
            default: return nil
            }
        case (.openAI, "gpt-6.2-sol"), (.openAI, "gpt-6.1-sol"):
            guard counts.write == 0 else { return nil }
            let long = plus(counts.input, counts.cached) > 272_000
            rates = long ? (4, 0.2, 15) : (2, 0.1, 10)
            switch tier {
            case nil, "standard": multiplier = 1
            case "fast": multiplier = 2
            default: return nil
            }
        case (.anthropic, "claude-sonnet-4-6"):
            guard counts.write == 0, tier == "standard" else { return nil }
            rates = (3, 0.3, 15); multiplier = 1
        case (.anthropic, "claude-opus-4-6"):
            guard counts.write == 0, tier == "standard" else { return nil }
            rates = (5, 0.5, 25); multiplier = 1
        case (.anthropic, "claude-haiku-4-5"), (.anthropic, "claude-haiku-4-5-20251001"):
            guard counts.write == 0, tier == "standard" else { return nil }
            rates = (1, 0.1, 5); multiplier = 1
        default: return nil
        }
        return (Double(counts.input) * rates.0 + Double(counts.cached) * rates.1 + Double(counts.output) * rates.2)
            * multiplier / 1_000_000
    }

    static func iso(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        return (try? Date(raw, strategy: .iso8601.time(includingFractionalSeconds: true))) ??
            (try? Date(raw, strategy: .iso8601))
    }

    static func project(_ path: String?) -> (String?, String?) {
        guard let path, path.hasPrefix("/") else { return (nil, nil) }
        let name = URL(fileURLWithPath: path).lastPathComponent
        let digest = SHA256.hash(data: Data(path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return (NativeAIUsage.label(name), digest)
    }

    static func standardOrFast(_ source: String?) -> String? {
        switch source {
        case "standard", "default": "standard"
        case "fast", "priority": "fast"
        default: NativeAIUsage.label(source)
        }
    }
}

struct AIUsageLocalHistory {
    typealias Record = AIUsageAnalytics.Record
    typealias Counts = AIUsageAnalytics.Counts

    enum Origin: Int, Sendable { case codex, claude, pi }
    struct File: Equatable, Sendable {
        let url: URL
        let origin: Origin
        let size: Int
        let modified: Date
        let inode: Int?
    }
    struct Read: Sendable {
        let records: [Record]
        let partial: Bool
    }

    private struct CodexLine: Decodable {
        let type: String
        let timestamp: String?
        let payload: Fields
        struct Fields: Decodable {
            let type: String?
            let id: String?, model_provider: String?, cwd: String?, model: String?, service_tier: String?
            let forked_from_id: String?
            let response_id: String?, thread_id: String?
            let usage: Usage?
            let info: Info?
        }
        struct Info: Decodable {
            let total_token_usage: Usage?
            let last_token_usage: Usage?
        }
        struct Usage: Decodable {
            let input_tokens: Int64?, cached_input_tokens: Int64?, cache_write_input_tokens: Int64?
            let output_tokens: Int64?, reasoning_output_tokens: Int64?, total_tokens: Int64?

            var counts: Counts? {
                let write = cache_write_input_tokens ?? 0, reasoning = reasoning_output_tokens ?? 0
                guard let input = input_tokens, let cached = cached_input_tokens, let output = output_tokens,
                      input >= 0, cached >= 0, write >= 0, output >= 0, reasoning >= 0,
                      cached <= input, write <= input - cached, reasoning <= output,
                      let total = total_tokens, AIUsageAnalytics.plus(input, output) == total else {
                    return total_tokens.flatMap { $0 >= 0 ? Counts(other: $0) : nil }
                }
                return .init(input: input - cached - write, cached: cached, write: write, output: output, reasoning: reasoning)
            }
        }
    }

    private struct ClaudeLine: Decodable {
        let type: String
        let timestamp: String?, sessionId: String?, requestId: String?, cwd: String?
        let message: Message?
        struct Message: Decodable {
            let id: String?, model: String?, usage: Usage?
        }
        struct Usage: Decodable {
            let input_tokens: Int64, output_tokens: Int64
            let cache_read_input_tokens: Int64?, cache_creation_input_tokens: Int64?
            let service_tier: String?, speed: String?
            var counts: Counts? {
                let cache = cache_read_input_tokens ?? 0, write = cache_creation_input_tokens ?? 0
                guard [input_tokens, output_tokens, cache, write].allSatisfy({ $0 >= 0 }) else { return nil }
                return .init(input: input_tokens, cached: cache, write: write, output: output_tokens)
            }
        }
    }

    private struct PiLine: Decodable {
        let type: String
        let id: String?, timestamp: String?, cwd: String?, provider: String?, model: String?
        let message: Message?
        let usage: Usage?
        struct Message: Decodable {
            let role: String
            let id: String?, provider: String?, model: String?
            let responseId: String?
            let usage: Usage?
        }
        struct Usage: Decodable {
            let input: Int64?, output: Int64?, cacheRead: Int64?, cacheWrite: Int64?, totalTokens: Int64?
            let cost: Cost?
            struct Cost: Decodable { let total: Double? }
            var counts: Counts? {
                if let input, let output, let cacheRead, let cacheWrite,
                   [input, output, cacheRead, cacheWrite].allSatisfy({ $0 >= 0 }) {
                    return .init(input: input, cached: cacheRead, write: cacheWrite, output: output)
                }
                return totalTokens.flatMap { $0 >= 0 ? Counts(other: $0) : nil }
            }
        }
    }

    static func decode(_ bytes: Data, origin: Origin, tail: Data? = nil) -> Read {
        let decoder = JSONDecoder()
        let head = bytes.prefix { $0 != 10 }
        // Only the first metadata record and candidate metering records are decoded.
        let events = (tail ?? bytes).split(separator: 10, omittingEmptySubsequences: false)
            .dropFirst(tail == nil && origin == .claude ? 0 : 1).dropLast()
        let usage = Data(#""usage""#.utf8), meta = Data(#""session_meta""#.utf8)
        let token = Data(#""token_count""#.utf8), turn = Data(#""turn_context""#.utf8)
        let perRequest = Data(#""token_usage_record""#.utf8), assistant = Data(#""assistant""#.utf8)
        var records: [Record] = []
        var partial = tail != nil
        switch origin {
        case .codex:
            guard let initial = try? decoder.decode(CodexLine.self, from: head), initial.type == "session_meta",
                  let sid = NativeAIUsage.label(initial.payload.id) else { return .init(records: [], partial: true) }
            let source = NativeAIUsage.label(initial.payload.model_provider)
            let canonicalProvider = AIProvider.normalized(source)
            let billingMode = AIProvider.billingMode(agent: "Codex", rawProvider: source)
            let (project, projectID) = AIUsageAnalytics.project(initial.payload.cwd)
            var snapshot: Counts? = nil, fallback: [Record] = []
            var latestModel: String?, tier: String?
            for line in events {
                if line.range(of: turn) != nil, let row = try? decoder.decode(CodexLine.self, from: line), row.type == "turn_context" {
                    latestModel = NativeAIUsage.label(row.payload.model)
                    tier = AIUsageAnalytics.standardOrFast(row.payload.service_tier)
                } else if line.range(of: perRequest) != nil, let row = try? decoder.decode(CodexLine.self, from: line),
                          row.type == "token_usage_record", let rid = NativeAIUsage.label(row.payload.response_id),
                          let at = AIUsageAnalytics.iso(row.timestamp) {
                    if let thread = row.payload.thread_id, thread != sid { continue } // Inherited fork context.
                    let c = row.payload.usage?.counts
                    let model = NativeAIUsage.label(row.payload.model)
                    let billedTier = AIUsageAnalytics.standardOrFast(row.payload.service_tier) ?? tier
                    records.append(.init(id: "response:" + rid, at: at, agent: "Codex",
                        provider: canonicalProvider.displayName, canonicalProvider: canonicalProvider,
                        billingMode: billingMode, rawProvider: source, model: model,
                        project: project, projectID: projectID, sessionID: sid, tier: billedTier, counts: c,
                        listPriceUSD: c.flatMap { AIUsageAnalytics.estimate(provider: canonicalProvider, model: model, tier: billedTier, counts: $0) },
                        nativeIdentity: canonicalProvider == .openAI && rid.hasPrefix("resp_") ? "openai:" + rid : nil))
                } else if line.range(of: token) != nil, let row = try? decoder.decode(CodexLine.self, from: line), row.type == "event_msg",
                          row.payload.type == "token_count", let at = AIUsageAnalytics.iso(row.timestamp),
                          let current = row.payload.info?.total_token_usage?.counts {
                    let old = snapshot
                    snapshot = current
                    guard current != old else { continue } // Also emitted on quota-only updates.
                    guard let latest = row.payload.info?.last_token_usage?.counts, latest.total > 0,
                          latest.total == current.total - (old?.total ?? 0) else {
                        // An inherited baseline, compacted context estimate, or multi-request gap cannot be priced or attributed.
                        if current.total != 0 { partial = true }
                        continue
                    }
                    let id = "snapshot:" + sid + ":" + String(at.timeIntervalSince1970) + ":" + String(current.total)
                    fallback.append(.init(id: id, at: at, agent: "Codex",
                        provider: canonicalProvider.displayName, canonicalProvider: canonicalProvider,
                        billingMode: billingMode, rawProvider: source, model: latestModel,
                        project: project, projectID: projectID, sessionID: sid, tier: tier, counts: latest,
                        listPriceUSD: AIUsageAnalytics.estimate(provider: canonicalProvider, model: latestModel, tier: tier, counts: latest)))
                } else if line.range(of: meta) != nil {
                    // No metadata is taken from continuation/fork bodies.
                    continue
                }
            }
            if initial.payload.forked_from_id != nil {
                // Legacy fork rollouts may replay parent counters without native response IDs.
                // Only thread-owned response records can be safely attributed here.
                partial = partial || !fallback.isEmpty
            } else if records.isEmpty { records = fallback }
            else if let start = records.map(\.at).min() {
                // A migrated prefix can still use the old format; never add the overlapping snapshots.
                records += fallback.filter { $0.at < start }
            }
        case .claude:
            for line in events where line.range(of: assistant) != nil {
                guard let row = try? decoder.decode(ClaudeLine.self, from: line), row.type == "assistant",
                      let sid = NativeAIUsage.label(row.sessionId), let message = row.message,
                      let request = NativeAIUsage.label(message.id) ?? NativeAIUsage.label(row.requestId),
                      let at = AIUsageAnalytics.iso(row.timestamp) else { continue }
                let c = message.usage?.counts
                let model = NativeAIUsage.label(message.model)
                let speed = message.usage?.speed == "fast" ? "fast" :
                    message.usage?.speed == "standard" ? "standard" : nil
                // Anthropic's service priority and fast generation have different pricing; require explicit speed.
                let (project, projectID) = AIUsageAnalytics.project(row.cwd)
                records.append(.init(id: "message:" + request, at: at, agent: "Claude Code", provider: "Anthropic",
                    canonicalProvider: .anthropic, billingMode: .subscription, rawProvider: "anthropic",
                    model: model, project: project, projectID: projectID, sessionID: sid, tier: speed, counts: c,
                    listPriceUSD: c.flatMap { AIUsageAnalytics.estimate(provider: .anthropic, model: model, tier: speed, counts: $0) },
                    nativeIdentity: request.hasPrefix("msg_") ? "anthropic:" + request : nil))
            }
        case .pi:
            guard let initial = try? decoder.decode(PiLine.self, from: head), initial.type == "session",
                  let sid = NativeAIUsage.label(initial.id) else { return .init(records: [], partial: true) }
            let (project, projectID) = AIUsageAnalytics.project(initial.cwd)
            for line in events where line.range(of: usage) != nil || line.range(of: assistant) != nil {
                guard let row = try? decoder.decode(PiLine.self, from: line),
                      let at = AIUsageAnalytics.iso(row.timestamp) else { continue }
                let counters: PiLine.Usage?, provider: String?, model: String?, key: String?, response: String?
                switch row.type {
                case "message":
                    guard let message = row.message, ["assistant", "toolResult"].contains(message.role) else { continue }
                    counters = message.usage
                    provider = message.provider
                    model = message.model
                    key = message.id ?? row.id
                    response = message.responseId ?? message.id
                case "usage", "compaction", "branch_summary":
                    counters = row.usage; provider = row.provider; model = row.model; key = row.id; response = nil
                default: continue
                }
                guard let id = NativeAIUsage.label(key) else { partial = true; continue }
                let c = counters?.counts
                let rawProvider = NativeAIUsage.label(provider)
                let canonicalProvider = AIProvider.normalized(rawProvider)
                let billingMode = AIProvider.billingMode(agent: "Pi", rawProvider: rawProvider)
                // Pi can emit zero costs when it has no rate. Do not report a free model for metered positive tokens,
                // and do not fabricate list prices without explicit service_tier/speed metadata.
                let estimate = counters?.cost?.total.flatMap { $0 > 0 || c?.total == 0 ? AIUsageAnalytics.usableUSD($0) : nil }
                let nativeID: String?
                switch (canonicalProvider, NativeAIUsage.label(response)) {
                case (.openAI, let response?) where response.hasPrefix("resp_"): nativeID = "openai:" + response
                case (.anthropic, let response?) where response.hasPrefix("msg_"): nativeID = "anthropic:" + response
                default: nativeID = nil
                }
                records.append(.init(id: "session:" + sid + ":" + id, at: at, agent: "Pi",
                    provider: canonicalProvider.displayName, canonicalProvider: canonicalProvider,
                    billingMode: billingMode, rawProvider: rawProvider, model: NativeAIUsage.label(model),
                    project: project, projectID: projectID, sessionID: sid, counts: c, sourceEstimatedUSD: estimate,
                    nativeIdentity: nativeID))
            }
        }
        return .init(records: records, partial: partial)
    }

    static func read(_ file: File, bytes: Int) -> Read {
        guard bytes > 0, let handle = try? FileHandle(forReadingFrom: file.url) else { return .init(records: [], partial: true) }
        defer { try? handle.close() }
        do {
            if file.size <= bytes {
                return decode(try handle.read(upToCount: bytes) ?? Data(), origin: file.origin)
            }
            let prefix = try handle.read(upToCount: 256 * 1024) ?? Data()
            let end = try handle.seekToEnd()
            try handle.seek(toOffset: end - min(end, UInt64(bytes)))
            let tail = try handle.read(upToCount: bytes) ?? Data()
            return decode(prefix, origin: file.origin, tail: tail)
        } catch { return .init(records: [], partial: true) }
    }
}

private extension AIUsageLocalHistory {
    static func candidates(paths: AIAgentDiscovery.Paths, days: Int, now: Date) -> (files: [File], partial: Bool) {
        let home = paths.home.resolvingSymlinksInPath().standardizedFileURL.path
        let cal = Calendar.current
        let cutoff = cal.date(byAdding: .day, value: -days, to: cal.startOfDay(for: now)) ?? now
        let metadata: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        var result: [File] = []
        var partial = false

        func children(_ directory: URL) -> [URL] {
            let canonical = directory.resolvingSymlinksInPath().standardizedFileURL.path
            guard canonical.hasPrefix(home + "/"),
                  let stat = try? directory.resourceValues(forKeys: metadata),
                  stat.isDirectory == true, stat.isSymbolicLink != true else { return [] }
            do {
                return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(metadata),
                    options: [.skipsHiddenFiles, .skipsPackageDescendants])
            } catch { partial = true; return [] }
        }
        func add(_ directory: URL, _ origin: Origin) {
            // Candidate names restricted to native locations, no secret/settings files.
            for file in children(directory) where file.pathExtension == "jsonl" {
                switch origin {
                case .codex: guard file.lastPathComponent.hasPrefix("rollout-") else { continue }
                case .claude: guard UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil else { continue }
                case .pi: guard file.lastPathComponent.contains("_") else { continue }
                }
                guard let stat = try? file.resourceValues(forKeys: metadata), stat.isRegularFile == true, stat.isSymbolicLink != true,
                      let modified = stat.contentModificationDate, modified >= cutoff, let size = stat.fileSize else { continue }
                // Inode distinguishes replacement logs with a preserved timestamp/size.
                let inode = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.systemFileNumber] as? Int
                result.append(.init(url: file, origin: origin, size: size, modified: modified, inode: inode))
            }
        }

        let codex = paths.codexOverride ?? paths.home.appendingPathComponent(".codex")
        let claude = paths.claudeOverride ?? paths.home.appendingPathComponent(".claude")
        let pi = paths.piOverride ?? paths.home.appendingPathComponent(".pi/agent")
        let root = codex.appendingPathComponent("sessions")
        for offset in 0...days {
            guard let date = cal.date(byAdding: .day, value: -offset, to: now) else { continue }
            let c = cal.dateComponents([.year, .month, .day], from: date)
            guard let y = c.year, let m = c.month, let d = c.day else { continue }
            let day = String(format: "%04d/%02d/%02d", y, m, d)
            add(root.appendingPathComponent(day), .codex)
        }
        add(codex.appendingPathComponent("archived_sessions"), .codex)
        for (root, origin) in [(claude.appendingPathComponent("projects"), Origin.claude),
                               (pi.appendingPathComponent("sessions"), Origin.pi)] {
            let projects = children(root).filter { directory in
                guard let keys = try? directory.resourceValues(forKeys: metadata),
                      keys.isDirectory == true, keys.isSymbolicLink != true else { return false }
                let name = directory.lastPathComponent
                return origin != .pi || (name.hasPrefix("--") && name.hasSuffix("--"))
            }.sorted {
                let a = (try? $0.resourceValues(forKeys: metadata).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: metadata).contentModificationDate) ?? .distantPast
                return a == b ? $0.path < $1.path : a > b
            }
            if projects.count > 128 { partial = true }
            for project in projects.prefix(128) { add(project, origin) }
        }
        let recent = result.sorted {
            if $0.modified != $1.modified { return $0.modified > $1.modified }
            return $0.url.path < $1.url.path
        }
        return (Array(recent.prefix(512)), partial || recent.count > 512)
    }
}

/// Timing and file-level memoization keep the multi-week scan out of the quota refresh loop.
actor AIUsageAnalyticsCache {
    static let shared = AIUsageAnalyticsCache()

    private struct Stored: Sendable {
        let file: AIUsageLocalHistory.File
        let read: AIUsageLocalHistory.Read
        let cap: Int
    }
    private struct Scan: Sendable {
        var entries: [URL: Stored] = [:]
        var partial = false
        var remaining = false
        let capturedAt: Date
    }
    private var running: (days: Int, started: ContinuousClock.Instant, task: Task<Scan, Never>)?
    private let paths: AIAgentDiscovery.Paths

    init(paths: AIAgentDiscovery.Paths = .current) { self.paths = paths }

    func report(days: Int = 30, refresh: Bool = false) async -> AIUsageAnalytics.Report {
        let wanted = max(1, min(days, 90))
        let sourceDays = max(60, wanted * 2)
        if let running, running.days >= sourceDays,
           running.started.advanced(by: .seconds(refresh ? 60 : 300)) > .now {
            return await aggregate(running.task.value, wanted)
        }
        let prior = running?.task
        let paths = paths
        let task = Task.detached(priority: .utility) {
            let old = await prior?.value
            return Self.scan(paths: paths, days: sourceDays, previous: old)
        }
        running = (sourceDays, .now, task)
        return await aggregate(task.value, wanted)
    }

    private func aggregate(_ input: Scan, _ days: Int) async -> AIUsageAnalytics.Report {
        await Task.detached(priority: .utility) {
            AIUsageAnalytics.makeReport(input.entries.values.flatMap(\.read.records), days: days, now: input.capturedAt,
                partial: input.partial || input.remaining)
        }.value
    }

    private static func scan(paths: AIAgentDiscovery.Paths, days: Int, previous: Scan?) -> Scan {
        let now = Date.now
        let sources = AIUsageLocalHistory.candidates(paths: paths, days: days, now: now)
        var result = Scan(capturedAt: now)
        result.partial = sources.partial
        var budget = 80 * 1024 * 1024
        for file in sources.files {
            let maxFile = 12 * 1024 * 1024
            if let old = previous?.entries[file.url], old.file == file, old.cap >= min(file.size, maxFile) {
                result.entries[file.url] = old
            } else {
                let cap = min(file.size, maxFile)
                guard cap > 0 else { continue }
                guard budget >= cap else { result.remaining = true; continue }
                let parsed = AIUsageLocalHistory.read(file, bytes: cap)
                result.entries[file.url] = .init(file: file, read: parsed, cap: cap)
                budget -= cap
            }
        }
        result.partial = result.partial || result.entries.values.contains { $0.read.partial }
        return result
    }
}
