import SwiftUI

enum UtilitiesPage: String, Hashable {
    case ai = "AI 额度", storage = "存储空间", settings = "设置"
}

/// Subscription provider selection for the AI menu bar widget.
enum AIMenuBarProviderSource: String, CaseIterable, Identifiable, Sendable {
    case automatic, openAI, anthropic, antigravity, openCodeGo

    var id: Self { self }

    var canonicalProvider: AIProvider? {
        switch self {
        case .automatic: nil
        case .openAI: .openAI
        case .anthropic: .anthropic
        case .antigravity: .antigravity
        case .openCodeGo: .openCodeGo
        }
    }

    init?(provider: AIProvider) {
        guard let source = Self.allCases.first(where: { $0.canonicalProvider == provider }) else { return nil }
        self = source
    }

    var title: String {
        switch self {
        case .automatic: L10n.text("自动（最低剩余）")
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic"
        case .antigravity: "Antigravity"
        case .openCodeGo: AIProvider.openCodeGo.displayName
        }
    }
}

/// Quota window selection for the AI menu bar widget.
enum AIMenuBarWindowPreference: String, CaseIterable, Identifiable, Sendable {
    case automatic, fiveHour, weekly, monthly

    var id: Self { self }

    var title: String {
        switch self {
        case .automatic: L10n.text("自动（最低剩余）")
        case .fiveHour: L10n.text("5 小时窗口")
        case .weekly: L10n.text("每周窗口")
        case .monthly: L10n.text("Monthly window")
        }
    }

    func matches(_ window: AIUsageSnapshot.Window) -> Bool {
        switch self {
        case .automatic: true
        case .fiveHour: window.minutes == 300
        case .weekly: window.minutes == 10_080
        case .monthly: window.id == "monthly"
        }
    }
}

/// Content options for the top and bottom text lines of the AI menu bar widget.
enum AIMenuBarSlotContent: String, CaseIterable, Identifiable, Sendable {
    case remainingPercent, resetTime, fiveHourPercent, weeklyPercent, providerName, windowLabel

    var id: Self { self }

    var title: String {
        switch self {
        case .remainingPercent: L10n.text("剩余百分比")
        case .resetTime: L10n.text("刷新倒计时")
        case .fiveHourPercent: L10n.text("5 小时剩余")
        case .weeklyPercent: L10n.text("每周剩余")
        case .providerName: L10n.text("服务商名称")
        case .windowLabel: L10n.text("窗口类型")
        }
    }
}

/// Persisted display configuration for the unified menu bar's AI quota component.
struct AIMenuBarConfiguration: Equatable, Sendable {
    var provider: AIMenuBarProviderSource = .automatic
    var window: AIMenuBarWindowPreference = .automatic
    var topSlot: AIMenuBarSlotContent = .remainingPercent
    var bottomSlot: AIMenuBarSlotContent = .resetTime
    /// Quota bucket pinned from a popover card, such as `"antigravity:Claude Models"`.
    /// Only honored while `provider` is pinned to the bucket's owner; `nil` follows the lowest bucket.
    var bucketID: String? = nil

    func includes(_ bucket: AIUsageSnapshot.Provider) -> Bool {
        guard let target = provider.canonicalProvider else { return true }
        return bucket.provider == target && (bucketID == nil || bucketID == bucket.id)
    }
}

/// Formatted two-line readout rendered inside the unified menu bar and Settings preview.
struct AIMenuBarReadout: Equatable, Sendable {
    let provider: AIProvider?
    let topText: String
    let bottomText: String
    let accessibilitySummary: String
    let hasData: Bool
    /// Identifier of the quota bucket whose window drives the readout, when one was resolved.
    let bucketID: String?

    init(provider: AIProvider? = nil,
         topText: String,
         bottomText: String,
         accessibilitySummary: String,
         hasData: Bool,
         bucketID: String? = nil) {
        self.provider = provider
        self.topText = topText
        self.bottomText = bottomText
        self.accessibilitySummary = accessibilitySummary
        self.hasData = hasData
        self.bucketID = bucketID
    }
}

/// Visual glyph classification for canonical AI service providers.
enum AIProviderGlyph: Equatable, Sendable {
    case openAI
    case anthropic
    case antigravity
    case openCodeGo
    case deepSeek
    case google
    case xAI
    case mistral
    case groq
    case openRouter
    case together
    case fallback

    /// Maps a canonical provider to its menu bar glyph identity.
    ///
    /// - Parameter provider: Canonical provider resolved for the displayed readout, or `nil`.
    /// - Returns: Distinct provider glyph, or `.fallback` when unavailable or unsupported.
    static func forProvider(_ provider: AIProvider?) -> AIProviderGlyph {
        switch provider {
        case .openAI: .openAI
        case .anthropic: .anthropic
        case .antigravity: .antigravity
        case .openCodeGo: .openCodeGo
        case .deepSeek: .deepSeek
        case .google: .google
        case .xAI: .xAI
        case .mistral: .mistral
        case .groq: .groq
        case .openRouter: .openRouter
        case .together: .together
        case .unrecorded, .custom, nil: .fallback
        }
    }
}

/// Pure formatting helpers for the compact AI menu bar widget.
enum AIMenuBarFormatting {
    private struct Candidate {
        let bucket: AIUsageSnapshot.Provider
        let window: AIUsageSnapshot.Window
        let fraction: Double
    }

    /// Formats a compact countdown string suitable for macOS menu bar width constraints.
    ///
    /// - Parameters:
    ///   - date: Reset date to count down toward.
    ///   - now: Reference current timestamp.
    /// - Returns: Compact text such as `"44m"`, `"2h34m"`, `"3d11h"`, or `"--"` when unavailable or expired.
    static func compactCountdown(until date: Date?, now: Date) -> String {
        guard let date else { return "--" }
        let interval = date.timeIntervalSince(now)
        guard interval > 0 else { return "--" }
        if interval < 60 { return "<1m" }
        let totalMinutes = Int(interval / 60)
        if totalMinutes < 60 {
            return "\(totalMinutes)m"
        }
        if totalMinutes < 24 * 60 {
            let hours = totalMinutes / 60
            let minutes = totalMinutes % 60
            return minutes == 0 ? "\(hours)h" : "\(hours)h\(minutes)m"
        }
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        return hours == 0 ? "\(days)d" : "\(days)d\(hours)h"
    }

    /// Returns a concise provider label for narrow menu bar slots.
    ///
    /// - Parameter provider: Canonical subscription provider.
    /// - Returns: Short display label.
    static func shortProviderName(for provider: AIProvider) -> String {
        switch provider {
        case .openAI: "OpenAI"
        case .anthropic: "Claude"
        case .antigravity: "AGY"
        case .openCodeGo: "Go"
        default: provider.displayName
        }
    }

