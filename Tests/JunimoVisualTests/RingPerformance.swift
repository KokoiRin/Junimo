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

// 同一面板连续两次从工作切到空闲，每次都应移除旋转动画，日志应能配对并给出持续时间。
@MainActor
func testRingTransitions() async throws {
    NSApplication.shared.setActivationPolicy(.accessory)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    RingLog.start(in: dir)
    let panel = NSPanel(contentRect: NSRect(x: 8, y: 8, width: 230, height: 33),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.ignoresMouseEvents = true
    panel.hidesOnDeactivate = false
    let backend = UsageVisualBackend(codexOpen: true, grokOpen: false, appOpen: false, working: true, codexPercent: 77)
    let state = ShellState(backend: backend, pollIntervalNanoseconds: 50_000_000)
    let view = JunimoSurfaceView(state: state, launcher: QuickLauncher(workspace: VisualFakeWorkspace()))
        .allowsHitTesting(false).frame(width: 230, height: 33)
    panel.contentView = NSHostingView(rootView: view)
    panel.orderFrontRegardless()
    state.start()
    defer { state.stop(); panel.orderOut(nil) }
    let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    for working in [true, false, true, false] {
        backend.working = working
        backend.revision += 1
        try await Task.sleep(for: .milliseconds(550))
        guard state.surfaceState.activity.isWorking == working, let root = panel.contentView?.layer else {
            fail("未取得对应的圆环状态")
        }
        try await checkRingMotion(in: panel, working: working && !reduced)
        RingMotion.audit(in: root, snapshot: state.surfaceState, expanded: false, reduced: reduced)
    }
    // 空闲后若仍有残留的 Codex 动画，巡检应记录异常并只移除绿环，保留其他助手的旋转。
    let root = CALayer(), old = CALayer(), other = CALayer()
    root.addSublayer(old)
    root.addSublayer(other)
    RingMotion.start(old, name: "codex.stale")
    RingMotion.start(other, name: "antigravity.busy")
    RingMotion.audit(in: root, snapshot: state.surfaceState, expanded: false, reduced: false)
    guard RingMotion.spinning(in: root) == [other] else { fail("空闲清理误伤其他圆环或未清理绿环") }
    RingMotion.stop(other, reason: "quit")
    RingLog.stop()
    let data = try Data(contentsOf: dir.appendingPathComponent("ring-shell.jsonl"))
    let rows = try data.split(separator: 10).map { try JSONSerialization.jsonObject(with: Data($0)) as! [String: Any] }
    let motion = rows.filter { ($0["event"] as? String)?.hasPrefix("spin_") == true }
    guard rows.filter({ $0["event"] as? String == "mismatch" }).count == 1,
          motion.count == (reduced ? 4 : 8),
          motion.suffix(2).first?["reason"] as? String == "audit",
          !String(decoding: data, as: UTF8.self).contains("visual-thread") else { fail("圆环诊断记录不符合预期") }
    for i in stride(from: 0, to: motion.count - 4, by: 2) {
        let start = motion[i], stop = motion[i + 1]
        guard start["event"] as? String == "spin_start", stop["event"] as? String == "spin_stop",
              start["layer"] as? String == stop["layer"] as? String, stop["removed"] as? Bool == true,
              let duration = stop["duration_ms"] as? Int, duration > 0,
              let begin = start["ms"] as? Int, let end = stop["ms"] as? Int, end > begin else {
            fail("开转和停转未配对或缺少时间")
        }
        print("Codex ring start_ms=\(begin) stop_ms=\(end) duration_ms=\(duration)")
    }
    print("Junimo ring transition tests passed")
}
