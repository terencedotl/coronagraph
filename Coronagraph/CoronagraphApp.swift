import AppKit
import OSLog
import UserNotifications
import SwiftUI

@main
struct CoronagraphApp {
    @MainActor static func main() {
        let lockURL = FileManager.default.temporaryDirectory.appending(path: "com.yoonshi.PulseAtlas.monitor.lock")
        let lock = lockURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        }
        guard lock >= 0 else { return }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return }

        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private let monitor = Monitor()
    private var api: LocalAPI.Server?
    private var apiStartup: Task<Void, Never>?
    private var surface: MonitorSurface?
    private var shuttingDown = false
    private var pendingDestination: StartupDestination?
    private var pendingOpenSettings = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        monitor.trafficAlerts.refreshAuthorization()
        let surface = MonitorSurface(monitor: monitor)
        self.surface = surface
        monitor.updateStatus = { [weak self] in self?.surface?.refreshStatus() }
        monitor.updatePlacement = { [weak self] in self?.surface?.updatePlacement() }
        monitor.updateWindowPreferences = { [weak self] in _ = self?.surface?.updateWindowPreferences() }
        monitor.resume()
        startAPI()
        if pendingOpenSettings {
            pendingOpenSettings = false
            surface.openSettings()
        } else {
            surface.open(pendingDestination ?? monitor.startupDestination, preferHistory: pendingDestination != nil)
        }
        pendingDestination = nil
        Task { await monitor.liveActivity.clearPreviousSessions() }

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(placementChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        monitor.trafficAlerts.refreshAuthorization()
        monitor.refreshLoginItemStatus()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        await MainActor.run {
            monitor.trafficAlerts.enabled ? [.banner, .list, .sound] : []
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        await MainActor.run {
            monitor.statisticsPage = .traffic
            monitor.utilitiesPage = nil
            monitor.monitorViewMode = .history
            surface?.openStatisticsWindow()
        }
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        monitor.showQuotaEffect?(nil)
        surface?.updatePlacement()
        surface?.ensureWindowsReachable()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        surface?.openStatisticsWindow()
        return false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "coronagraph" || url.scheme == "dialium" || url.scheme == "pulseatlas" {
            guard let host = url.host else { continue }
            if host == "settings" {
                if let surface { surface.openSettings() } else { pendingOpenSettings = true }
                continue
            }
            guard let destination = StartupDestination.explicit(host) else { continue }
            if let surface { surface.open(destination, preferHistory: true) } else { pendingDestination = destination }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !shuttingDown else { return .terminateLater }
        shuttingDown = true
        apiStartup?.cancel()
        api?.stop()
        Task {
            await monitor.finish()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func startAPI() {
        apiStartup = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                do {
                    self?.api = try LocalAPI.Server(service: QueryService.local())
                    return
                } catch is LocalAPI.InUse {
                    // A standalone server can own the default socket until it exits.
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                } catch {
                    Logger(subsystem: "com.yoonshi.PulseAtlas", category: "API")
                        .error("Could not start the local API: \(error.localizedDescription, privacy: .public)")
                    return
                }
            }
        }
    }

    @objc private func willSleep() {
        monitor.suspend()
        surface?.setSleeping(true)
    }

    @objc private func didWake() {
        monitor.resume()
        surface?.setSleeping(false)
    }

    @objc private func placementChanged() {
        surface?.updatePlacement()
    }
}

@MainActor
final class MonitorSurface: NSObject, NSPopoverDelegate, NSWindowDelegate {
    private static let mouseDownEvents: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    private let monitor: Monitor
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private weak var popoverAnchor: NSButton?
    private let quotaEffects = QuotaEffectPresenter()
    private let notch = PassivePanel(
        contentRect: NSRect(x: 0, y: 0, width: 302, height: 28),
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered, defer: false
    )
    private let notchButton = NSButton()
    private let menuMetrics = PassiveHostingView(rootView: StatusMetrics(values: [], isNotch: false))
    private let notchMetrics = PassiveHostingView(rootView: StatusMetrics(values: [], isNotch: true))
    private var displayedValues: [StatusValue]?
    private var overviewWindow: NSWindow?
    private var statisticsWindow: NSWindow?
    private var openWindows: Set<WindowLayout> = []
    private var pendingStatisticsReset = false
    private var pendingStatisticsClose = false
    private var sleeping = false
    private var focusTask: Task<Void, Never>?
    private var localEventMonitor: Any?
    private var outsideClickMonitor: Any?

    init(monitor: Monitor) {
        self.monitor = monitor
        super.init()
        L10n.shared.language = monitor.appLanguage
        monitor.showQuotaEffect = { [weak self] effect in self?.quotaEffects.show(effect) }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(motionChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        monitor.updateLanguage = { [weak self] language in
            L10n.shared.language = language
            self?.installMainMenu()
            self?.refreshStatus()
        }

        // AppKit can dismiss a transient popover during activation from the status item.
        popover.behavior = .applicationDefined
        popover.delegate = self
        popover.animates = false
        popover.contentSize = Dashboard.size
        popover.contentViewController = NSHostingController(rootView: dashboard())
        statusItem.autosaveName = StatusBarConfiguration.primaryAutosaveName
        if let button = statusItem.button {
            configure(button, hosting: menuMetrics)
        }
        notchButton.isBordered = false
        notchButton.title = ""
        configure(notchButton, hosting: notchMetrics)
        notch.contentView = notchButton
        notch.title = "Coronagraph"
        notch.isFloatingPanel = true
        notch.isOpaque = false
        notch.backgroundColor = .clear
        notch.hasShadow = false
        notch.isReleasedWhenClosed = false
        notch.level = .statusBar
        notch.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        notch.hidesOnDeactivate = false
        NotificationCenter.default.addObserver(self, selector: #selector(notchOcclusionChanged(_:)),
            name: NSWindow.didChangeOcclusionStateNotification, object: notch)
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: Self.mouseDownEvents.union(.keyDown)) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                if event.type == .keyDown { return self?.handleShortcut(event) == true }
                self?.dismissDashboardOnOutsideClick(event)
                guard let self, let window = event.window,
                      let layout = self.layouts.first(where: { $0.1 === window })?.0 else { return false }
                return self.monitor.handleTitlebarDoubleClick(event, layout: layout)
            }
            return consumed ? nil : event
        }
        updatePlacement()
        installMainMenu()
        _ = updateWindowPreferences()
    }

    isolated deinit {
        focusTask?.cancel()
        if let localEventMonitor { NSEvent.removeMonitor(localEventMonitor) }
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
    }

    private func handleShortcut(_ event: NSEvent) -> Bool {
        guard let window = event.window ?? NSApp.keyWindow else { return false }
        let isPopover = popover.isShown && window === popover.contentViewController?.view.window
        guard isPopover || window === overviewWindow || window === statisticsWindow else { return false }

        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if isPopover, modifiers.isEmpty, event.charactersIgnoringModifiers == "\u{1B}" {
            popover.close()
            return true
        }
        if modifiers == [.command, .control], event.charactersIgnoringModifiers?.lowercased() == "f",
           window === statisticsWindow {
            window.toggleFullScreen(nil)
            return true
        }
        guard modifiers == .command else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "w":
            if isPopover { popover.close() } else { window.performClose(nil) }
        case "m" where window.styleMask.contains(.miniaturizable):
            window.performMiniaturize(nil)
        case "1":
            openStatisticsWindow()
        case "2":
            openOverviewWindow()
        case ",":
            openSettings()
        case "q":
            NSApp.terminate(nil)
        default:
            return false
        }
        return true
    }

    @objc private func motionChanged() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { quotaEffects.show(nil) }
    }

    func setSleeping(_ value: Bool) {
        sleeping = value
        updatePlacement()
    }

    func updatePlacement() {
        let screen = NSScreen.screens.first { candidate in
            guard let number = candidate.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  CGDisplayIsBuiltin(number.uint32Value) != 0, candidate.safeAreaInsets.top > 0,
                  let left = candidate.auxiliaryTopLeftArea,
                  let right = candidate.auxiliaryTopRightArea,
                  right.minX > left.maxX else { return false }
            if #available(macOS 27, *), candidate.touchCapabilities.contains(.multiTouch) { return false }
            return true
        }

        monitor.notchAvailable = screen != nil
        refreshStatus()
        if monitor.placement == .notch, !monitor.visibleMetrics.isEmpty, !sleeping, let screen,
           let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            let width = min(max(302, ceil(menuMetrics.fittingSize.width)), screen.visibleFrame.width)
            let height: CGFloat = 28
            let center = (left.maxX + right.minX) / 2
            let safeTop = min(screen.visibleFrame.maxY, screen.frame.maxY - screen.safeAreaInsets.top)
            let frame = NSRect(x: center - width / 2, y: safeTop - height, width: width, height: height)
            if notch.frame != frame { notch.setFrame(frame, display: true) }
            if !notch.isVisible || !notch.isOnActiveSpace { notch.orderFrontRegardless() }
        } else if notch.isVisible {
            if popoverAnchor === notchButton { popover.close() }
            notch.orderOut(nil)
            refreshStatus()
        }
    }

    @objc private func notchOcclusionChanged(_ notification: Notification) {
        refreshStatus()
    }

    func refreshStatus() {
        guard let button = statusItem.button else { return }
        let rates = monitor.reading(.interfaces).bytesPerSecond
        let hardware = monitor.hardware
        let now = Date.now
        let values = monitor.metricOrder.filter { monitor.visibleMetrics.contains($0) }.map { metric -> StatusValue in
            if metric == .ai {
                let ai = monitor.aiMenuBarReadout(now: now)
                return StatusValue(metric: .ai, text: ai.topText, battery: nil, aiReadout: ai)
            }
            let text = switch metric {
            case .download: MetricText.rate(rates?.down, compact: false)
            case .upload: MetricText.rate(rates?.up, compact: false)
            case .cpu: MetricText.percent(hardware.cpu)
            case .memory: MetricText.percent(hardware.memoryPercent)
            case .battery: MetricText.percent(hardware.battery?.percent)
            case .ai: "--"
            }
            let battery = metric == .battery ? hardware.battery : nil
            return StatusValue(metric: metric, text: text, battery: battery)
        }
        if values != displayedValues {
            displayedValues = values
            menuMetrics.rootView = StatusMetrics(values: values, isNotch: false)
            notchMetrics.rootView = StatusMetrics(values: values, isNotch: true)
        }

        let notchOnScreen = monitor.placement == .notch && !sleeping &&
            notch.isVisible && notch.isOnActiveSpace && notch.occlusionState.contains(.visible)
        let iconOnly = notchOnScreen || values.isEmpty
        menuMetrics.isHidden = iconOnly
        if iconOnly {
            if button.image == nil {
                let image = NSImage(systemSymbolName: "waveform.path", accessibilityDescription: "Coronagraph")
                image?.isTemplate = true
                button.image = image
            }
        } else if button.image != nil {
            button.image = nil
        }
        let width = iconOnly ? NSStatusItem.squareLength : ceil(menuMetrics.fittingSize.width)
        if statusItem.length != width { statusItem.length = width }
        let labels = values.map { value in
            if let ai = value.aiReadout { return ai.accessibilitySummary }
            let label = "\(value.metric.title) \(value.text)"
            guard let battery = value.battery else { return label }
            return [label, battery.state.title, battery.powerSource.title].joined(separator: L10n.text("，"))
        }.joined(separator: L10n.text("，"))
        button.setAccessibilityLabel(iconOnly ? L10n.text("Coronagraph，打开监控详情") : "Coronagraph" + L10n.text("，") + labels)
        notchButton.setAccessibilityLabel("Coronagraph" + L10n.text("，") + labels)
    }

    private func configure(_ button: NSButton, hosting: PassiveHostingView) {
        hosting.frame = button.bounds
        hosting.autoresizingMask = [.width, .height]
        hosting.setAccessibilityElement(false)
        button.addSubview(hosting)
        button.target = self
        button.action = #selector(toggleDashboard(_:))
    }

    @objc private func toggleDashboard(_ sender: NSButton) {
        if popover.isShown, popoverAnchor === sender {
            popover.close()
            return
        }
        if popover.isShown { popover.close() }
        if !popover.isShown {
            popover.contentViewController = NSHostingController(rootView: dashboard())
            popoverAnchor = sender
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            guard popover.isShown, let window = popover.contentViewController?.view.window else { return }
            // Reorder the popover in the current Space after AppKit creates its window.
            window.collectionBehavior = [.moveToActiveSpace, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
            window.orderFrontRegardless()
            window.makeKey()
            if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: Self.mouseDownEvents) { [weak self] event in
                MainActor.assumeIsolated { self?.dismissDashboardOnOutsideClick(event) }
            }
        }
    }

    private func dismissDashboardOnOutsideClick(_ event: NSEvent) {
        guard popover.isShown else { return }
        let detailWindows = [popover.contentViewController?.view.window, statusItem.button?.window, notch]
        let inside = detailWindows.compactMap { $0 }.contains { window in
            if let clickedWindow = event.window { return window === clickedWindow }
            return window.isVisible && window.frame.contains(event.locationInWindow)
        }
        if !inside { popover.close() }
    }

    func popoverDidShow(_ notification: Notification) {
        monitor.monitorPopoverVisible = true
    }

    func popoverDidClose(_ notification: Notification) {
        guard !popover.isShown else { return }
        monitor.monitorPopoverVisible = false
        popoverAnchor = nil
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    func open(_ destination: StartupDestination, preferHistory: Bool) {
        switch destination {
        case .menuBar: break
        case .statistics:
            monitor.utilitiesPage = nil
            monitor.monitorViewMode = preferHistory ? .history : .live
            openStatisticsWindow()
        case .monitor: openOverviewWindow()
        }
    }

    @discardableResult
    func updateWindowPreferences() -> Bool {
        let policy = monitor.dockVisibility.policy(openWindows: openWindows)
        let changed = NSApp.activationPolicy() != policy
        if changed {
            NSApp.setActivationPolicy(policy)
        }
        overviewWindow?.level = monitor.overviewFloats ? .floating : .normal
        overviewWindow?.collectionBehavior = monitor.overviewSpace.behavior.union(.fullScreenNone)
        return changed
    }

    private func prepareWindowPresentation(layout: WindowLayout) -> Bool {
        openWindows.insert(layout)
        return updateWindowPreferences()
    }

    @objc func openOverviewWindow() {
        popover.close()
        if let overviewWindow {
            show(overviewWindow, layout: .overview)
            return
        }
        let policyChanged = prepareWindowPresentation(layout: .overview)
        let controller = NSHostingController(rootView: dashboard(inlineControls: false))
        let window = NSWindow(contentViewController: controller)
        window.title = "Coronagraph"
        window.titleVisibility = .hidden
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.contentMinSize = WindowLayout.overview.minimumContentSize
        addTitlebarAccessory(
            DashboardControls(monitor: monitor, showStatistics: { [weak self] in self?.openStatisticsFromDetails() },
                              showSettings: { [weak self] in self?.openSettings() }, compact: true)
                .controlSize(.small)
                .frame(width: Dashboard.size.width - 112),
            to: window
        )
        overviewWindow = window
        restoreWindow(window, layout: .overview)
        present(window, layout: .overview, policyChanged: policyChanged)
    }

    @objc func openStatisticsWindow() {
        popover.close()
        if let statisticsWindow {
            show(statisticsWindow, layout: .statistics)
            return
        }
        // Promote activation policy before creating the NSWindow so AppKit assigns it normally.
        let policyChanged = prepareWindowPresentation(layout: .statistics)
        let controller = NSHostingController(rootView: StatisticsWindow(
            monitor: monitor,
            selection: .preset(monitor.defaultStatisticsRange),
            resetWindowLayouts: { [weak self] in self?.resetWindowLayouts() },
            quit: { NSApp.terminate(nil) }
        ))
        let window = NSWindow(contentViewController: controller)
        MainWindowConfiguration.apply(to: window)
        window.delegate = self
        restoreWindow(window, layout: .statistics)
        statisticsWindow = window
        present(window, layout: .statistics, policyChanged: policyChanged)
    }

    @objc private func openAIUsageWindow() {
        monitor.openAIUsageAnalytics()
        openStatisticsWindow()
    }

    private func openStatisticsFromDetails() {
        if monitor.popoverTab == .ai {
            monitor.openAIUsageAnalytics()
        } else if monitor.utilitiesPage == nil {
            monitor.statisticsPage = monitor.page
            monitor.monitorViewMode = .history
        }
        openStatisticsWindow()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === statisticsWindow, sender.styleMask.contains(.fullScreen) else { return true }
        pendingStatisticsClose = true
        sender.toggleFullScreen(nil)
        return false
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        let visible = window.occlusionState.contains(.visible)
        if window === statisticsWindow { monitor.mainWindowVisible = visible }
        if window === overviewWindow { monitor.overviewWindowVisible = visible }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let layout = layouts.first(where: { $0.1 === window })?.0 else { return }
        switch layout {
        case .statistics:
            focusTask?.cancel()
            focusTask = nil
            monitor.mainWindowVisible = false
            statisticsWindow = nil
        case .overview:
            monitor.overviewWindowVisible = false
            overviewWindow = nil
        }
        openWindows.remove(layout)
        _ = updateWindowPreferences()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === statisticsWindow else { return }
        if pendingStatisticsReset {
            pendingStatisticsReset = false
            resetWindow(window, layout: .statistics)
        }
        if pendingStatisticsClose {
            pendingStatisticsClose = false
            window.close()
        }
    }

    private func installMainMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let app = NSMenu(title: "Coronagraph")
        appItem.submenu = app
        menu.addItem(appItem)
        app.addItem(withTitle: L10n.text("关于 Coronagraph"),
                    action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "").target = NSApp
        app.addItem(.separator())
        app.addItem(withTitle: L10n.text("设置…"), action: #selector(openSettings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: L10n.text("退出 Coronagraph"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editItem = NSMenuItem()
        editItem.submenu = AppMenuBuilder.editMenu()
        menu.addItem(editItem)

        let windowItem = NSMenuItem()
        let windows = NSMenu(title: L10n.text("窗口"))
        windowItem.submenu = windows
        menu.addItem(windowItem)
        windows.addItem(withTitle: L10n.text("关闭"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windows.addItem(withTitle: L10n.text("最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: L10n.text("缩放窗口"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        let fullScreen = windows.addItem(withTitle: L10n.text("切换全屏"),
                                         action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        windows.addItem(.separator())
        windows.addItem(withTitle: L10n.text("主窗口"), action: #selector(openStatisticsWindow), keyEquivalent: "1").target = self
        windows.addItem(withTitle: L10n.text("AI 用量"), action: #selector(openAIUsageWindow), keyEquivalent: "").target = self
        windows.addItem(withTitle: L10n.text("实时详情"), action: #selector(openOverviewWindow), keyEquivalent: "2").target = self
        NSApp.mainMenu = menu
        NSApp.windowsMenu = windows
    }

    @objc func openSettings() {
        popover.close()
        monitor.refreshLoginItemStatus()
        monitor.openSettings()
        openStatisticsWindow()
    }

    private var layouts: [(WindowLayout, NSWindow?)] {
        [(.statistics, statisticsWindow), (.overview, overviewWindow)]
    }

    private func restoreWindow(_ window: NSWindow, layout: WindowLayout) {
        window.setContentSize(layout.contentSize)
        if !window.setFrameUsingName(layout.rawValue, force: true) {
            window.center()
        } else if !window.styleMask.contains(.resizable) {
            window.setContentSize(layout.contentSize)
        }
        ensureReachable(window, layout: layout)
        window.setFrameAutosaveName(layout.rawValue)
    }

    private func resetWindowLayouts() {
        for (layout, window) in layouts {
            NSWindow.removeFrame(usingName: layout.rawValue)
            UserDefaults.standard.removeObject(forKey: layout.sizeBeforeFillKey)
            guard let window else { continue }
            if window.styleMask.contains(.fullScreen) {
                pendingStatisticsReset = true
            } else {
                resetWindow(window, layout: layout)
            }
        }
    }

    private func resetWindow(_ window: NSWindow, layout: WindowLayout) {
        window.setContentSize(layout.contentSize)
        window.center()
        ensureReachable(window, layout: layout)
        window.saveFrame(usingName: layout.rawValue)
    }

    func ensureWindowsReachable() {
        for (layout, window) in layouts {
            if let window, !window.isMiniaturized, !window.styleMask.contains(.fullScreen) {
                ensureReachable(window, layout: layout)
            }
        }
    }

    private func ensureReachable(_ window: NSWindow, layout: WindowLayout) {
        let minimum = window.frameRect(forContentRect: NSRect(origin: .zero, size: layout.minimumContentSize)).size
        let frame = WindowLayout.reachableFrame(window.frame, visibleFrames: NSScreen.screens.map(\.visibleFrame),
                                                minimumSize: minimum)
        if frame != window.frame { window.setFrame(frame, display: true) }
    }

    private func dashboard(inlineControls: Bool = true) -> Dashboard {
        Dashboard(monitor: monitor,
                  showStatistics: { [weak self] in self?.openStatisticsFromDetails() },
                  showSettings: { [weak self] in self?.openSettings() },
                  openAIUsage: { [weak self] in self?.openAIUsageWindow() },
                  quit: inlineControls ? { NSApp.terminate(nil) } : nil,
                  inlineControls: inlineControls)
    }

    private func addTitlebarAccessory<Content: View>(_ content: Content, to window: NSWindow) {
        let hosting = NSHostingView(rootView: content)
        hosting.frame.size = hosting.fittingSize
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        accessory.view = hosting
        window.addTitlebarAccessoryViewController(accessory)
    }

    private func show(_ window: NSWindow, layout: WindowLayout) {
        let policyChanged = prepareWindowPresentation(layout: layout)
        present(window, layout: layout, policyChanged: policyChanged)
    }

    private func present(_ window: NSWindow, layout: WindowLayout, policyChanged: Bool) {
        focusTask?.cancel()
        focusTask = nil
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !window.styleMask.contains(.fullScreen) {
            ensureReachable(window, layout: layout)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if policyChanged || !NSApp.isActive || !window.isKeyWindow {
            // Re-assert activation briefly after an accessory-to-regular policy transition finishes.
            focusTask = Task { @MainActor [weak self, weak window] in
                for delay in [30, 120] {
                    do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                    guard let self, let window, window.isVisible else { return }
                    if NSApp.isActive && window.isKeyWindow { break }
                    NSApp.activate(ignoringOtherApps: true)
                    window.makeKeyAndOrderFront(nil)
                }
                self?.focusTask = nil
            }
        }
    }
}

private final class PassiveHostingView: NSHostingView<StatusMetrics> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
