import AppKit
import Darwin
import JunimoCore
import SwiftUI

// 折叠面板工作时弧线应顺时针绕自身圆心转动，切回静止后不应留下持续运转的图层。
@MainActor
private func checkRingMotion(in panel: NSPanel, working: Bool) async throws {
    func findArc(_ layer: CALayer) -> CALayer? {
        if layer.animation(forKey: "quotaRotation") != nil { return layer }
        for child in layer.sublayers ?? [] {
            if let arc = findArc(child) { return arc }
        }
        return nil
    }
    guard let root = panel.contentView?.layer else { fail("未找到折叠面板图层") }
    let arc = findArc(root)
    if !working {
        guard arc == nil else { fail("静止圆环仍在旋转") }
        return
    }
    guard let arc, arc.contents != nil, let first = arc.presentation()?.transform else {
        fail("未找到可见的工作弧")
    }
    try await Task.sleep(for: .milliseconds(200))
    guard let frame = arc.presentation(), let parent = frame.superlayer else { fail("工作弧已消失") }
    let center = frame.convert(CGPoint(x: frame.bounds.midX, y: frame.bounds.midY), to: parent)
    let current = frame.transform
    guard abs(center.x - parent.bounds.midX) < 0.1, abs(center.y - parent.bounds.midY) < 0.1,
          first.m11 * current.m12 - first.m12 * current.m11 < -0.1 else {
        fail("工作弧没有顺时针绕圆心转动")
    }
}

// 固定为同一枚半满的 Codex 绿环，交替采样静止与工作状态，比较真实折叠视图的进程 CPU。
@MainActor
func measureRingPerformance() async throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    guard let screen = NSScreen.main else { fail("圆环性能检查需要已登录的图形桌面") }
    guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { fail("系统已启用减弱动态效果，无法测量转动开销") }
    let frame = screen.visibleFrame
    let panel = NSPanel(contentRect: NSRect(x: frame.minX + 8, y: frame.minY + 8, width: 230, height: 33),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.level = .floating
    panel.ignoresMouseEvents = true
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    defer { panel.orderOut(nil) }

    var samples: [String: [Double]] = [:]
    for working in [false, true, true, false, false, true] {
        let state = ShellState(backend: UsageVisualBackend(codexOpen: true, grokOpen: false, appOpen: false,
                                                           working: working, codexPercent: 50))
        state.start()
        for _ in 0..<100 {
            if state.surfaceState.revision == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        state.stop()
        guard state.surfaceState.showsCodex, state.surfaceState.activity.isWorking == working else {
            fail("圆环采样状态未就绪")
        }
        let view = JunimoSurfaceView(state: state, launcher: QuickLauncher(workspace: VisualFakeWorkspace()))
            .allowsHitTesting(false)
            .frame(width: 230, height: 33)
        panel.contentView = NSHostingView(rootView: view)
        panel.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(800))
        try await checkRingMotion(in: panel, working: working)
        if !working { try await Task.sleep(for: .milliseconds(200)) }
        guard panel.occlusionState.contains(.visible), !state.isExpanded else {
            fail("无法采样折叠态圆环，窗口可见 \(panel.occlusionState.contains(.visible))，面板展开 \(state.isExpanded)")
        }
        let start = ProcessInfo.processInfo.systemUptime
        let cpu = clock()
        try await Task.sleep(for: .seconds(5))
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        guard elapsed < 6, panel.occlusionState.contains(.visible), !state.isExpanded else {
            fail("采样中断，请保持屏幕解锁后重试")
        }
        let percent = 100 * Double(clock() - cpu) / Double(CLOCKS_PER_SEC) / elapsed
        samples[working ? "ring_work" : "ring_idle", default: []].append(percent)
    }
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { fail("无法读取圆环进程峰值内存") }
    samples["ring_peak_rss"] = [Double(usage.ru_maxrss) / 1048576]
    samples["scale"] = [panel.backingScaleFactor]
    samples["refresh_hz"] = [Double(screen.maximumFramesPerSecond)]
    print(String(decoding: try JSONEncoder().encode(samples), as: UTF8.self))
}