    /// Resolves the top/bottom menu bar strings and accessibility text from a discovery report.
    ///
    /// - Parameters:
    ///   - report: Latest quota discovery report, or `nil` while loading.
    ///   - configuration: User-selected provider, window, and slot content configuration.
    ///   - enabled: Whether automatic AI quota reading is enabled.
    ///   - now: Reference timestamp for expiration and countdown calculations.
    /// - Returns: Formatted two-line readout with honest fallback placeholders when data is missing.
    static func readout(from report: AIAgentDiscovery.Report?,
                        configuration: AIMenuBarConfiguration,
                        enabled: Bool,
                        now: Date) -> AIMenuBarReadout {
        guard enabled else {
            return AIMenuBarReadout(
                provider: nil,
                topText: "--",
                bottomText: "--",
                accessibilitySummary: L10n.text("AI 额度，自动读取已关闭"),
                hasData: false
            )
        }
        guard let report else {
            return AIMenuBarReadout(
                provider: nil,
                topText: "--",
                bottomText: "--",
                accessibilitySummary: L10n.text("AI 额度"),
                hasData: false
            )
        }

        let buckets = scopedBuckets(in: report, configuration: configuration)

        let candidates: [Candidate] = buckets.flatMap { bucket in
            bucket.windows.compactMap { window in
                guard let fraction = AIQuotaFormatting.remainingFraction(for: window, now: now) else {
                    return nil
                }
                return Candidate(bucket: bucket, window: window, fraction: fraction)
            }
        }
        let selected = candidates.filter { configuration.window.matches($0.window) }.min { lhs, rhs in
            if lhs.fraction != rhs.fraction { return lhs.fraction < rhs.fraction }
            let lp = providerRank(lhs.bucket.provider), rp = providerRank(rhs.bucket.provider)
            if lp != rp { return lp < rp }
            let lw = windowRank(lhs.window.minutes), rw = windowRank(rhs.window.minutes)
            if lw != rw { return lw < rw }
            if lhs.bucket.id != rhs.bucket.id { return lhs.bucket.id < rhs.bucket.id }
            return lhs.window.id < rhs.window.id
        }

        // Fixed slots can still resolve when the preferred window is unavailable. Both rows share one bucket.
        let slots = [configuration.topSlot, configuration.bottomSlot]
        let fallback = candidates.filter {
            ($0.window.minutes == 300 && slots.contains(.fiveHourPercent)) ||
            ($0.window.minutes == 10_080 && slots.contains(.weeklyPercent))
        }.min { $0.fraction < $1.fraction }
        let bucket = selected?.bucket ?? fallback?.bucket ?? buckets.first
        let top = slotText(configuration.topSlot, selected: selected, bucket: bucket, now: now)
        let bottom = slotText(configuration.bottomSlot, selected: selected, bucket: bucket, now: now)
        let hasData = top.resolved || bottom.resolved
        let provider = selected != nil || hasData ? bucket?.provider : nil

        let summary: String
        if let selected {
            let percent = percentText(selected.fraction)
            var parts = [L10n.text("AI 额度"), selected.bucket.provider.displayName, AIQuotaFormatting.shortWindowLabel(for: selected.window), percent]
            let countdown = compactCountdown(until: selected.window.resets, now: now)
            if countdown != "--" {
                parts.append(countdown)
            }
            summary = parts.joined(separator: L10n.text("，"))
        } else if hasData {
            summary = [L10n.text("AI 额度"), top.text, bottom.text].joined(separator: L10n.text("，"))
        } else {
            summary = L10n.text("AI 额度，暂无可用订阅数据")
        }

        return AIMenuBarReadout(
            provider: provider,
            topText: top.text,
            bottomText: bottom.text,
            accessibilitySummary: summary,
            hasData: hasData,
            bucketID: provider != nil || configuration.provider != .automatic ? bucket?.id : nil
        )
    }

    private static func scopedBuckets(in report: AIAgentDiscovery.Report,
                                      configuration: AIMenuBarConfiguration) -> [AIUsageSnapshot.Provider] {
        report.subscriptionQuotaProviders.filter(configuration.includes).sorted { lhs, rhs in
            let lr = providerRank(lhs.provider), rr = providerRank(rhs.provider)
            return lr == rr ? lhs.id < rhs.id : lr < rr
        }
    }

    private static func slotText(_ slot: AIMenuBarSlotContent,
                                 selected: Candidate?,
                                 bucket: AIUsageSnapshot.Provider?,
                                 now: Date) -> (text: String, resolved: Bool) {
        switch slot {
        case .remainingPercent:
            guard let selected else { return ("--", false) }
            return (percentText(selected.fraction), true)
        case .resetTime:
            let text = compactCountdown(until: selected?.window.resets, now: now)
            return (text, text != "--")
        case .fiveHourPercent, .weeklyPercent:
            let (minutes, prefix) = slot == .fiveHourPercent ? (300, "5h") : (10_080, "7d")
            let lowest = bucket?.windows.filter { $0.minutes == minutes }
                .compactMap { AIQuotaFormatting.remainingFraction(for: $0, now: now) }.min()
            guard let lowest else { return ("\(prefix) --", false) }
            return ("\(prefix) \(percentText(lowest))", true)
        case .providerName:
            guard let bucket else { return ("--", false) }
            return (shortProviderName(for: bucket.provider), true)
        case .windowLabel:
            guard let selected else { return ("--", false) }
            return (AIQuotaFormatting.shortWindowLabel(for: selected.window), true)
        }
    }

    private static func percentText(_ fraction: Double) -> String {
        "\(Int((min(max(fraction, 0), 1) * 100).rounded()))%"
    }

    private static func providerRank(_ provider: AIProvider) -> Int {
        switch provider {
        case .openAI: 0
        case .anthropic: 1
        case .antigravity: 2
        default: 3
        }
    }

    private static func windowRank(_ minutes: Int?) -> Int {
        switch minutes {
        case 300: 0
        case 10_080: 1
        case 1_440: 2
        default: 3
        }
    }
}

/// Aspect-fits an official brand path without changing its proportions or fill rule.
private struct AIProviderBrandShape: Shape {
    private let outline: Path
    private let viewBox: CGRect

