import AppKit
import ApplicationServices
import JunimoCore
import SwiftUI

func fail(_ message: String) -> Never {
    fputs("Visual test failed: \(message)\n", stderr)
    exit(1)
}

final class VisualFakeWorkspace: QuickLaunchOpening {
    func openApplication(bundleIdentifier: String) -> Bool { true }
    func openURL(_ url: URL) -> Bool { true }
}

// 展开真实 companion 时中心必须不透明，且仅底部两个圆角外侧保持透明。
@MainActor
func testExpandedPanelKeepsRoundedCornersTransparent() {
    let hostSize = CGSize(width: 640, height: 380)
    let panelSize = CGSize(width: JunimoPanelLayout.expandedWidth, height: JunimoPanelLayout.expandedHeight)
    let panelOrigin = CGPoint(
        x: (hostSize.width - panelSize.width) / 2,
        y: (hostSize.height - panelSize.height) / 2
    )
    let state = ShellState()
    state.pointerEntered()
    let view = ZStack {
        Color.clear
        JunimoSurfaceView(
            state: state,
            launcher: QuickLauncher(workspace: VisualFakeWorkspace())
        )
    }
    .frame(width: hostSize.width, height: hostSize.height)
    let bitmap = render(view, size: hostSize)

    let centerAlpha = alpha(bitmap, at: CGPoint(x: hostSize.width / 2, y: hostSize.height / 2), size: hostSize)
    guard centerAlpha > 0.95 else {
        fail("expanded panel center should be opaque, alpha was \(centerAlpha)")
    }

    let inset: CGFloat = 3
    let corners = [
        CGPoint(x: panelOrigin.x + inset, y: panelOrigin.y + inset),
        CGPoint(x: panelOrigin.x + panelSize.width - inset, y: panelOrigin.y + inset),
        CGPoint(x: panelOrigin.x + inset, y: panelOrigin.y + panelSize.height - inset),
        CGPoint(x: panelOrigin.x + panelSize.width - inset, y: panelOrigin.y + panelSize.height - inset)
    ]
    let transparent = corners.filter { alpha(bitmap, at: $0, size: hostSize) < 0.02 }
    guard transparent.count == 2 else {
        fail("exactly two rounded corners should be transparent")
    }
}

// 单一 companion 面板应绘制足量可见内容和绿色强调元素，防止布局退化为空壳或全透明表面。
@MainActor
func testCompanionRendersVisibleAccentContent() {
    let size = CGSize(width: JunimoPanelLayout.expandedWidth, height: JunimoPanelLayout.expandedHeight)
    let state = ShellState()
    state.pointerEntered()
    let bitmap = render(
        JunimoSurfaceView(
            state: state,
            launcher: QuickLauncher(workspace: VisualFakeWorkspace())
        ).frame(width: size.width, height: size.height),
        size: size
    )

    var accentPixels = 0
    var visiblePixels = 0
    for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
            guard let source = bitmap.colorAt(x: x, y: y),
                  let color = source.usingColorSpace(.deviceRGB) else { continue }
            if color.greenComponent > 0.70 && color.redComponent < 0.55 {
                accentPixels += 1
            }
            if color.alphaComponent > 0.9 && max(color.redComponent, color.greenComponent, color.blueComponent) > 0.08 {
                visiblePixels += 1
            }
        }
    }
    guard accentPixels > 20 else { fail("companion should render green activity and shortcut accents") }
    guard visiblePixels > 100 else { fail("companion should render visible usage and shortcut content") }
}

// 轻量面板的标题和说明文字应维持清晰字号下限。
func testCompanionKeepsReadableTypography() {
    guard JunimoTypography.pageTitle >= 22 else { fail("title should remain at least 22pt") }
    guard JunimoTypography.caption >= 12 else { fail("caption should remain at least 12pt") }
}

