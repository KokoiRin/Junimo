import AppKit
import Combine
import CoreGraphics
import JunimoCore
import QuartzCore
import SwiftUI

final class JunimoPanel: NSPanel {
    // 可成为 key window 以保持快捷按钮交互；它仍不是主窗口。
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class NotchHostingView: NSHostingView<JunimoSurfaceView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? {
        super.menu(for: event) ?? menu
    }
}

@MainActor
final class NotchPanelController {
    private let state: ShellState
    private let quickLaunchStore: QuickLaunchConfigurationStore
    private let panel: JunimoPanel
    private var laneWidth = JunimoPanelLayout.collapsedCapsuleLaneWidth(showsCodex: false, showsGrok: false, showsAntigravity: false)
    private var auditTask: Task<Void, Never>?
    private var ringObservation: AnyCancellable?
    private var laneObservation: AnyCancellable?
    private let expandedSize = NSSize(
        width: JunimoPanelLayout.expandedWidth,
        height: JunimoPanelLayout.expandedHeight
    )
    private let topWindowLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow)))
    private var screenChangeObserver: NSObjectProtocol?

    var isVisible: Bool {
        panel.isVisible
    }

    convenience init(state: ShellState, menu: NSMenu) {
        self.init(state: state, menu: menu, quickLaunchStore: QuickLaunchConfigurationStore())
    }

    init(state: ShellState, menu: NSMenu, quickLaunchStore: QuickLaunchConfigurationStore) {
        self.state = state
        self.quickLaunchStore = quickLaunchStore
        quickLaunchStore.start()
        panel = JunimoPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.ignoresMouseEvents = false
        panel.animationBehavior = .none
        panel.level = topWindowLevel
        let hostingView = NotchHostingView(
            rootView: JunimoSurfaceView(state: state, quickLaunchStore: quickLaunchStore)
        )
        hostingView.sizingOptions = []
        panel.contentView = hostingView
        panel.contentView?.menu = menu

        state.expansionDidChange = { [weak self] expanded in
            // ShellState 已在主线程；同步调整窗口，避免大视图先在旧 frame 中短暂绘制。
            self?.resize(expanded: expanded)
            self?.scheduleRingAudit()
        }

        ringObservation = state.$surfaceState.sink { [weak self] _ in self?.scheduleRingAudit() }
        laneObservation = state.$surfaceState
            .map { JunimoPanelLayout.collapsedCapsuleLaneWidth(showsCodex: $0.showsCodex, showsGrok: $0.showsGrok, showsAntigravity: $0.showsAntigravity) }
            .removeDuplicates()
            .sink { [weak self] _ in
                // @Published 在 willSet 投递；延后到主线程下一轮，等 surfaceState 赋值完成再同步调整窗口与视图。
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let current = self.state.surfaceState
                    let width = JunimoPanelLayout.collapsedCapsuleLaneWidth(
                        showsCodex: current.showsCodex,
                        showsGrok: current.showsGrok,
                        showsAntigravity: current.showsAntigravity
                    )
                    guard self.laneWidth != width else { return }
                    self.laneWidth = width
                    if !self.state.isExpanded {
                        self.resize(expanded: false)
                    }
                }
            }

        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.resize(expanded: self.state.isExpanded)
                self.panel.orderFrontRegardless()
            }
        }
    }

    deinit {
        if let screenChangeObserver {
            NotificationCenter.default.removeObserver(screenChangeObserver)
        }
    }

    func show() {
        let shouldFadeIn = !panel.isVisible
        resize(expanded: state.isExpanded)
        if shouldFadeIn {
            panel.alphaValue = 0
        }
        panel.orderFrontRegardless()
        if shouldFadeIn {
            fadeIn()
        }
    }

    func expandAndShow() {
        state.expand()
        show()
    }

    private func scheduleRingAudit() {
        auditTask?.cancel()
        auditTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self, let root = panel.contentView?.layer else { return }
            RingMotion.audit(in: root, snapshot: state.surfaceState, expanded: state.isExpanded,
                             reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        }
    }

    func stop() {
        auditTask?.cancel()
        ringObservation?.cancel()
        if let root = panel.contentView?.layer {
            for arc in RingMotion.spinning(in: root) { RingMotion.stop(arc, reason: "quit") }
        }
        quickLaunchStore.stop()
        panel.orderOut(nil)
    }

    func openQuickLaunchConfiguration() {
        quickLaunchStore.reloadFromDisk()
        NSWorkspace.shared.open(quickLaunchStore.fileURL)
    }

    private func resize(expanded: Bool) {
        guard let screen = JunimoScreenGeometry.targetScreen() else {
            panel.setFrame(NSRect(origin: .zero, size: size(on: nil, expanded: expanded)), display: true, animate: false)
            return
        }
        if let host = panel.contentView as? NSHostingView<JunimoSurfaceView> {
            let clearance = JunimoScreenGeometry.notchClearance(on: screen)
            if host.rootView.notchClearance != clearance { host.rootView.notchClearance = clearance }
        }
        let frame = panelFrame(on: screen, expanded: expanded)
        panel.level = topWindowLevel
        panel.setFrame(frame, display: true, animate: false)
        panel.contentView?.needsLayout = true
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    private func panelFrame(on screen: NSScreen, expanded: Bool) -> NSRect {
        let screenFrame = screen.frame
        let size = size(on: screen, expanded: expanded)
        return NSRect(
            x: expanded ? screenFrame.midX - size.width / 2 : screenFrame.midX - JunimoScreenGeometry.notchClearance(on: screen) - laneWidth,
            y: screenFrame.maxY - size.height,
            width: size.width,
            height: size.height
        )
    }

    private func size(on screen: NSScreen?, expanded: Bool) -> NSSize {
        guard !expanded else { return expandedSize }
        guard let screen else {
            return NSSize(width: laneWidth + JunimoPanelLayout.collapsedNotchClearance * 2, height: NotchPanelMetrics.minimumCollapsedHeight)
        }
        return NSSize(
            width: laneWidth + JunimoScreenGeometry.notchClearance(on: screen) * 2,
            height: NotchPanelMetrics.collapsedHeight(
                screenTop: screen.frame.maxY,
                visibleTop: screen.visibleFrame.maxY
            )
        )
    }

    private func fadeIn() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }
}