    private init(svgPath: String, viewBox: CGRect? = nil) {
        let outline = Self.parse(svgPath)
        self.outline = outline
        self.viewBox = viewBox ?? outline.cgPath.boundingBoxOfPath
    }

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width / viewBox.width, rect.height / viewBox.height) * 0.9
        return outline.applying(CGAffineTransform(
            a: scale, b: 0, c: 0, d: scale,
            tx: rect.midX - viewBox.midX * scale,
            ty: rect.midY - viewBox.midY * scale
        ))
    }

    // OpenAI blossom: openai.com/favicon.svg, without the background.
    static let openAI = AIProviderBrandShape(svgPath: """
        M75.91 73.628V62.232c0-.96.36-1.68 1.199-2.16l22.912-13.194
        c3.119-1.8 6.838-2.639 10.676-2.639 14.394 0 23.511 11.157 23.511 23.032 0 .839 0 1.799-.12 2.758
        l-23.752-13.914c-1.439-.84-2.879-.84-4.318 0L75.91 73.627Zm53.499 44.383v-27.23
        c0-1.68-.72-2.88-2.159-3.719L97.142 69.55l9.836-5.638c.839-.48 1.559-.48 2.399 0l22.912 13.195
        c6.598 3.839 11.035 11.995 11.035 19.912 0 9.116-5.397 17.513-13.915 20.992v.001Z
        m-60.577-23.99-9.836-5.758c-.84-.48-1.2-1.2-1.2-2.16v-26.39
        c0-12.834 9.837-22.55 23.152-22.55 5.039 0 9.716 1.679 13.676 4.678L70.993 55.516
        c-1.44.84-2.16 2.039-2.16 3.719v34.787-.002Zm21.173 12.234L75.91 98.339V81.546l14.095-7.917 14.094 7.917
        v16.793l-14.094 7.916Zm9.056 36.467c-5.038 0-9.716-1.68-13.675-4.678l23.631-13.676
        c1.439-.839 2.159-2.038 2.159-3.718V85.863l9.956 5.757c.84.48 1.2 1.2 1.2 2.16v26.389
        c0 12.835-9.957 22.552-23.27 22.552v.001Zm-28.43-26.75L47.72 102.778
        c-6.599-3.84-11.036-11.996-11.036-19.913 0-9.236 5.518-17.513 14.034-20.992v27.35
        c0 1.68.72 2.879 2.16 3.718l29.989 17.393-9.837 5.638c-.84.48-1.56.48-2.399 0Zm-1.318 19.673
        c-13.555 0-23.512-10.196-23.512-22.792 0-.959.12-1.919.24-2.879l23.63 13.675c1.44.84 2.88.84 4.32 0
        l30.108-17.392v11.395c0 .96-.361 1.68-1.2 2.16l-22.912 13.194c-3.119 1.8-6.837 2.639-10.675 2.639Z
        m29.748 14.274
        c14.515 0 26.63-10.316 29.39-23.991 13.434-3.479 22.071-16.074 22.071-28.91
        0-8.396-3.598-16.553-10.076-22.43.6-2.52.96-5.039.96-7.557 0-17.153-13.915-29.99-29.989-29.99-3.239
        0-6.358.48-9.477 1.56-5.398-5.278-12.835-8.637-20.992-8.637-14.515 0-26.63
        10.316-29.39 23.991-13.434 3.48-22.07 16.074-22.07 28.91 0 8.396 3.598 16.553 10.075 22.431-.6
        2.519-.96 5.038-.96 7.556 0 17.154 13.915 29.989 29.99 29.989 3.238 0 6.357-.479 9.476-1.559 5.397
        5.278 12.835 8.637 20.992 8.637Z
        """)

    // Claude starburst: claude.ai/favicon.svg.
    static let anthropic = AIProviderBrandShape(svgPath: """
        M52.4285 162.873L98.7844 136.879L99.5485 134.602L98.7844 133.334H96.4921L88.7237 132.862L62.2346 132.153
        L39.3113 131.207L17.0249 130.026L11.4214 128.844L6.2 121.873L6.7094 118.447L11.4214 115.257
        L18.171 115.847L33.0711 116.911L55.485 118.447L71.6586 119.392L95.728 121.873H99.5485L100.058 120.337
        L98.7844 119.392L97.7656 118.447L74.5877 102.732L49.4995 86.1905L36.3823 76.62L29.3779 71.7757
        L25.8121 67.2858L24.2839 57.3608L30.6515 50.2716L39.3113 50.8623L41.4763 51.4531L50.2636 58.1879
        L68.9842 72.7209L93.4357 90.6804L97.0015 93.6343L98.4374 92.6652L98.6571 91.9801L97.0015 89.2625
        L83.757 65.2772L69.621 40.8192L63.2534 30.6579L61.5978 24.632
        C60.9565 22.1032 60.579 20.0111 60.579 17.4246L67.8381 7.49965L71.9133 6.19995L81.7193 7.49965
        L85.7946 11.0443L91.9074 24.9865L101.714 46.8451L116.996 76.62L121.453 85.4816L123.873 93.6343
        L124.764 96.1155H126.292V94.6976L127.566 77.9197L129.858 57.3608L132.15 30.8942L132.915 23.4505
        L136.608 14.4708L143.994 9.62643L149.725 12.344L154.437 19.0788L153.8 23.4505L150.998 41.6463
        L145.522 70.1215L141.957 89.2625H143.994L146.414 86.7813L156.093 74.0206L172.266 53.698L179.398 45.6635
        L187.803 36.802L193.152 32.5484H203.34L210.726 43.6549L207.415 55.1159L196.972 68.3492L188.312 79.5739
        L175.896 96.2095L168.191 109.585L168.882 110.689L170.738 110.53L198.755 104.504L213.91 101.787
        L231.994 98.7149L240.144 102.496L241.036 106.395L237.852 114.311L218.495 119.037L195.826 123.645
        L162.07 131.592L161.696 131.893L162.137 132.547L177.36 133.925L183.855 134.279H199.774L229.447 136.524
        L237.215 141.605L241.8 147.867L241.036 152.711L229.065 158.737L213.019 154.956L175.45 145.977
        L162.587 142.787H160.805V143.85L171.502 154.366L191.242 172.089L215.82 195.011L217.094 200.682
        L213.91 205.172L210.599 204.699L188.949 188.394L180.544 181.069L161.696 165.118H160.422V166.772
        L164.752 173.152L187.803 207.771L188.949 218.405L187.294 221.832L181.308 223.959L174.813 222.777
        L161.187 203.754L147.305 182.486L136.098 163.345L134.745 164.2L128.075 235.42L125.019 239.082
        L117.887 241.8L111.902 237.31L108.718 229.984L111.902 215.452L115.722 196.547L118.779 181.541
        L121.58 162.873L123.291 156.636L123.14 156.219L121.773 156.449L107.699 175.752L86.304 204.699
        L69.3663 222.777L65.291 224.431L58.2867 220.768L58.9235 214.27L62.8713 208.48L86.304 178.705
        L100.44 160.155L109.551 149.507L109.462 147.967L108.959 147.924L46.6977 188.512L35.6182 189.93
        L30.7788 185.44L31.4156 178.115L33.7079 175.752L52.4285 162.873Z
        """)

    // Antigravity mark: antigravity.google/favicon.svg, without the circle or color layers.
    static let antigravity = AIProviderBrandShape(svgPath: """
        M89.6992 93.695C94.3659 97.195 101.366 94.8617 94.9492 88.445
        C75.6992 69.7783 79.7825 18.445 55.8659 18.445C31.9492 18.445 36.0325 69.7783 16.7825 88.445
        C9.78251 95.445 17.3658 97.195 22.0325 93.695C40.1159 81.445 38.9492 59.8617 55.8659 59.8617
        C72.7825 59.8617 71.6159 81.445 89.6992 93.695Z
        """)

    // OpenCode brand kit: opencode.ai/brand (opencode-logo-transparent-light.svg).
    static let openCodeOutline = AIProviderBrandShape(svgPath: "M180 60H60V240H180V60ZM240 300H0V0H240V300Z")
    static let openCodeSquare = AIProviderBrandShape(
        svgPath: "M180 240H60V120H180V240Z", viewBox: openCodeOutline.viewBox
    )

    // DeepSeek whale: deepseek.com homepage SVG. Preserve every contour for the cutouts.
    static let deepSeek = AIProviderBrandShape(svgPath: """
        M26.5174 3.39471C26.235 3.2567 26.1137 3.52006 25.9487 3.65346
        C25.8923 3.69659 25.8446 3.75294 25.7969 3.80469C25.3846 4.24516 24.9027 4.53439 24.2737 4.49989
        C23.3536 4.44814 22.5682 4.73737 21.8735 5.44119C21.7258 4.57349 21.2353 4.0554 20.4889 3.72304
        C20.0985 3.55054 19.7034 3.37746 19.4297 3.00197C19.2388 2.73459 19.1865 2.43673 19.091 2.14289
        C19.0301 1.96579 18.9697 1.78466 18.7656 1.75418C18.5442 1.71968 18.4574 1.90541 18.3705 2.06067
        C18.0232 2.69549 17.8887 3.39471 17.9019 4.10313C17.9324 5.6965 18.6051 6.96556 19.9421 7.86834
        C20.0939 7.97184 20.133 8.07535 20.0852 8.22658C19.9938 8.53766 19.8857 8.83955 19.7903 9.15063
        C19.7293 9.34901 19.6384 9.39271 19.4257 9.30588C18.692 8.9994 18.0583 8.54571 17.4982 7.99772
        C16.5477 7.07827 15.6881 6.06336 14.6162 5.26869C14.3644 5.08296 14.1125 4.91045 13.8521 4.746
        C12.7584 3.68394 13.9952 2.81164 14.2816 2.70814C14.5812 2.60003 14.3857 2.22857 13.4179 2.23317
        C12.4502 2.2372 11.5646 2.56151 10.4359 2.99335C10.2708 3.05832 10.0972 3.10547 9.91951 3.14457
        C8.8954 2.95022 7.83162 2.90709 6.72069 3.03245C4.62877 3.26533 2.95777 4.25436 1.72954 5.94261
        C0.254043 7.97184 -0.0932678 10.2777 0.33167 12.6824C0.778458 15.2171 2.07225 17.3153 4.06008 18.9558
        C6.12152 20.6567 8.49577 21.4905 11.2047 21.3306C12.8498 21.2358 14.6812 21.0155 16.7473 19.2669
        C17.2682 19.5262 17.8151 19.6297 18.7219 19.7074C19.4205 19.7723 20.0933 19.6729 20.6143 19.5648
        C21.4302 19.3923 21.3739 18.6367 21.0789 18.4981C18.6874 17.3843 19.2124 17.8374 18.7351 17.4706
        C19.9501 16.033 21.8063 13.4776 22.379 9.99821C22.4353 9.61409 22.5072 9.073 22.4986 8.76192
        C22.494 8.57216 22.5377 8.49856 22.7545 8.47671C23.3536 8.40771 23.935 8.24383 24.4692 7.94999
        C26.0188 7.10357 26.6439 5.71318 26.7911 4.04678C26.8129 3.79204 26.7865 3.52869 26.5174 3.39471Z
        M13.0143 18.3946C10.6964 16.5724 9.5722 15.9726 9.10816 15.9985
        C8.67402 16.0244 8.75222 16.5212 8.84768 16.8449C8.94773 17.1646 9.07768 17.3849 9.25996 17.6655
        C9.38589 17.8512 9.47272 18.1272 9.13404 18.3348C8.38766 18.7965 7.08985 18.1796 7.0289 18.1491
        C5.51833 17.2595 4.25559 16.0853 3.36546 14.4793C2.50581 12.9337 2.0067 11.2753 1.92447 9.50542
        C1.90262 9.07818 2.02855 8.92695 2.45406 8.84932C3.01413 8.74582 3.59144 8.72397 4.15093 8.80619
        C6.51656 9.15178 8.53027 10.2092 10.2185 11.8848C11.1822 12.8388 11.9114 13.979 12.6623 15.0929
        C13.461 16.2757 14.3201 17.4027 15.4144 18.3268C15.8008 18.6505 16.109 18.8966 16.404 19.0783
        C15.5144 19.1778 14.0297 19.1991 13.0143 18.3958V18.3946ZM14.1252 11.2489
        C14.1252 11.0591 14.277 10.9079 14.4679 10.9079C14.511 10.9079 14.5501 10.9165 14.5852 10.9292
        C14.6329 10.9464 14.6766 10.9723 14.7111 11.0114C14.7721 11.0718 14.8066 11.158 14.8066 11.2489
        C14.8066 11.4386 14.6548 11.5899 14.4639 11.5899C14.273 11.5899 14.1252 11.4386 14.1252 11.2489Z
        M17.5759 13.0188C17.3545 13.1096 17.1331 13.1873 16.9203 13.1959
        C16.5903 13.2131 16.2303 13.0791 16.0348 12.9153C15.7312 12.6605 15.5139 12.5179 15.423 12.0734
        C15.3839 11.8837 15.4057 11.5899 15.4402 11.4214C15.5185 11.0585 15.4316 10.8257 15.1757 10.614
        C14.9676 10.4415 14.7025 10.3938 14.4115 10.3938C14.3029 10.3938 14.2034 10.3461 14.1292 10.3076
        C14.0079 10.2472 13.9078 10.096 14.0033 9.91023C14.0338 9.84985 14.1815 9.70322 14.216 9.67734
        C14.6111 9.45251 15.0665 9.52612 15.488 9.6946C15.8784 9.85445 16.174 10.1477 16.5989 10.5623
        C17.033 11.0631 17.1112 11.2011 17.3585 11.5772C17.554 11.871 17.7317 12.1729 17.8536 12.5185
        C17.9272 12.7341 17.8317 12.9107 17.5759 13.0188Z
        """)

    // Gemini sparkle clipping path from the official Gemini site's logo, normalized to cubic curves.
    // https://www.gstatic.com/lamda/images/gemini_sparkle_aurora_33f86dc0c0257da337c63.svg
    static let gemini = AIProviderBrandShape(svgPath: """
        M164.93 86.68C151.37 80.84 139.51 72.84 129.33 62.67C119.16 52.5 111.15 40.63 105.32 27.07
        C103.09 21.88 101.28 16.53 99.9 11.05C99.45 9.26 97.85 8 96 8C94.15 8 92.55 9.26 92.1 11.05
        C90.72 16.53 88.92 21.86 86.68 27.07C80.84 40.63 72.84 52.5 62.67 62.67C52.5 72.83 40.63 80.84 27.07 86.68
        C21.88 88.91 16.53 90.72 11.05 92.1C9.26 92.55 8 94.15 8 96C8 97.85 9.26 99.45 11.05 99.9
        C16.53 101.28 21.86 103.08 27.07 105.32C40.63 111.16 52.49 119.16 62.67 129.33
        C72.84 139.5 80.85 151.37 86.68 164.93C88.92 170.13 90.72 175.47 92.1 180.95
        C92.318066 181.819832 92.82002 182.592084 93.526406 183.144514
        C94.232792 183.696944 95.103253 183.997991 96 184C97.85 184 99.45 182.74 99.9 180.95
        C101.28 175.47 103.08 170.14 105.32 164.93C111.16 151.37 119.16 139.51 129.33 129.33
        C139.5 119.16 151.37 111.15 164.93 105.32C170.13 103.08 175.47 101.28 180.95 99.9
        C181.819832 99.681934 182.592084 99.17998 183.144514 98.473594
        C183.696944 97.767208 183.997991 96.896747 184 96C184 94.15 182.74 92.55 180.95 92.1
        C175.47 90.72 170.14 88.92 164.93 86.68Z
        """)

    // xAI site header mark, from the archived official page.
    // https://web.archive.org/web/20250724105706id_/https://x.ai/news/grok-3
    static let xAI = AIProviderBrandShape(svgPath: """
        M2.30047 8.77631L12.0474 23H16.3799L6.63183 8.77631H2.30047Z
        M6.6285 16.6762L2.29492 23H6.63072L8.79584 19.8387L6.6285 16.6762Z
        M17.3709 1L9.88007 11.9308L12.0474 15.0944L21.7067 1H17.3709Z
        M18.1555 7.76374V23H21.7067V2.5818L18.1555 7.76374Z
        """)

    // Mistral brand kit (https://mistral.ai/brand/): Icon-Mistral-Black.svg.
    // https://mistral.ai/cms-media/api/documents/file/Mistral_Logos_2026.zip
    static let mistral = AIProviderBrandShape(svgPath: """
        M31 31H51V51H31Z M111 31H131V51H111Z M71 91H91V111H71Z M31 91H51V111H31Z M111 91H131V111H111Z
        M31 51H71V71H31Z M11 111H71V131H11Z M91 111H151V131H91Z M31 71H131V91H31Z M91 51H131V71H91Z
        """)

    // Groq lightning mark from https://groq.com/favicon.svg, without the background.
    static let groq = AIProviderBrandShape(svgPath: """
        m18.445 4.406-9.468 13.74 7.341.665-1.69 9.578 9.469-13.74-7.342-.664 1.69-9.579Z
        """)

    // OpenRouter ink glyph: https://openrouter.ai/brand/logos/transparent/glyph/svg/glyph-ink.svg
    static let openRouter = AIProviderBrandShape(svgPath: """
        M795.893 0C915.776 0 1012.95 97.9963 1012.95 218.88C1012.95 339.764 915.776 437.76 795.893 437.76
        L1011.2 654.869C1038.55 682.447 1019.18 729.6 980.504 729.6H361.77C161.97 729.6 0 566.273 0 364.8
        C0 163.327 161.97 0 361.77 0L795.893 0ZM361.77 145.92C241.89 145.92 144.708 243.916 144.708 364.8
        C144.708 485.684 241.89 583.68 361.77 583.68C481.649 583.68 578.831 485.684 578.831 364.8
        C578.831 243.916 481.649 145.92 361.77 145.92Z
        """)

    // Together AI standalone mark, from the footer SVG: https://www.together.ai/
    static let together = AIProviderBrandShape(svgPath: """
        M41.5581 5.36307C38.5903 0.237447 32.0163 -1.51861 26.876 1.44026
        C23.5688 3.34406 21.6606 6.71038 21.5104 10.2524L32.252 10.2661L32.2507 11.1845H21.5098
        C21.579 12.8585 22.0431 14.5267 22.9414 16.0784C25.9092 21.204 32.4831 22.9601 37.6241 20.0006
        C42.7651 17.0417 44.5265 10.4874 41.5581 5.36177V5.36307Z
        M1.44161 5.35989C-1.52614 10.4855 0.235183 17.0392 5.37553 19.9987
        C8.68275 21.9025 12.5612 21.8667 15.713 20.2258L10.3546 10.9444L11.153 10.4862L16.5232 19.7598
        C17.9424 18.8629 19.16 17.6282 20.0582 16.0765C23.026 10.9509 21.2647 4.39725 16.1243 1.43772
        C10.9827 -1.5218 4.40935 0.23426 1.44161 5.35989Z
        M21.4978 40.0003C27.4339 40.0003 32.2459 35.2027 32.2459 29.2843
        C32.2459 25.4767 30.2757 22.1462 27.2747 20.245L21.8915 29.5128L21.0944 29.0526L26.4645 19.779
        C24.9761 19.0018 23.2944 18.5684 21.4972 18.5684C15.561 18.5684 10.749 23.3659 10.749 29.2843
        C10.749 35.2027 15.561 40.0003 21.4972 40.0003H21.4978Z
        """)

    /// Converts the SVG commands used by the bundled marks, retaining their subpath winding.
    private static func parse(_ data: String) -> Path {
        var tokens = data.matches(of: /[A-Za-z]|[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)/)
            .map(\.output).makeIterator()
        var token = tokens.next()
        var command: Substring = ""
        var path = Path()
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero

        func number() -> CGFloat {
            guard let value = token.flatMap({ Double($0) }) else {
                preconditionFailure("Malformed AI provider SVG path")
            }
            token = tokens.next()
            return CGFloat(value)
        }

        func point(relativeTo origin: CGPoint) -> CGPoint {
            CGPoint(x: origin.x + number(), y: origin.y + number())
        }

        while let next = token {
            if next.first?.isLetter == true {
                command = next
                token = tokens.next()
            }
            let origin = command.first?.isLowercase == true ? current : .zero
            switch command {
            case "M", "m":
                current = point(relativeTo: origin)
                subpathStart = current
                path.move(to: current)
                command = command == "M" ? "L" : "l" // Additional pairs after moveto are lineto commands.
            case "L", "l":
                current = point(relativeTo: origin)
                path.addLine(to: current)
            case "H", "h":
                current.x = origin.x + number()
                path.addLine(to: current)
            case "V", "v":
                current.y = origin.y + number()
                path.addLine(to: current)
            case "C", "c":
                let control1 = point(relativeTo: origin)
                let control2 = point(relativeTo: origin)
                current = point(relativeTo: origin)
                path.addCurve(to: current, control1: control1, control2: control2)
            case "Z", "z":
                path.closeSubpath()
                current = subpathStart
                command = ""
            default:
                preconditionFailure("Unsupported AI provider SVG path command")
            }
        }
        return path
    }
}

