import AppKit
import Combine
import JunimoCore
import OSLog

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var shellState: ShellState?
    private var panelController: NotchPanelController?
    private var appBarController: AppBarController?
    private var lifecycleWindow: NSWindow?
    private var activityObservation: AnyCancellable?
    private var completionNotificationGate = CodexCompletionNotificationGate()
    private var antigravityNotificationGate = AntigravityCompletionNotificationGate()
    private let notificationService = MacCodexCompletionNotificationService()
    private let activityLogger = Logger(subsystem: "local.junimo.shell", category: "antigravity-activity")
    private var lastAntigravityWorking: Bool?
    private var allowsTermination = false
    private var pendingReopen = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        installLifecycleAnchorWindow()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Junimo", isDirectory: true)
        RingLog.start(in: logs)
        let backend = LocalBackendClient(ringLogDirectory: logs)
        let state = ShellState(backend: backend)
        shellState = state
        observeCompletions(in: state)
        state.start()
        deliverNotificationProbeIfRequested()

        let controller = NotchPanelController(state: state, menu: makePanelMenu())
        panelController = controller
        controller.show()
        appBarController = AppBarController(state: state, backend: backend)
        if pendingReopen { reopenPanel() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        reopenPanel()
        return false
    }

    func reopenPanel() {
        guard let panelController else {
            pendingReopen = true
            return
        }
        pendingReopen = false
        panelController.expandAndShow()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        allowsTermination ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        activityObservation?.cancel()
        activityObservation = nil
        appBarController?.stop()
        appBarController = nil
        shellState?.stop()
        panelController?.stop()
        panelController = nil
        lifecycleWindow?.close()
        lifecycleWindow = nil
        RingLog.stop()
    }

    @objc private func showPanelFromMenu() {
        panelController?.expandAndShow()
    }

    @objc private func editQuickLaunchesFromMenu() {
        panelController?.openQuickLaunchConfiguration()
    }

    @objc private func quitFromMenu() {
        allowsTermination = true
        NSApp.terminate(nil)
    }

    private func makePanelMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Show Junimo", action: #selector(showPanelFromMenu), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "悬停展开面板", action: #selector(toggleHoverExpansion), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Edit Quick Launches…", action: #selector(editQuickLaunchesFromMenu), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "显示应用栏", action: #selector(toggleAppBar), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "管理常用应用…", action: #selector(manageAppShortcuts), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: AppBarController.commandSwipeMenuTitle, action: #selector(toggleCommandSwipe), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.delegate = self
        menu.addItem(NSMenuItem(title: "Quit Junimo", action: #selector(quitFromMenu), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }
        return menu
    }

    @objc private func toggleHoverExpansion() { shellState?.toggleHoverExpansion() }
    @objc private func toggleAppBar() { appBarController?.presentation.toggle() }
    @objc private func manageAppShortcuts() { appBarController?.showManager() }
    @objc private func toggleCommandSwipe() { appBarController?.toggleCommandSwipe() }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.items.first { $0.action == #selector(toggleHoverExpansion) }?.state = shellState?.hoverExpansionEnabled == true ? .on : .off
        guard let presentation = appBarController?.presentation else { return }
        menu.items.first { $0.action == #selector(toggleCommandSwipe) }?.title =
            appBarController?.swipeMenuTitle ?? AppBarController.commandSwipeMenuTitle
        menu.items.first { $0.action == #selector(toggleAppBar) }?.state = presentation.enabled ? .on : .off
    }

    // observeCompletions 只消费 后端提供的稳定完成事件，重复 state 轮询不会重复投递。
    private func observeCompletions(in state: ShellState) {
        activityObservation = state.$surfaceState
            .sink { [weak self] snapshot in
                guard let self else { return }
                let antigravity = snapshot.antigravity
                if lastAntigravityWorking != antigravity?.isWorking {
                    lastAntigravityWorking = antigravity?.isWorking
                    let status = lastAntigravityWorking.map { $0 ? "working" : "idle" } ?? "unknown"
                    let observation = lastAntigravityWorking == nil ? nil : antigravity?.workingObservation
                    activityLogger.notice("Received Antigravity state \(status, privacy: .public) revision=\(snapshot.revision) observed_ms=\(observation?.observedAtMillis ?? 0) input_ms=\(observation?.inputAtMillis ?? 0) summary_updated_ms=\(observation?.summaryUpdatedAtMillis ?? 0)")
                }
                if let event = completionNotificationGate.observe(snapshot.activity.completionEvent) {
                    notificationService.notifyCompletion(event)
                }
                for event in antigravityNotificationGate.observe(snapshot.antigravity?.events) {
                    notificationService.notifyAntigravityCompletion(event)
                }
            }
    }

    private func installLifecycleAnchorWindow() {
        guard lifecycleWindow == nil else { return }
        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 10, height: 10)
        let window = NSWindow(
            contentRect: NSRect(x: screenFrame.minX + 1, y: screenFrame.minY + 1, width: 2, height: 2),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.alphaValue = 0.02
        window.isOpaque = false
        window.hasShadow = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary]
        window.orderFrontRegardless()
        lifecycleWindow = window
    }

    // 显式环境变量只用于本地端到端验证，正常启动不会产生测试通知。
    private func deliverNotificationProbeIfRequested() {
        guard let threadID = ProcessInfo.processInfo.environment["JUNIMO_NOTIFICATION_TEST_THREAD_ID"] else {
            return
        }
        notificationService.notifyCompletion(
            CodexCompletionEvent(
                id: "junimo-notification-test-\(UUID().uuidString)",
                threadId: threadID,
                title: "Junimo 点击通知测试",
                completedAt: Int64(Date().timeIntervalSince1970)
            )
        )
    }
}
