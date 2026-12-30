// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CoronagraphCLI",
    platforms: [.macOS("26.0")],
    products: [.executable(name: "coronagraph", targets: ["CoronagraphCLI"])],
    targets: [
        .executableTarget(
            name: "CoronagraphCLI",
            path: "Coronagraph",
            exclude: [
                "AIAccountClient.swift", "KeychainSecret.swift", "AIAgentDiscovery.swift", "AIUsageAnalytics.swift", "AIUsageAnalyticsPanel.swift", "AIUsageSnapshot.swift", "CodexQuotaClient.swift", "UsageSessions.swift", "WorkspaceTools.swift", "StorageUtilities.swift", "LiveMemoryProcesses.swift", "AppIcon.icon", "Dashboard.swift", "HardwareDetails.swift", "Info.plist",
                "LiveActivity.swift", "Mihomo.swift", "Monitor.swift", "CoronagraphApp.swift",
                "StatisticsWindow.swift", "SystemSampler.swift", "TrafficAlerts.swift",
                "QuotaEffects.swift", "QuotaEffectFrame.swift"
            ],
            sources: ["CLI", "HistoryDatabase.swift", "ResourceHistoryStorage.swift", "Metrics.swift", "ApplicationResources.swift", "ProcessTraffic.swift"]
        ),
        .testTarget(name: "CoronagraphCLITests", dependencies: ["CoronagraphCLI"], path: "CoronagraphCLITests")
    ]
)