/// Renders a crisp monochrome vector icon matching the resolved AI service provider.
struct AIProviderIconView: View {
    let provider: AIProvider?
    var size: CGFloat = 13.5

    var body: some View {
        let glyph = AIProviderGlyph.forProvider(provider)
        Group {
            switch glyph {
            case .openAI:
                AIProviderBrandShape.openAI.fill(.foreground)
            case .anthropic:
                AIProviderBrandShape.anthropic.fill(.foreground)
            case .antigravity:
                AIProviderBrandShape.antigravity.fill(.foreground)
            case .openCodeGo:
                ZStack {
                    AIProviderBrandShape.openCodeSquare.fill(.foreground).opacity(0.2)
                    AIProviderBrandShape.openCodeOutline.fill(.foreground)
                }
            case .deepSeek:
                AIProviderBrandShape.deepSeek.fill(.foreground)
            case .google:
                AIProviderBrandShape.gemini.fill(.foreground)
            case .xAI:
                AIProviderBrandShape.xAI.fill(.foreground)
            case .mistral:
                AIProviderBrandShape.mistral.fill(.foreground)
            case .groq:
                AIProviderBrandShape.groq.fill(.foreground)
            case .openRouter:
                AIProviderBrandShape.openRouter.fill(.foreground)
            case .together:
                AIProviderBrandShape.together.fill(.foreground)
            case .fallback:
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.system(size: size * 0.88, weight: .medium))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Shared monochrome two-line AI quota view used in the menu bar status item and Settings preview.
struct AIMenuBarItemView: View {
    let readout: AIMenuBarReadout
    var isNotch: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            AIProviderIconView(provider: readout.provider, size: 13.5)
                .frame(width: 14, height: 14)
            VStack(alignment: .trailing, spacing: -0.5) {
                Text(verbatim: readout.topText)
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .lineLimit(1)
                Text(verbatim: readout.bottomText)
                    .font(.system(size: 9, weight: .medium).monospacedDigit())
                    .lineLimit(1)
            }
            .frame(minWidth: 32, alignment: .trailing)
        }
        .fixedSize()
        .accessibilityHidden(true)
    }
}

/// Pure formatting and progress-bar calculations for CodexBar-style quota displays.
enum AIQuotaFormatting {
    enum QuotaSeverity: Equatable, Sendable {
        case healthy, warning, critical, unavailable
    }