// 折叠态在无运行中 Agent 时不显示左侧空胶囊，有运行中 Agent 时在刘海左侧画出用量胶囊、中央触发区保持视觉透明。
@MainActor
func testCollapsedControlsKeepNotchTriggerClear() async {
    let emptyLaneWidth = JunimoPanelLayout.collapsedCapsuleLaneWidth(showsCodex: false, showsGrok: false, showsAntigravity: false)
    guard emptyLaneWidth == 0 else { fail("empty agent lane must collapse to zero width") }
    let emptySize = CGSize(width: emptyLaneWidth + JunimoPanelLayout.collapsedNotchClearance * 2, height: 33)
    let emptyBitmap = render(
        JunimoSurfaceView(state: ShellState(), launcher: QuickLauncher(workspace: VisualFakeWorkspace()))
            .frame(width: emptySize.width, height: emptySize.height),
        size: emptySize
    )
    var emptyVisible = 0
    for x in 0..<emptyBitmap.pixelsWide {
        for y in 0..<emptyBitmap.pixelsHigh where (emptyBitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.60 {
            emptyVisible += 1
        }
    }
    guard emptyVisible == 0 else { fail("collapsed shell must not render an empty capsule when no agent is running") }

    let state = ShellState(backend: UsageVisualBackend(codexOpen: true, grokOpen: false, appOpen: false, working: false))
    state.start()
    defer { state.stop() }
    for _ in 0..<100 {
        if state.surfaceState.showsCodex { break }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    guard state.surfaceState.showsCodex else { fail("codex running fixture did not load") }

    let laneWidth = JunimoPanelLayout.collapsedCapsuleLaneWidth(showsCodex: true, showsGrok: false, showsAntigravity: false)
    let size = CGSize(width: laneWidth + JunimoPanelLayout.collapsedNotchClearance * 2, height: 33)
    let bitmap = render(
        JunimoSurfaceView(state: state, launcher: QuickLauncher(workspace: VisualFakeWorkspace()))
            .frame(width: size.width, height: size.height),
        size: size
    )
    let scale = CGFloat(bitmap.pixelsWide) / size.width
    let leftEnd = Int(laneWidth * scale)
    let rightStart = Int((laneWidth + JunimoPanelLayout.collapsedNotchClearance * 2) * scale)
    var leftVisible = 0
    var centerVisible = 0
    var rightVisible = 0
    for x in 0..<bitmap.pixelsWide {
        for y in 0..<bitmap.pixelsHigh {
            guard (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.60 else { continue }
            if x < leftEnd {
                leftVisible += 1
            } else if x < rightStart {
                centerVisible += 1
            } else {
                rightVisible += 1
            }
        }
    }
    guard leftVisible > 20 else { fail("collapsed shell should render the usage capsule on the left") }
    guard rightVisible == 0 else { fail("collapsed shell must not retain the old launcher") }
    guard centerVisible == 0 else { fail("the notch hover trigger should remain visually transparent") }
}

@MainActor
func render<V: View>(_ view: V, size: CGSize) -> NSBitmapImageRep {
    let hosting = NSHostingView(rootView: view)
    hosting.frame = NSRect(origin: .zero, size: size)
    hosting.wantsLayer = true
    hosting.layer?.backgroundColor = NSColor.clear.cgColor
    hosting.layoutSubtreeIfNeeded()
    guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
        fail("could not allocate offscreen bitmap")
    }
    hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
    return bitmap
}

func alpha(_ bitmap: NSBitmapImageRep, at point: CGPoint, size: CGSize) -> CGFloat {
    let x = min(bitmap.pixelsWide - 1, max(0, Int(point.x * CGFloat(bitmap.pixelsWide) / size.width)))
    let y = min(bitmap.pixelsHigh - 1, max(0, Int(point.y * CGFloat(bitmap.pixelsHigh) / size.height)))
    return bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0
}

final class VisualShortcutsBackend: AppShortcutsBackend {
    func selectAppShortcut(_ request: AppShortcutSelectionRequest) async throws -> AppShortcut? {
        throw AppShortcutError.message("视觉测试不执行应用切换")
    }
    var items: [AppShortcut] = [
        AppShortcut(bundleId: "com.openai.codex", name: "Codex — 一个很长的应用名称也不应该撑宽图标栏"),
        AppShortcut(bundleId: "com.apple.finder", name: "Finder"),
        AppShortcut(bundleId: "com.google.Chrome", name: "Chrome"),
        AppShortcut(bundleId: "com.microsoft.VSCode", name: "Visual Studio Code"),
        AppShortcut(bundleId: "com.apple.Safari", name: "Safari"),
        AppShortcut(bundleId: "com.apple.Terminal", name: "Terminal"),
        AppShortcut(bundleId: "com.test.missing", name: "未安装的应用"),
        AppShortcut(bundleId: "com.test.more", name: "更多应用")
    ]
    var revision: UInt64 = 1
    func loadAppShortcuts() async throws -> AppShortcutList { AppShortcutList(items: items, revision: revision) }
    func saveAppShortcuts(_ items: [AppShortcut], revision: UInt64, instanceID: String?) async throws -> AppShortcutList {
        guard revision == self.revision else { throw AppShortcutError.conflict }
        self.items = items
        self.revision += 1
        return AppShortcutList(items: items, revision: self.revision)
    }
}

// 八个收藏在右侧布局中应保持圆角外透明和足够可见图标，前台高亮必须改变图像且长名称不得撑宽胶囊，旧的下方位置设置应被清除。
@MainActor
func testAppBarLayoutAndActiveHighlight() async {
    let store = AppShortcutsStore(backend: VisualShortcutsBackend())
    store.start()
    for _ in 0..<100 {
        if store.isLoaded { break }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    guard store.isLoaded else { fail("visual fixture failed to load") }
    let suite = "junimo-visual-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite); store.stop() }
    defaults.set("below", forKey: "appBar.placement")
    let applications = store.items.enumerated().map { index, item in
        AppBarRunningApplication(bundleID: item.bundleId, processID: pid_t(index + 1), isHidden: false)
    }
    let presentation = AppBarPresentation(defaults: defaults, runningApplicationsProvider: { applications },
                                          processesWithoutUsableWindowsProvider: { _ in [] })
    guard defaults.object(forKey: "appBar.placement") == nil else { fail("obsolete placement preference must be removed") }
    presentation.refreshApplications(store.items)
    let output = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/app-bar-previews")
    try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    presentation.activeBundleID = nil
    let capacity = AppBarCapacity(count: store.items.count, availableWidth: presentation.availableWidth)
    let size = CGSize(width: capacity.width, height: AppBarLayout.cellSize)
    let view = AppBarView(store: store, presentation: presentation, open: { _ in fail("render must not open apps") }, manage: {})
    let idle = render(view.frame(width: size.width, height: size.height), size: size)
    presentation.activeBundleID = store.items.first?.bundleId
    let active = render(view.frame(width: size.width, height: size.height), size: size)
    guard alpha(active, at: CGPoint(x: 0, y: 0), size: size) < 0.15 else { fail("capsule corner must be transparent") }
    guard alpha(active, at: CGPoint(x: size.width / 2, y: size.height / 2), size: size) > 0.9 else { fail("app bar center must be visible") }
    guard active.tiffRepresentation != idle.tiffRepresentation else { fail("frontmost app must have a visible highlight") }
    if let png = active.representation(using: .png, properties: [:]) {
        try? png.write(to: output.appendingPathComponent("right.png"))
    }
    let manager = render(AppShortcutManagerView(store: store, presentation: presentation, add: {}), size: CGSize(width: 460, height: 370))
    if let png = manager.representation(using: .png, properties: [:]) {
        try? png.write(to: output.appendingPathComponent("manager.png"))
    }
    // 用户关闭应用栏后，新建外壳偏好对象必须恢复关闭状态。
    presentation.toggle()
    let restored = AppBarPresentation(defaults: defaults)
    guard !restored.enabled else { fail("shell preferences must survive recreation") }
}

// 收藏应用关闭最后一个窗口、隐藏、全部窗口最小化或退出时应退出切换列表，恢复有可用窗口后按原顺序显示，展开主面板、关闭开关或清空收藏时应收起整栏。
@MainActor
func testAppBarWindowVisibility() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    let suite = "junimo-window-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let chrome = AppBarRunningApplication(bundleID: "com.google.Chrome", processID: 101, isHidden: false)
    let hiddenChrome = AppBarRunningApplication(bundleID: chrome.bundleID, processID: chrome.processID, isHidden: true)
    let antigravity = AppBarRunningApplication(bundleID: "com.google.antigravity", processID: 102, isHidden: false)
    var running = [chrome, antigravity]
    var minimizedByProcess = [chrome.processID: [true, false], antigravity.processID: [false]]
    let presentation = AppBarPresentation(defaults: defaults, runningApplicationsProvider: { running },
        processesWithoutUsableWindowsProvider: { candidates in
            Set(candidates.filter { processID in
                AppBarPresentation.hasNoUsableWindows(status: .success, windows: minimizedByProcess[processID]) { $0 }
            })
        })
    let backend = VisualShortcutsBackend()
    backend.items.append(AppShortcut(bundleId: antigravity.bundleID, name: "Antigravity"))
    let state = ShellState()
    let controller = AppBarController(
        state: state,
        backend: backend,
        presentation: presentation,
        enableGlobalGestures: false,
        statusBoundaryProvider: { screen, _ in screen.frame.maxX - 280 }
    )
    defer { controller.stop(); defaults.removePersistentDomain(forName: suite) }
    func waitFor(_ expected: Bool, bundleIDs: [String], attempts: Int = 100) async {
        for _ in 0..<attempts {
            let displayed = presentation.displayedItems(from: controller.store.items).map(\.bundleId)
            if controller.isVisible == expected && displayed == bundleIDs { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        fail("expected app bar visibility \(expected) with \(bundleIDs), got \(controller.isVisible) with \(presentation.visibleBundleIDs)")
    }
    let both = [chrome.bundleID, antigravity.bundleID]
    await waitFor(true, bundleIDs: both)
    let workspaceNotifications = NSWorkspace.shared.notificationCenter
    minimizedByProcess[chrome.processID] = []
    await waitFor(true, bundleIDs: [antigravity.bundleID], attempts: 300)
    minimizedByProcess[chrome.processID] = [false]
    await waitFor(true, bundleIDs: both, attempts: 300)

    running = [hiddenChrome, antigravity]
    workspaceNotifications.post(name: NSWorkspace.didHideApplicationNotification, object: NSWorkspace.shared)
    await waitFor(true, bundleIDs: [antigravity.bundleID])
    minimizedByProcess[antigravity.processID] = [true]
    await waitFor(false, bundleIDs: [], attempts: 300)
    minimizedByProcess[antigravity.processID] = [false]
    await waitFor(true, bundleIDs: [antigravity.bundleID], attempts: 300)
    running = [chrome, antigravity]
    workspaceNotifications.post(name: NSWorkspace.didUnhideApplicationNotification, object: NSWorkspace.shared)
    await waitFor(true, bundleIDs: both)
    guard controller.store.items == backend.items else { fail("temporarily hidden favorites must remain saved") }

    running = []
    workspaceNotifications.post(name: NSWorkspace.didTerminateApplicationNotification, object: NSWorkspace.shared)
    await waitFor(false, bundleIDs: [])
    running = [antigravity]
    workspaceNotifications.post(name: NSWorkspace.didLaunchApplicationNotification, object: NSWorkspace.shared)
    await waitFor(true, bundleIDs: [antigravity.bundleID])
    state.pointerEntered()
    await waitFor(false, bundleIDs: [antigravity.bundleID])
    state.pointerExited()
    await waitFor(true, bundleIDs: [antigravity.bundleID])
    presentation.toggle()
    await waitFor(false, bundleIDs: [antigravity.bundleID])
    presentation.toggle()
    await waitFor(true, bundleIDs: [antigravity.bundleID])
    await controller.store.save([], basedOn: controller.store.revision)
    await waitFor(false, bundleIDs: [])
}

// 辅助功能明确报告没有窗口值时应隐藏收藏，读取失败或应用不支持窗口属性时应保留图标。
func testAppBarDistinguishesMissingWindowsFromFailedRead() {
    for (status, expected) in [(AXError.noValue, true), (.cannotComplete, false), (.attributeUnsupported, false)] {
        let unavailable = AppBarPresentation.hasNoUsableWindows(status: status, windows: [Bool]?.none) { $0 }
        guard unavailable == expected else { fail("unexpected app visibility for AX status \(status.rawValue)") }
    }
}

final class ReopenApplication: NSRunningApplication, @unchecked Sendable {
    override var bundleIdentifier: String? { "com.test.reopen" }
}

final class ReopenWorkspace: NSWorkspace {
    let app = ReopenApplication()
    var hasFrontmostApplication = true
    var requestedReopen = false
    var launchError: Error?
    override var frontmostApplication: NSRunningApplication? { hasFrontmostApplication ? app : nil }
    override func urlForApplication(withBundleIdentifier bundleIdentifier: String) -> URL? {
        URL(fileURLWithPath: "/Applications/ReopenFixture.app")
    }
    override func openApplication(at applicationURL: URL, configuration: NSWorkspace.OpenConfiguration,
                                  completionHandler: ((NSRunningApplication?, Error?) -> Void)? = nil) {
        requestedReopen = configuration.activates && !configuration.createsNewApplicationInstance
        completionHandler?(app, launchError)
    }
}

// 应用即使已在前台也应收到系统 reopen 请求来恢复窗口；非前台应用同样激活已有实例，打开失败必须返回错误。
@MainActor
func testApplicationReopenIncludesFrontmostApplication() async {
    let workspace = ReopenWorkspace()
    let launcher = MacQuickLaunchWorkspace(workspace: workspace)
    for frontmost in [true, false] {
        workspace.hasFrontmostApplication = frontmost
        workspace.requestedReopen = false
        do { try await launcher.activateApplication(bundleIdentifier: "com.test.reopen") }
        catch { fail("reopen fixture unexpectedly failed: \(error)") }
        guard workspace.requestedReopen else { fail("frontmost and inactive apps must both receive reopen") }
    }
    workspace.launchError = NSError(domain: "ReopenFixture", code: 1)
    var failed = false
    do { try await launcher.activateApplication(bundleIdentifier: "com.test.reopen") }
    catch { failed = true }
    guard failed else { fail("launch errors must reach the caller") }
}

func swipeEvent(x: Int32, y: Int32 = 0, phase: Int64 = 2, momentum: Int64 = 0,
                command: Bool = true, precise: Bool = true) -> NSEvent {
    let raw = CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line, wheelCount: 2,
                      wheel1: y, wheel2: x, wheel3: 0)!
    raw.flags = command ? .maskCommand : []
    raw.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
    raw.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
    raw.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
    return NSEvent(cgEvent: raw)!
}

// Command 横滑累计越过阈值后只触发一次，松开 Command 后的惯性仍被消费，下一次反向手势可以再次切换。
func testCommandSwipeConsumesOneGesture() {
    var recognizer = AppBarSwipeRecognizer()
    let first = recognizer.handle(swipeEvent(x: -10, phase: 1), enabled: true)
    guard first.consume && first.direction == nil else { fail("small horizontal motion should be captured without switching") }
    let next = recognizer.handle(swipeEvent(x: -20), enabled: true)
    guard next.consume && next.direction == 1 else { fail("horizontal threshold should select the next icon") }
    guard recognizer.handle(swipeEvent(x: -80), enabled: true).direction == nil else { fail("one gesture must switch only once") }
    _ = recognizer.handle(swipeEvent(x: 0, phase: 4), enabled: true)
    for phase: Int64 in [1, 2, 3] {
        let inertia = recognizer.handle(swipeEvent(x: -80, phase: 0, momentum: phase, command: false), enabled: true)
        guard inertia.consume && inertia.direction == nil else { fail("momentum must not leak or switch again") }
    }
    guard recognizer.handle(swipeEvent(x: 30, phase: 1), enabled: true).direction == -1 else {
        fail("a new reverse gesture should select the previous icon")
    }
}

// 应用栏放行普通滚动、Command 触控板竖滑和 Command 鼠标横向滚动，不可切换时也放行，滚动中途按 Command 或取消手势都不能切应用。
func testCommandSwipeLeavesOtherInputAlone() {
    for event in [swipeEvent(x: -40, phase: 1, command: false), swipeEvent(x: 0, y: -40, phase: 1),
                  swipeEvent(x: -40, phase: 0, precise: false)] {
        var recognizer = AppBarSwipeRecognizer()
        let result = recognizer.handle(event, enabled: true)
        guard !result.consume && result.direction == nil else { fail("unrelated scrolling must pass through") }
    }
    var disabled = AppBarSwipeRecognizer()
    guard !disabled.handle(swipeEvent(x: -40, phase: 1), enabled: false).consume else { fail("disabled bar must not intercept") }
    var lateCommand = AppBarSwipeRecognizer()
    _ = lateCommand.handle(swipeEvent(x: -10, phase: 1, command: false), enabled: true)
    guard !lateCommand.handle(swipeEvent(x: -40), enabled: true).consume else { fail("Command pressed during scrolling must not capture it") }
    var cancelled = AppBarSwipeRecognizer()
    _ = cancelled.handle(swipeEvent(x: -10, phase: 1), enabled: true)
    guard cancelled.handle(swipeEvent(x: -50, phase: 8), enabled: true).direction == nil else { fail("cancelled gesture must not switch") }
}

// 按住 Command 时，连续向下滚动两次各选中下一个应用，向上滚动选中上一个；普通滚动、无位移和应用栏不可切换时都放行。
func testCommandMouseWheelSwitchesApplications() {
    var recognizer = AppBarSwipeRecognizer()
    for (delta, expected): (Int32, Int) in [(-1, 1), (-2, 1), (1, -1)] {
        let event = swipeEvent(x: 0, y: delta, phase: 0, precise: false)
        let result = recognizer.handle(event, enabled: true)
        guard result.consume && result.direction == expected else { fail("vertical wheel motion should select one app in its direction") }
    }
    for (event, enabled) in [
        (swipeEvent(x: 0, y: -1, phase: 0, command: false, precise: false), true),
        (swipeEvent(x: 0, y: 0, phase: 0, precise: false), true),
        (swipeEvent(x: 0, y: -1, phase: 0, precise: false), false),
    ] {
        let result = recognizer.handle(event, enabled: enabled)
        guard !result.consume && result.direction == nil else { fail("unused wheel events must pass through") }
    }
}

@MainActor
final class FakeSwipeAccess: AppBarSwipeAccess {
    var trusted = false
    var isRunning = false
    var canInstall = true
    var prompted = false
    var generation = 0
    func isTrusted(prompt: Bool) -> Bool { prompted = prompted || prompt; return trusted }
    func install(handler: @escaping (NSEvent) -> Bool) -> Bool {
        generation += 1
        isRunning = canInstall
        return isRunning
    }
    func remove() { isRunning = false }
}

// 未授权时记录缺少权限且不弹窗，用户授权后自动连接；失效的监听可自动重建，撤销授权后停止监听，只有主动授权才触发系统提示。
@MainActor
func testSwipePermissionRecovery() {
    let access = FakeSwipeAccess()
    let monitor = AppBarSwipeMonitor(access: access)
    monitor.start()
    guard monitor.status == .needsPermission && access.generation == 0 && !access.prompted else { fail("permission polling must not prompt or install") }
    monitor.start(prompt: true)
    guard access.prompted && monitor.status == .needsPermission else { fail("requesting permission must not assume a grant") }
    access.trusted = true
    monitor.start()
    guard monitor.isRunning && access.generation == 1 else { fail("grant should automatically connect") }
    monitor.start()
    guard access.generation == 1 else { fail("healthy connection should be reused") }
    access.isRunning = false
    monitor.start()
    guard monitor.isRunning && access.generation == 2 else { fail("disabled tap must be replaced") }
    access.trusted = false
    monitor.start()
    guard monitor.status == .needsPermission && !access.isRunning else { fail("revoked grant must stop interception") }
    access.trusted = true
    access.canInstall = false
    monitor.start()
    guard monitor.status == .unavailable else { fail("tap failure must not be mistaken for missing permission") }
    access.canInstall = true
    monitor.start()
    guard monitor.isRunning else { fail("transient failure should recover without user action") }
    monitor.stop()
    guard monitor.status == .stopped && !access.isRunning else { fail("stop must release the listener") }
}

final class UsageVisualBackend: ShellBackendClient {
    let codexOpen: Bool
    let grokOpen: Bool
    let appOpen: Bool
    var working: Bool
    var revision: UInt64 = 1

    let codexPercent: Int?
    let codexWindowMinutes: Int
    var approvalThreadId: String?

    init(codexOpen: Bool, grokOpen: Bool, appOpen: Bool, working: Bool, codexPercent: Int? = 100, codexWindowMinutes: Int = 10080) {
        self.codexPercent = codexPercent
        self.codexWindowMinutes = codexWindowMinutes
        self.codexOpen = codexOpen
        self.grokOpen = grokOpen
        self.appOpen = appOpen
        self.working = working
    }
    func start() async throws {}
    func stop() {}
    func loadState() async throws -> SurfaceState {
        SurfaceState(revision: revision,
            antigravity: AntigravitySnapshot(isAppRunning: appOpen, isWorking: working, weeklyQuota: CodexUsageSnapshot(status: .available, primary: CodexUsageWindow(remainingPercent: 92, windowDurationMinutes: 10080))),
            codex: CodexUsageSnapshot(status: codexPercent == nil ? .unavailable : .available,
                primary: codexPercent.map { CodexUsageWindow(remainingPercent: $0, windowDurationMinutes: codexWindowMinutes) }, isAppRunning: codexOpen),
            grok: CodexUsageSnapshot(status: .available, primary: CodexUsageWindow(remainingPercent: 100, windowDurationMinutes: 10080), isAppRunning: grokOpen),
            activity: CodexActivitySnapshot(status: .available, isWorking: working, approvalThreadId: approvalThreadId, completionEvent: CodexCompletionEvent(
                id: "visual-long-task", threadId: "visual-thread",
                title: "一个很长的任务标题应当让出空间，确保两个来源的剩余百分比始终完整显示而不被截断",
                completedAt: 1)))
    }
}

// 等待授权时即使额度不可用也要在折叠和展开状态画出黄色标志，普通工作和仅有完成记录时都不能出现。
@MainActor
func testApprovalIndicator() async {
    for (working, waiting) in [(true, true), (true, false), (false, false)] {
        let backend = UsageVisualBackend(codexOpen: true, grokOpen: false, appOpen: false, working: working, codexPercent: nil)
        if waiting { backend.approvalThreadId = "019d1f61-0dd7-7dd1-b6f4-0d64c4c162a1" }
        let state = ShellState(backend: backend)
        state.start()
        defer { state.stop() }
        for _ in 0..<100 {
            if state.surfaceState.revision == 1 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        for expanded in [false, true] {
            if expanded { state.expand() }
            let lane = JunimoPanelLayout.collapsedCapsuleLaneWidth(showsCodex: true, showsGrok: false, showsAntigravity: false)
            let size = expanded
                ? CGSize(width: JunimoPanelLayout.expandedWidth, height: JunimoPanelLayout.expandedHeight)
                : CGSize(width: lane + 2 * JunimoPanelLayout.collapsedNotchClearance, height: 33)
            let bitmap = render(JunimoSurfaceView(state: state).frame(width: size.width, height: size.height), size: size)
            var amber = 0
            for x in 0..<(expanded ? bitmap.pixelsWide / 2 : bitmap.pixelsWide) {
                for y in 0..<bitmap.pixelsHigh {
                    if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                       color.redComponent > 0.9, color.greenComponent > 0.68, color.blueComponent < 0.36 { amber += 1 }
                }
            }
            guard (amber > 30) == waiting else { fail("授权标志不符 expanded=\(expanded) waiting=\(waiting) amber=\(amber)") }
        }
    }
}

// Codex（薄荷绿）、Grok Bot（杏橙）与 Antigravity（紫）三个圆环均仅在各自运行时显示，未运行时即使已有额度缓存也应隐藏，折叠和展开的表现一致。
@MainActor
func testUsageRingsRender(codexOpen: Bool, grokOpen: Bool, appOpen: Bool, working: Bool, codexPercent: Int? = 100, codexWindowMinutes: Int = 10080) async {
    let state = ShellState(backend: UsageVisualBackend(codexOpen: codexOpen, grokOpen: grokOpen, appOpen: appOpen, working: working,
        codexPercent: codexPercent, codexWindowMinutes: codexWindowMinutes))
    state.start()
    defer { state.stop() }
    for _ in 0..<100 {
        if state.surfaceState.revision == 1 { break }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    guard state.surfaceState.revision == 1 else { fail("usage fixture did not load") }
    for expanded in [false, true] {
        if expanded { state.expand() }
        let size = expanded
            ? CGSize(width: JunimoPanelLayout.expandedWidth, height: JunimoPanelLayout.expandedHeight)
            : CGSize(width: JunimoPanelLayout.collapsedCapsuleLaneWidth(showsCodex: codexOpen, showsGrok: grokOpen, showsAntigravity: appOpen) + JunimoPanelLayout.collapsedNotchClearance * 2, height: 33)
        let bitmap = render(JunimoSurfaceView(state: state, launcher: QuickLauncher(workspace: VisualFakeWorkspace())).frame(width: size.width, height: size.height), size: size)
        var mint = 0
        var brightNeutral = 0
        var highlight = 0
        var orange = 0
        var purple = 0
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), color.alphaComponent > 0.5 else { continue }
                let minChannel = min(color.redComponent, color.greenComponent, color.blueComponent)
                let maxChannel = max(color.redComponent, color.greenComponent, color.blueComponent)
                if color.greenComponent > 0.62 && color.redComponent < 0.44 && color.blueComponent < 0.72 { mint += 1 }
                if minChannel > 0.85 && maxChannel - minChannel < 0.10 { brightNeutral += 1 }
                if color.redComponent > 0.54 && color.greenComponent > 0.81 && color.greenComponent > color.blueComponent + 0.08 && color.blueComponent > color.redComponent + 0.05 { highlight += 1 }
                if color.redComponent > 0.75 && color.greenComponent > 0.60 && color.blueComponent < 0.48 { orange += 1 }
                if color.redComponent > 0.5 && color.redComponent > color.greenComponent + 0.05 && color.blueComponent > color.redComponent + 0.06 { purple += 1 }
            }
        }
        if !expanded {
            if !appOpen || !working {
                guard brightNeutral == 0 else { fail("Antigravity 空闲或未运行时不应出现近白高光") }
            }
            if codexOpen && codexWindowMinutes == 10080 && (codexPercent ?? 0) > 0 {
                guard mint > 8 else { fail("Codex 薄荷绿弧身不可见") }
                if !grokOpen && !appOpen {
                    guard working ? highlight >= 2 : highlight == 0 else { fail("Codex 弧头高光异常，浅绿像素 \(highlight)") }
                }
            } else {
                guard mint == 0 else { fail("没有剩余额度时不应画出绿色额度弧身") }
                let showsWorkDot = codexOpen && working
                guard showsWorkDot == (highlight > 0) else { fail("工作点显示异常，浅绿像素 \(highlight)") }
            }
        }
        guard grokOpen ? orange > 8 : orange == 0 else { fail("unexpected Grok orange ring visibility: grokOpen=\(grokOpen) orange=\(orange)") }
        guard appOpen ? purple > 3 : purple == 0 else { fail("unexpected Antigravity purple ring visibility: appOpen=\(appOpen) purple=\(purple)") }
        guard codexOpen && grokOpen && appOpen else { continue }
        let suffix = working ? "working" : "idle"
        let path = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/direct/usage-\(expanded ? "expanded" : "collapsed")-\(suffix).png")
        guard let png = bitmap.representation(using: .png, properties: [:]) else { fail("usage preview could not encode") }
        do { try png.write(to: path) } catch { fail("usage preview could not save") }
    }
}

// 绿色和紫色半圈工作弧转到相反方向时，高光应随弧头换边，另一端的圆帽保持半透明。
@MainActor
func testOnlyLeadingCapIsHighlighted() {
    let size = CGSize(width: 16, height: 16)
    let palettes: [(name: String, palette: UsageRingPalette, red: CGFloat, green: CGFloat)] = [
        ("Codex", .codex, 0.53, 0.82),
        ("Antigravity", .antigravity, 0.91, 0.88)
    ]
    for (name, palette, red, green) in palettes {
        for degrees in [0.0, 180.0] {
            let stroke = RotatingQuotaStroke(fraction: 0.5, palette: palette, degrees: degrees)
            let bitmap = render(stroke.frame(width: size.width, height: size.height), size: size)
            var headPixels = 0
            var tailPixels = 0
            var tailOpacity: CGFloat = 0
            for x in 0..<bitmap.pixelsWide {
                let unitX = (CGFloat(x) + 0.5) / CGFloat(bitmap.pixelsWide)
                guard unitX < 0.2 || unitX > 0.8 else { continue }
                for y in 0..<bitmap.pixelsHigh {
                    let unitY = (CGFloat(y) + 0.5) / CGFloat(bitmap.pixelsHigh)
                    guard abs(unitY - 0.5) < 0.08,
                          let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    let isHead = (unitX < 0.5) == (degrees == 0)
                    if !isHead { tailOpacity = max(tailOpacity, color.alphaComponent) }
                    guard
                          color.alphaComponent > 0.8, color.redComponent > red,
                          color.greenComponent > green else { continue }
                    if isHead { headPixels += 1 } else { tailPixels += 1 }
                }
            }
            guard headPixels > 0 && tailPixels == 0 && (0.45...0.68).contains(tailOpacity) else {
                fail("\(name) 工作弧转到 \(degrees)° 时，弧头有 \(headPixels) 个亮像素，弧尾有 \(tailPixels) 个，尾端不透明度 \(tailOpacity)")
            }
        }
    }
}

// 胶囊命中计算应对中心与直边内部返回 true，对圆角外侧和越界坐标返回 false，与 AppKit 视觉轮廓一致。
func testAppBarCapsuleHitTesting() {
    let size = NSSize(width: 120, height: 30)
    guard AppBarController.capsuleContains(point: NSPoint(x: 60, y: 15), in: size) else { fail("capsule center must hit") }
    guard AppBarController.capsuleContains(point: NSPoint(x: 15, y: 1), in: size) else { fail("straight edge inside capsule must hit") }
    guard !AppBarController.capsuleContains(point: NSPoint(x: 1, y: 1), in: size) else { fail("outside rounded corner must pass through") }
    guard !AppBarController.capsuleContains(point: NSPoint(x: 119, y: 29), in: size) else { fail("outside top-right corner must pass through") }
    guard !AppBarController.capsuleContains(point: NSPoint(x: -1, y: 15), in: size) else { fail("out-of-bounds point must pass through") }
}

Task { @MainActor in
    if CommandLine.arguments.dropFirst() == ["--perf-rings"] {
        do { try await measureRingPerformance(); exit(0) }
        catch { fail("圆环性能采样失败，\(error)") }
    }
    if CommandLine.arguments.dropFirst() == ["--ring-transition"] {
        do { try await testRingTransitions(); exit(0) }
        catch { fail("圆环启停检查失败，\(error)") }
    }
    testOnlyLeadingCapIsHighlighted()
    testAppBarCapsuleHitTesting()
    await testUsageRingsRender(codexOpen: false, grokOpen: false, appOpen: false, working: false)
    await testUsageRingsRender(codexOpen: true, grokOpen: false, appOpen: false, working: false)
    // 满额和半额工作时，折叠环都应同时画出薄荷绿弧身和可分辨的浅绿弧头。
    for percent in [100, 50] {
        await testUsageRingsRender(codexOpen: true, grokOpen: false, appOpen: false, working: true, codexPercent: percent)
    }
    await testUsageRingsRender(codexOpen: true, grokOpen: true, appOpen: false, working: false)
    await testUsageRingsRender(codexOpen: true, grokOpen: true, appOpen: true, working: false)
    await testUsageRingsRender(codexOpen: true, grokOpen: true, appOpen: true, working: true)
    // 工作时额度为零或读取失败仍有浅绿工作点；工作结束后不再显示工作点。
    for percent: Int? in [0, nil] {
        await testUsageRingsRender(codexOpen: true, grokOpen: false, appOpen: false, working: true, codexPercent: percent)
        await testUsageRingsRender(codexOpen: true, grokOpen: false, appOpen: false, working: false, codexPercent: percent)
    }
    // 若旧后端只提供剩余 100% 的 5 小时额度，界面应显示周额度未知，只有任务运行时显示工作点。
    for working in [false, true] {
        await testUsageRingsRender(codexOpen: true, grokOpen: false, appOpen: false, working: working, codexWindowMinutes: 300)
    }
    testSwipePermissionRecovery()
    testCommandSwipeConsumesOneGesture()
    testCommandSwipeLeavesOtherInputAlone()
    testCommandMouseWheelSwitchesApplications()
    await testApplicationReopenIncludesFrontmostApplication()
    await testAppBarLayoutAndActiveHighlight()
    testAppBarDistinguishesMissingWindowsFromFailedRead()
    await testAppBarWindowVisibility()
    testExpandedPanelKeepsRoundedCornersTransparent()
    testCompanionRendersVisibleAccentContent()
    testCompanionKeepsReadableTypography()
    await testCollapsedControlsKeepNotchTriggerClear()
    await testApprovalIndicator()
    print("Junimo companion visual regression tests passed")
    exit(0)
}
if ["--perf-rings", "--ring-transition"].contains(CommandLine.arguments.last ?? "") {
    NSApplication.shared.run()
} else {
    RunLoop.main.run()
}