    struct ResetCardDisplay: Equatable, Sendable {
        let countText: String
        let expiryText: String
        let isExpiringSoon: Bool
        let isAvailable: Bool
    }

    struct PaceDisplay: Equatable, Sendable {
        let expectedRemainingFraction: Double
        let summaryText: String
        let isExhaustingEarly: Bool
    }

    /// Returns the remaining fraction in `0...1`, or `nil` when missing or expired.
    static func remainingFraction(for window: AIUsageSnapshot.Window, now: Date) -> Double? {
        if let reset = window.resets, reset <= now { return nil }
        guard let remaining = window.remaining, remaining.isFinite else { return nil }
        return min(max(remaining, 0), 100) / 100.0
    }

    /// Classifies remaining quota severity for semantic bar coloring.
    static func severity(remaining: Double?, resets: Date?, now: Date) -> QuotaSeverity {
        if let resets, resets <= now { return .unavailable }
        guard let remaining, remaining.isFinite else { return .unavailable }
        let clamped = min(max(remaining, 0), 100)
        if clamped < 15 { return .critical }
        if clamped <= 35 { return .warning }
        return .healthy
    }

    static func severity(for window: AIUsageSnapshot.Window, now: Date) -> QuotaSeverity {
        severity(remaining: window.remaining, resets: window.resets, now: now)
    }

    /// Returns the full localized title for a quota window.
    static func windowTitle(for window: AIUsageSnapshot.Window) -> String {
        switch window.minutes {
        case 300: L10n.text("5 小时剩余")
        case 10080: L10n.text("每周剩余")
        case 1440: L10n.text("24 小时剩余")
        default: window.id == "monthly" ? L10n.text("Monthly remaining") : window.label
        }
    }

    /// Returns a compact window identifier suitable for footer strips.
    static func shortWindowLabel(for window: AIUsageSnapshot.Window) -> String {
        switch window.minutes {
        case 300: "5h"
        case 10080: "7d"
        case 1440: "24h"
        default: window.id == "monthly" ? "1mo" : window.label
        }
    }

    /// Formats the remaining percentage label without showing stale values after expiration.
    static func remainingText(for window: AIUsageSnapshot.Window, now: Date) -> String {
        if let reset = window.resets, reset <= now {
            return L10n.text("等待刷新")
        }
        guard let remaining = window.remaining, remaining.isFinite else {
            return L10n.text("未知")
        }
        let clamped = min(max(remaining, 0), 100)
        return clamped.formatted(.number.locale(L10n.locale).precision(.fractionLength(0...1))) + "%"
    }

    static func usedText(for window: AIUsageSnapshot.Window, now: Date) -> String? {
        guard let remaining = window.remaining, (0...100).contains(remaining),
              let fraction = remainingFraction(for: window, now: now) else { return nil }
        let used = (1 - fraction).formatted(.percent.locale(L10n.locale).precision(.fractionLength(0...1)))
        return String(format: L10n.text("套餐已用 %@"), used)
    }

    /// Formats a deterministic countdown string until `date` relative to `now`.
    static func countdownText(until date: Date, now: Date) -> String {
        let interval = date.timeIntervalSince(now)
        guard interval > 0 else { return "" }
        if interval < 60 { return L10n.text("<1 分钟") }
        let totalMinutes = Int(interval / 60)
        if totalMinutes < 60 {
            return String(format: L10n.text("%lld 分钟"), totalMinutes)
        }
        if totalMinutes < 24 * 60 {
            let hours = totalMinutes / 60
            let minutes = totalMinutes % 60
            if minutes == 0 {
                return String(format: L10n.text("%lld 小时"), hours)
            }
            return String(format: L10n.text("%lld 小时 %lld 分"), hours, minutes)
        }
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        if hours == 0 {
            return String(format: L10n.text("%lld 天"), days)
        }
        return String(format: L10n.text("%lld 天 %lld 小时"), days, hours)
    }

    /// Formats a clock time for same-day targets or month/day + clock time for later dates.
    static func resetClockText(for date: Date, now: Date, calendar: Calendar = .current, locale: Locale = L10n.locale) -> String {
        var style = Date.FormatStyle.dateTime.hour().minute()
        if !calendar.isDate(date, inSameDayAs: now) {
            style = style.month(.abbreviated).day()
        }
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        style.locale = locale
        return date.formatted(style)
    }

    /// Formats the refresh/reset line beneath a quota bar.
    static func resetSubtitle(for window: AIUsageSnapshot.Window, now: Date,
                              calendar: Calendar = .current, locale: Locale = L10n.locale) -> String {
        guard let reset = window.resets else {
            return L10n.text("刷新时间未提供")
        }
        let clock = resetClockText(for: reset, now: now, calendar: calendar, locale: locale)
        if reset <= now {
            return String(format: L10n.text("上次窗口已结束 · 等待刷新（%@）"), clock)
        }
        let countdown = countdownText(until: reset, now: now)
        return String(format: L10n.text("%@后刷新 · %@"), countdown, clock)
    }

    /// Computes pace marker position and ETA text for day-or-longer active quota windows.
    ///
    /// - Parameters:
    ///   - window: Quota window containing duration, remaining percentage, and reset date.
    ///   - now: Reference time used for elapsed/remaining ratios.
    /// - Returns: Pace display metadata when reliably derivable from real bounds, otherwise `nil`.
    static func paceDisplay(for window: AIUsageSnapshot.Window, now: Date) -> PaceDisplay? {
        guard let minutes = window.minutes, minutes >= 1_440,
              let reset = window.resets, reset > now,
              let remaining = window.remaining, remaining.isFinite, remaining > 0, remaining < 100 else {
            return nil
        }
        let duration = Double(minutes) * 60
        let remainingTime = reset.timeIntervalSince(now)
        guard remainingTime > 0, remainingTime < duration else { return nil }
        let elapsedTime = duration - remainingTime
        let expectedRemaining = remainingTime / duration
        guard elapsedTime >= 300, expectedRemaining >= 0.05, expectedRemaining <= 0.95 else { return nil }

        let actualRemaining = min(max(remaining, 0), 100) / 100.0
        let usedFraction = 1.0 - actualRemaining
        let deltaPercent = Int(((expectedRemaining - actualRemaining) * 100).rounded())
        let etaSeconds = usedFraction >= 0.01 ? actualRemaining / (usedFraction / elapsedTime) : nil

        let summaryText: String
        let isExhaustingEarly: Bool
        if deltaPercent >= 3, let eta = etaSeconds, eta < remainingTime {
            let etaText = countdownText(until: now.addingTimeInterval(eta), now: now)
            summaryText = String(format: L10n.text("消耗偏快 %lld%% · 预计 %@后耗尽"), deltaPercent, etaText)
            isExhaustingEarly = true
        } else if deltaPercent >= 3 {
            summaryText = String(format: L10n.text("消耗偏快 %lld%% · 按当前速率可撑至重置"), deltaPercent)
            isExhaustingEarly = false
        } else if deltaPercent <= -3 {
            summaryText = String(format: L10n.text("余量充裕 %lld%% · 按当前速率可撑至重置"), abs(deltaPercent))
            isExhaustingEarly = false
        } else {
            summaryText = L10n.text("节奏均衡 · 按当前速率可撑至重置")
            isExhaustingEarly = false
        }
        return PaceDisplay(
            expectedRemainingFraction: expectedRemaining,
            summaryText: summaryText,
            isExhaustingEarly: isExhaustingEarly
        )
    }

    /// Formats a concise right-aligned reset countdown header for quota bar rows.
    ///
    /// - Parameters:
    ///   - window: Quota window containing reset date.
    ///   - now: Reference time used for the countdown.
    /// - Returns: Localized reset header such as `"4 小时 57 分后重置"`.
    static func resetCountdownHeader(for window: AIUsageSnapshot.Window, now: Date) -> String {
        guard let reset = window.resets else {
            return L10n.text("刷新时间未提供")
        }
        if reset <= now {
            return L10n.text("等待刷新")
        }
        return String(format: L10n.text("%@后重置"), countdownText(until: reset, now: now))
    }

    /// Formats a compact relative timestamp for provider quota observations.
    ///
    /// - Parameters:
    ///   - date: Observation timestamp.
    ///   - now: Reference time.
    ///   - calendar: Calendar used when falling back to date/clock display.
    ///   - locale: Locale used when falling back to date/clock display.
    /// - Returns: Relative update label such as `"刚刚更新"` or `"3 分钟前更新"`.
    static func updatedRelativeText(from date: Date, now: Date,
                                    calendar: Calendar = .current, locale: Locale = L10n.locale) -> String {
        let elapsed = max(0, now.timeIntervalSince(date))
        if elapsed < 60 {
            return L10n.text("刚刚更新")
        }
        if elapsed < 3_600 {
            return String(format: L10n.text("%lld 分钟前更新"), Int(elapsed / 60))
        }
        if elapsed < 86_400 {
            return String(format: L10n.text("%lld 小时前更新"), Int(elapsed / 3_600))
        }
        return resetClockText(for: date, now: now, calendar: calendar, locale: locale)
    }

    /// Formats reset card availability and earliest known expiration, or returns `nil` when unsupported.
    static func resetCardDisplay(cards: Int?, expiry: Date?, now: Date,
                                 calendar: Calendar = .current, locale: Locale = L10n.locale) -> ResetCardDisplay? {
        guard let cards else {
            return nil
        }
        if cards <= 0 {
            return .init(countText: L10n.text("重置卡"),
                         expiryText: L10n.text("0 张（暂无可用）"),
                         isExpiringSoon: false,
                         isAvailable: false)
        }
        let countText = String(format: L10n.text("重置卡 %lld 张"), cards)
        if let expiry, expiry > now {
            let countdown = countdownText(until: expiry, now: now)
            let clock = resetClockText(for: expiry, now: now, calendar: calendar, locale: locale)
            let expiryText = String(format: L10n.text("%@后到期 · %@"), countdown, clock)
            return .init(countText: countText,
                         expiryText: expiryText,
                         isExpiringSoon: expiry.timeIntervalSince(now) <= 86_400,
                         isAvailable: true)
        }
        return .init(countText: countText,
                     expiryText: L10n.text("到期时间未提供"),
                     isExpiringSoon: false,
                     isAvailable: true)
    }
}

struct AIAllowancePanel: View {
    let compact: Bool
    @Bindable var monitor: Monitor
    /// Whether the hosting popover or window is on screen; becoming visible runs a silent stale check.
    var visible = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = context.date
            let enabled = monitor.automaticAIUsageEnabled
            let report = enabled ? monitor.aiQuotaReport : nil
            VStack(alignment: .leading, spacing: compact ? 10 : 12) {
                header(report: report, enabled: enabled, now: now)
                if !enabled {
                    Text("自动读取已关闭").font(.callout).foregroundStyle(.secondary)
                } else if let report {
                    if !compact {
                        HStack(spacing: 8) {
                            Text("本次检查")
                            Text(report.refreshedAt, style: .time)
                            Spacer(minLength: 4)
                            if let next = monitor.aiQuotaNextRefresh {
                                Text("下次读取")
                                Text(next, style: .time)
                            }
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    content(report, now: now)
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在检测本机 AI 工具").font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: visible) {
            guard visible else { return }
            await monitor.refreshAIQuotaIfStale()
        }
    }

    private func header(report: AIAgentDiscovery.Report?, enabled: Bool, now: Date) -> some View {
        HStack(spacing: 8) {
            Label("AI 额度", systemImage: "gauge.with.dots.needle.67percent")
                .font(compact ? .subheadline.weight(.semibold) : .headline)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            if let report, compact {
                Text(verbatim: AIQuotaFormatting.updatedRelativeText(from: report.refreshedAt, now: now))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if !compact {
                Toggle("自动读取", isOn: $monitor.automaticAIUsageEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            Button {
                Task { await monitor.refreshAIQuota(rescan: true) }
            } label: {
                ZStack {
                    if monitor.aiQuotaManualRefreshInProgress {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .frame(width: 16, height: 16)
            }
            .buttonStyle(.borderless)
            .help("刷新用量")
            .accessibilityLabel("刷新用量")
            .disabled(!enabled || monitor.aiQuotaManualRefreshInProgress)
        }
    }

    @ViewBuilder private func content(_ report: AIAgentDiscovery.Report, now: Date) -> some View {
        let quotaGroups = report.subscriptionQuotaGroups
        if !report.hasAccountData {
            Text("未检测到支持订阅额度的本机 AI 工具").font(.callout).foregroundStyle(.secondary)
                .padding(.vertical, 6)
        } else {
            let readout = monitor.aiMenuBarReadout(now: now)
            let configuration = monitor.aiMenuBarConfiguration
            ForEach(quotaGroups) { group in
                if group.buckets.isEmpty, let source = AIMenuBarProviderSource(provider: group.provider) {
                    SubscriptionQuotaCard(group: group, now: now, compact: compact,
                                          selection: configuration.provider == source ? .pinned : .none,
                                          onSelect: { monitor.aiMenuBarProvider = source })
                } else {
                    ForEach(group.buckets) { bucket in
                        SubscriptionQuotaCard(
                            group: .init(provider: group.provider, probeAgent: group.probeAgent,
                                         state: group.state, buckets: [bucket]),
                            now: now, compact: compact,
                            selection: configuration.selection(for: bucket, readout: readout),
                            onSelect: { monitor.selectAIMenuBarBucket(bucket) }
                        )
                    }
                }
            }
            if let balance = report.accounts.deepSeek {
                DeepSeekBalanceView(result: balance, compact: compact, now: now)
            }
        }
    }
}

extension AIMenuBarConfiguration {
    func selection(for bucket: AIUsageSnapshot.Provider, readout: AIMenuBarReadout) -> SubscriptionQuotaCard.Selection {
        if let target = provider.canonicalProvider {
            guard target == bucket.provider else { return .none }
            return (bucketID ?? readout.bucketID) == bucket.id ? .pinned : .none
        }
        return readout.provider == bucket.provider && readout.bucketID == bucket.id ? .active : .none
    }
}

struct SubscriptionQuotaCard: View {
    enum Selection { case none, active, pinned }

    let group: AIAgentDiscovery.Report.SubscriptionQuotaGroup
    let now: Date
    var compact: Bool = false
    var selection: Selection = .none
    var onSelect: (() -> Void)? = nil
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme

    private var warningColor: Color {
        colorScheme == .light ? .orange.mix(with: .black, by: 0.4) : .orange
    }

    private let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

    var body: some View {
        if let onSelect {
            Button(action: onSelect) {
                card.contentShape(shape)
            }
            .buttonStyle(.plain)
            .onKeyPress(.space) {
                onSelect()
                return .handled
            }
            .onHover { hovering = $0 }
            .help("在菜单栏显示此额度")
            .accessibilityElement(children: .combine)
            .accessibilityInputLabels([Text(verbatim: group.buckets.first?.name ?? group.fallbackTitle)])
            .accessibilityHint("在菜单栏显示此额度")
            .accessibilityAddTraits(selection == .none ? [] : .isSelected)
        } else {
            card
        }
    }

    private var fill: Color {
        switch selection {
        case .none: Color.primary.opacity(hovering ? 0.075 : 0.035)
        case .active: Color.accentColor.opacity(hovering ? 0.09 : 0.045)
        case .pinned: Color.accentColor.opacity(0.105)
        }
    }

    private var border: Color {
        switch selection {
        case .none: Color.primary.opacity(hovering ? 0.28 : 0.08)
        case .active: Color.accentColor.opacity(0.75)
        case .pinned: Color.accentColor
        }
    }

    private var card: some View {
        let entries = group.buckets
        return VStack(alignment: .leading, spacing: compact ? 10 : 12) {
            if entries.isEmpty {
                HStack(spacing: 6) {
                    if onSelect != nil { providerGlyph(group.provider) }
                    Text(verbatim: group.fallbackTitle).font(.callout.weight(.semibold))
                    Spacer(minLength: 4)
                    statusDot(for: group.state, stale: false)
                    Text(group.state.statusText).font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                if group.state == .ready || group.state == .waitingForData {
                    Text("暂未上报额度窗口").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, provider in
                    if index > 0 { Divider() }
                    providerSection(provider, state: group.state, now: now)
                }
            }
        }
        .padding(compact ? 11 : 14)
        .frame(maxWidth: .infinity, maxHeight: compact ? nil : .infinity, alignment: .topLeading)
        .background(shape.fill(fill))
        .overlay(shape.strokeBorder(border, lineWidth: selection == .pinned ? 2 : selection == .active ? 1 : 0.5))
    }

    private func providerGlyph(_ provider: AIProvider) -> some View {
        AIProviderIconView(provider: provider, size: 12)
            .foregroundStyle(selection == .pinned ? Color.accentColor : Color.primary)
            .frame(width: 14, height: 14)
    }

    private func providerSection(_ entry: AIUsageSnapshot.Provider,
                                 state: AIAgentDiscovery.QuotaState,
                                 now: Date) -> some View {
        let stale = entry.observed.map { $0 < now.addingTimeInterval(-3_600) } ?? false
        let windows = compact ? entry.compact : entry.windows
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                if onSelect != nil { providerGlyph(entry.provider) }
                statusDot(for: state, stale: stale)
                Text(verbatim: entry.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if selection == .pinned {
                    Image(systemName: "pin.fill")
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                        .accessibilityLabel("已固定到菜单栏")
                }
                Spacer(minLength: 4)
                if stale {
                    Label("快照已超 1 小时", systemImage: "clock")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(warningColor)
                } else if let date = entry.observed {
                    Text(verbatim: AIQuotaFormatting.updatedRelativeText(from: date, now: now))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(state.statusText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
            if windows.isEmpty {
                Text("暂未上报额度窗口").font(.caption).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(windows) { window in
                        QuotaProgressRow(window: window, now: now, showUsage: !compact)
                    }
                }
            }
            if let cardDisplay = AIQuotaFormatting.resetCardDisplay(cards: entry.cards, expiry: entry.cardExpiry, now: now) {
                Divider()
                HStack(spacing: 6) {
                    Image(systemName: "ticket")
                        .font(.caption)
                        .foregroundStyle(cardDisplay.isExpiringSoon ? warningColor : Color.secondary)
                    Text(verbatim: cardDisplay.countText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(cardDisplay.isAvailable ? .primary : .secondary)
                    Spacer(minLength: 6)
                    Text(verbatim: cardDisplay.expiryText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(cardDisplay.isExpiringSoon ? warningColor : (cardDisplay.isAvailable ? Color.primary : Color.secondary))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func statusDot(for state: AIAgentDiscovery.QuotaState, stale: Bool) -> some View {
        let color: Color = if stale {
            .orange
        } else {
            switch state {
            case .ready: .green
            case .lastKnown, .timedOut: .orange
            case .signInRequired, .unavailable, .unreadable, .invalidKey, .keyUnavailable,
                 .accessDenied, .invalidResponse, .rateLimited: .red.opacity(0.75)
            case .waitingForData, .accountUnsupported, .paused, .notSupported: .secondary.opacity(0.55)
            }
        }
        return Circle()
            .fill(color)
            .frame(width: 6, height: 6)
            .accessibilityHidden(true)
    }
}

extension AIAgentDiscovery.QuotaState {
    var statusText: LocalizedStringKey {
        switch self {
        case .invalidKey: "Check the API key"
        case .keyUnavailable: "Check Keychain access"
        case .accessDenied: "API key lacks access"
        case .invalidResponse: "Invalid API response"
        case .rateLimited: "Too many requests"
        case .ready: "额度已更新"
        case .lastKnown: "上次报告的额度"
        case .waitingForData: "暂未上报订阅额度"
        case .signInRequired: "请在原工具中登录"
        case .accountUnsupported: "此账号未提供订阅额度"
        case .unavailable: "暂时无法连接额度服务"
        case .unreadable: "本地额度记录不可读"
        case .timedOut: "读取额度超时"
        case .paused: "额度查询已暂停"
        case .notSupported: "尚无此工具的额度数据源"
        }
    }
}

struct DeepSeekBalanceView: View {
    let result: Result<DeepSeekBalance, AIAgentDiscovery.QuotaState>
    let compact: Bool
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("DeepSeek API balance").font(.callout.weight(.semibold))
                Spacer(minLength: 4)
                if case .success(let balance) = result {
                    Text(verbatim: AIQuotaFormatting.updatedRelativeText(from: balance.observed, now: now))
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            switch result {
            case .failure(let issue):
                Text(issue.statusText).font(.caption).foregroundStyle(.secondary)
            case .success(let balance):
                ForEach(balance.amounts) { amount in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: amount.currency + " " + amount.total)
                            .font(.body.weight(.semibold).monospacedDigit())
                        if !compact {
                            Text("Top-up \(amount.toppedUp) · Credit \(amount.granted)")
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                if !balance.available {
                    Label("Insufficient balance", systemImage: "exclamationmark.circle")
                        .font(.caption)
                }
            }
        }
        .padding(compact ? 11 : 14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct QuotaProgressRow: View {
    let window: AIUsageSnapshot.Window
    let now: Date
    let showUsage: Bool

    var body: some View {
        let fraction = AIQuotaFormatting.remainingFraction(for: window, now: now)
        let severity = AIQuotaFormatting.severity(for: window, now: now)
        let pace = AIQuotaFormatting.paceDisplay(for: window, now: now)
        VStack(alignment: .leading, spacing: 4) {
            let usage = HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: AIQuotaFormatting.windowTitle(for: window))
                    .font(.caption.weight(.medium))
                Text(verbatim: AIQuotaFormatting.remainingText(for: window, now: now))
                    .font(.callout.weight(.semibold).monospacedDigit())
                    .foregroundStyle(fraction == nil ? Color.secondary : Color.primary)
                if showUsage, let used = AIQuotaFormatting.usedText(for: window, now: now) {
                    Text(verbatim: used).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            let countdown = Text(verbatim: AIQuotaFormatting.resetCountdownHeader(for: window, now: now))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    usage.fixedSize()
                    Spacer(minLength: 4)
                    countdown.fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    usage
                    countdown
                }
            }
            QuotaRemainingBar(fraction: fraction, severity: severity,
                              paceFraction: pace?.expectedRemainingFraction, height: 8)
            if let pace {
                Text(verbatim: pace.summaryText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(pace.isExhaustingEarly ? Color.orange : Color.secondary)
                    .lineLimit(showUsage ? nil : 1)
                    .truncationMode(.tail)
            }
        }
        .help(AIQuotaFormatting.resetSubtitle(for: window, now: now))
        .accessibilityElement(children: .combine)
    }
}

private struct QuotaRemainingBar: View {
    let fraction: Double?
    let severity: AIQuotaFormatting.QuotaSeverity
    var paceFraction: Double? = nil
    var height: CGFloat = 8

    private var fillColor: Color {
        switch severity {
        case .healthy: .accentColor
        case .warning: .orange
        case .critical: .red
        case .unavailable: .secondary.opacity(0.28)
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let width = max(0, proxy.size.width)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.11))
                    .frame(height: height)
                if let fraction {
                    Capsule()
                        .fill(fillColor)
                        .frame(width: max(fraction > 0 ? height : 0, width * min(max(fraction, 0), 1)), height: height)
                }
                if let paceFraction, paceFraction > 0, paceFraction < 1 {
                    let markerX = min(max(1, width * paceFraction), max(1, width - 1))
                    Capsule()
                        .fill(Color(nsColor: .windowBackgroundColor))
                        .frame(width: 4, height: height + 4)
                        .position(x: markerX, y: (height + 4) / 2)
                    Capsule()
                        .fill(Color.primary.opacity(0.82))
                        .frame(width: 2, height: height + 3)
                        .position(x: markerX, y: (height + 4) / 2)
                }
            }
            .frame(width: width, height: paceFraction == nil ? height : height + 4, alignment: .leading)
        }
        .frame(height: paceFraction == nil ? height : height + 4)
        .accessibilityHidden(true)
    }
}
