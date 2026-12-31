import AppKit
import JunimoCore
import OSLog
import QuartzCore
import SwiftUI

// JunimoSurfaceView 在折叠用量圆环与展开 companion 面板之间切换。
@MainActor
struct JunimoSurfaceView: View {
    @ObservedObject var state: ShellState
    @ObservedObject var quickLaunchStore: QuickLaunchConfigurationStore
    var notchClearance: CGFloat = JunimoPanelLayout.collapsedNotchClearance
    private let launcher: QuickLauncher

    init(
        state: ShellState,
        launcher: QuickLauncher = QuickLauncher(workspace: MacQuickLaunchWorkspace())
    ) {
        self.state = state
        self.quickLaunchStore = QuickLaunchConfigurationStore()
        self.launcher = launcher
    }

    init(
        state: ShellState,
        quickLaunchStore: QuickLaunchConfigurationStore,
        launcher: QuickLauncher = QuickLauncher(workspace: MacQuickLaunchWorkspace())
    ) {
        self.state = state
        self.quickLaunchStore = quickLaunchStore
        self.launcher = launcher
    }

    var body: some View {
        if state.isExpanded {
            expanded
                .onHover { inside in
                    inside ? state.pointerEntered() : state.pointerExited()
                }
        } else {
            collapsed
        }
    }

    // 展开时把等待授权的入口放在任务状态处，不挤占用量卡片。
    private var expanded: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                JunimoAppIcon()
                    .frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Junimo")
                        .font(.system(size: JunimoTypography.pageTitle, weight: .semibold))
                    if let thread = approvalThread {
                        approvalButton(thread: thread, expanded: true)
                    } else {
                        Text(activitySummary)
                            .font(.system(size: JunimoTypography.caption, weight: .medium))
                            .foregroundStyle(activityColor.opacity(0.78))
                            .lineLimit(1)
                    }
                }
                Spacer()
                HStack(spacing: 8) {
                    if state.surfaceState.showsCodex {
                        usageCard("Codex 周额度", usage: codexWeeklyUsage, palette: .codex, working: codexWorking)
                    }
                    if state.surfaceState.showsGrok {
                        usageCard("Grok Bot", usage: state.surfaceState.grok, palette: .grok)
                    }
                }
                .layoutPriority(1)
            }

            Rectangle()
                .fill(.white.opacity(0.08))
                .frame(height: 1)
                .padding(.vertical, 18)

            HStack(spacing: 8) {
                Text("快速打开")
                    .font(.system(size: JunimoTypography.caption, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.46))
                if let error = quickLaunchStore.lastErrorDescription {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange.opacity(0.9))
                        .help(error)
                }
                Spacer()
                if state.surfaceState.showsAntigravity {
                    antigravityRing
                    Text(antigravitySummary)
                        .font(.system(size: JunimoTypography.caption, weight: .medium))
                        .foregroundStyle(.white.opacity(0.62))
                }
            }
            .padding(.bottom, 10)

            shortcutRow
        }
        .padding(.horizontal, 24)
        .padding(.top, 22)
        .padding(.bottom, 20)
        .frame(width: JunimoPanelLayout.expandedWidth, height: JunimoPanelLayout.expandedHeight)
        .foregroundStyle(.white.opacity(0.92))
        .background(JunimoPanelBackground())
        .overlay(
            TopAttachedPanelShape(bottomRadius: 22)
                .stroke(.white.opacity(0.12), lineWidth: 1)
        )
        .clipShape(TopAttachedPanelShape(bottomRadius: 22))
        .accessibilityIdentifier("companion.surface")
    }

    @ViewBuilder
    private var shortcutRow: some View {
        if quickLaunchStore.commands.count <= 4 {
            HStack(spacing: 10) {
                ForEach(quickLaunchStore.commands) { command in
                    shortcutButton(command)
                }
            }
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(quickLaunchStore.commands) { command in
                        shortcutButton(command)
                            .frame(width: 112)
                    }
                }
            }
            .frame(height: 74)
        }
    }

    private var antigravitySummary: String {
        let activity = state.surfaceState.antigravity?.isWorking.map { $0 ? "正在工作" : "空闲" } ?? "状态未知"
        let weekly = state.surfaceState.antigravity?.weeklyQuota
        let remaining = weekly?.primary == nil ? "未知" : weekly?.compactSummary ?? "未知"
        return "Antigravity " + activity + " · Gemini 周额度剩余 " + remaining
    }

    private var antigravityRing: some View {
        Group {
            if let weekly = state.surfaceState.antigravity?.weeklyQuota, weekly.status == .available {
                usageRing(weekly, palette: .antigravity, working: state.surfaceState.antigravity?.isWorking == true,
                          onWorkingAppearance: logAntigravityWorkingRing)
            } else {
                ZStack {
                    Circle().strokeBorder(UsageRingPalette.antigravity.idle.opacity(0.38), lineWidth: ringStroke)
                    if state.surfaceState.antigravity?.isWorking == true {
                        WorkingQuotaArc(fraction: 0.35, palette: .antigravity, onAppearance: logAntigravityWorkingRing)
                    }
                }
            }
        }
        .frame(width: ringDiameter, height: ringDiameter)
        .help(antigravitySummary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(antigravitySummary)
    }

    private static let antigravityLogger = Logger(subsystem: "local.junimo.shell", category: "antigravity-activity")

    private func logAntigravityWorkingRing(reduceMotion: Bool) {
        Self.antigravityLogger.notice("Antigravity working ring appeared expanded=\(state.isExpanded) reduced_motion=\(reduceMotion)")
    }

    private var approvalThread: String? {
        state.surfaceState.showsCodex ? state.surfaceState.activity.approvalThreadId : nil
    }

    private var codexWorking: Bool { state.surfaceState.activity.isWorking == true && approvalThread == nil }

    private func approvalButton(thread: String, expanded: Bool) -> some View {
        Button {
            launcher.openCodexTask(threadID: thread)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.black, Color(red: 1, green: 0.78, blue: 0.22))
                    .font(.system(size: ringDiameter, weight: .semibold))
                    .frame(width: ringDiameter, height: ringDiameter)
                if expanded {
                    Text("等待授权 ↗")
                        .font(.system(size: JunimoTypography.caption, weight: .semibold))
                        .foregroundStyle(.yellow)
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("打开等待授权的 Codex 会话")
        .accessibilityLabel("打开等待授权的 Codex 会话")
        .accessibilityIdentifier("codex.approval")
    }
    private var codexWeeklyUsage: CodexUsageSnapshot {
        let usage = state.surfaceState.codex
        // 旧版 v7 后端可能仍在 primary 中返回 5 小时额度。
        if usage.status == .available && usage.primary?.windowDurationMinutes != 7 * 24 * 60 {
            return CodexUsageSnapshot(status: .unavailable, message: "未找到 Codex 周额度")
        }
        return usage
    }

    private func usageCard(_ name: String, usage: CodexUsageSnapshot, palette: UsageRingPalette, working: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("\(name) 剩余")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.48))
            HStack(spacing: 7) {
                usageRing(usage, palette: palette, working: working)
                Text(usage.compactSummary)
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(statusColor(usage, accent: palette.idle))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 54)
        .fixedSize(horizontal: true, vertical: false)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(.white.opacity(0.08), lineWidth: 1))
        .help(usageHelp(name, usage: usage, working: working))
    }

    private func shortcutButton(_ command: QuickLaunchCommand) -> some View {
        Button {
            _ = launcher.open(command)
        } label: {
            VStack(spacing: 8) {
                Image(systemName: command.systemImage)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(junimoAccent)
                Text(command.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 74)
            .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(.white.opacity(0.08), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("shortcut.\(command.id)")
    }

    private var collapsed: some View {
        let laneWidth = JunimoPanelLayout.collapsedCapsuleLaneWidth(
            showsCodex: state.surfaceState.showsCodex,
            showsGrok: state.surfaceState.showsGrok,
            showsAntigravity: state.surfaceState.showsAntigravity
        )
        return HStack(spacing: 0) {
            if state.surfaceState.visibleAgentRingCount > 0 {
                agentUsageCapsule
                    .frame(width: laneWidth, alignment: .trailing)
            }
            notchHoverTrigger
        }
        .frame(width: laneWidth + notchClearance * 2)
        .frame(maxHeight: .infinity)
        .background(Color.black.opacity(0.001))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside {
                state.pointerEntered()
            }
        }
    }

    private var notchHoverTrigger: some View {
        Color.black.opacity(0.001)
            .frame(width: notchClearance * 2)
            .contentShape(Rectangle())
            .accessibilityIdentifier("notch.expandTrigger")
    }

    private var agentUsageCapsule: some View {
        HStack(spacing: 8) {
            if let thread = approvalThread {
                approvalButton(thread: thread, expanded: false)
            } else if state.surfaceState.showsCodex {
                compactUsage(name: "Codex", usage: codexWeeklyUsage, palette: .codex, working: codexWorking, quotaTitle: "Codex 周额度")
            }
            if state.surfaceState.showsGrok {
                compactUsage(name: "Grok Bot", usage: state.surfaceState.grok, palette: .grok)
            }
            if state.surfaceState.showsAntigravity { antigravityRing }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(junimoSurfaceFill, in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.09), lineWidth: 1))
        .shadow(color: .black.opacity(0.24), radius: 2)
    }

    private func compactUsage(name: String, usage: CodexUsageSnapshot, palette: UsageRingPalette, working: Bool = false, quotaTitle: String? = nil) -> some View {
        let help = usageHelp(quotaTitle ?? name, usage: usage, working: working)
        return usageRing(usage, palette: palette, working: working)
            .help(help)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(help)
            .accessibilityIdentifier("usage.\(name)")
    }

    private func usageRing(_ usage: CodexUsageSnapshot, palette: UsageRingPalette, working: Bool,
                           onWorkingAppearance: ((Bool) -> Void)? = nil) -> some View {
        ZStack {
            Circle().strokeBorder(.white.opacity(0.12), lineWidth: ringStroke)
            if usage.status == .available, let remaining = usage.primary?.remainingPercent {
                let fraction = CGFloat(min(100, max(0, remaining))) / 100
                if working {
                    WorkingQuotaArc(fraction: fraction, palette: palette, onAppearance: onWorkingAppearance)
                } else if fraction > 0 {
                    Circle().inset(by: ringStroke / 2)
                        .trim(from: 0, to: fraction)
                        .stroke(palette.idle, style: StrokeStyle(lineWidth: ringStroke, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            } else {
                if working { WorkingQuotaArc(fraction: 0, palette: palette, onAppearance: onWorkingAppearance) }
                Text(usage.status == .loading ? "·" : "—")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(statusColor(usage, accent: palette.idle))
            }
        }
        .frame(width: ringDiameter, height: ringDiameter)
    }

    private func statusColor(_ usage: CodexUsageSnapshot, accent: Color) -> Color {
        switch usage.status {
        case .available: return accent
        case .unavailable: return .orange
        case .loading: return .white.opacity(0.36)
        }
    }

    private static let iso8601Formatter = ISO8601DateFormatter()

    private func usageHelp(_ name: String, usage: CodexUsageSnapshot, working: Bool) -> String {
        var text = "\(name)剩余 \(usage.compactSummary)"
        if working { text += "\n正在工作" }
        if usage.status == .available, let reset = usage.primary?.resetsAt, reset > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(reset))
            text += "\n重置于 " + date.formatted(date: .abbreviated, time: .shortened)
        }
        if let message = usage.message { text += "\n" + message }
        if let timestamp = usage.refreshedAt, let date = Self.iso8601Formatter.date(from: timestamp) {
            text += "\n更新于 " + date.formatted(date: .abbreviated, time: .shortened)
        }
        return text
    }

    private var activitySummary: String {
        if codexWorking { return "Codex 正在工作" }
        switch state.surfaceState.activity.status {
        case .loading:
            return "正在连接 Codex 任务"
        case .unavailable:
            return "任务提醒暂不可用"
        case .available:
            return "Codex 空闲"
        }
    }

    private var activityColor: Color {
        switch state.surfaceState.activity.status {
        case .available: return junimoAccent
        case .unavailable: return .orange
        case .loading: return .white.opacity(0.36)
        }
    }

}

private let ringDiameter: CGFloat = 16
private let ringStroke: CGFloat = 2.5

struct UsageRingPalette: Equatable {
    let idle: Color
    let workingHead: Color

    static let codex = UsageRingPalette(
        idle: Color(red: 73/255, green: 218/255, blue: 147/255),
        workingHead: Color(red: 0.68, green: 0.93, blue: 0.78)
    )
    static let grok = UsageRingPalette(
        idle: Color(red: 243/255, green: 173/255, blue: 98/255),
        workingHead: Color(red: 252/255, green: 207/255, blue: 156/255)
    )
    static let antigravity = UsageRingPalette(
        idle: Color(red: 170/255, green: 125/255, blue: 220/255),
        workingHead: Color(red: 0.96, green: 0.93, blue: 1.0)
    )
}

private struct WorkingQuotaArc: View {
    let fraction: CGFloat
    let palette: UsageRingPalette
    var onAppearance: ((Bool) -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                RotatingQuotaStroke(fraction: fraction, palette: palette, degrees: -90)
            } else {
                SpinningQuotaArc(fraction: fraction, palette: palette)
                    .frame(width: ringDiameter, height: ringDiameter)
                    .allowsHitTesting(false)
            }
        }
        .onAppear { onAppearance?(reduceMotion) }
    }
}

// 在真实图层上核对动画，避免把 SwiftUI 的 onAppear 当成已经开转。
@MainActor
enum RingMotion {
    static let key = "quotaRotation"

    static func start(_ arc: CALayer, name: String) {
        guard arc.animation(forKey: key) == nil else { return }
        arc.name = name
        let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
        rotation.fromValue = 0.0
        rotation.toValue = -2 * Double.pi
        rotation.duration = 2.4
        rotation.repeatCount = .infinity
        rotation.timingFunction = CAMediaTimingFunction(name: .linear)
        rotation.setValue(ProcessInfo.processInfo.systemUptime, forKey: "startedAt")
        arc.add(rotation, forKey: key)
        if arc.animation(forKey: key) != nil {
            RingLog.record("spin_start", ["layer": name])
        }

    }

    static func stop(_ arc: CALayer, reason: String) {
        guard let animation = arc.animation(forKey: key), let name = arc.name else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let started = animation.value(forKey: "startedAt") as? Double ?? now
        arc.removeAnimation(forKey: key)
        RingLog.record("spin_stop", ["layer": name, "reason": reason, "duration_ms": Int((now - started) * 1000),
                                     "removed": arc.animation(forKey: key) == nil])
    }

    static func spinning(in root: CALayer) -> [CALayer] {
        var arcs: [CALayer] = []
        if root.animation(forKey: key) != nil { arcs.append(root) }
        for child in root.sublayers ?? [] { arcs += spinning(in: child) }
        return arcs
    }

    // 等 SwiftUI 完成一次布局后检查，空闲时仅清理仍在转动的 Codex 弧线。
    static func audit(in root: CALayer, snapshot: SurfaceState, expanded: Bool, reduced: Bool) {
        let expected = snapshot.showsCodex && snapshot.activity.isWorking == true
            && snapshot.activity.approvalThreadId == nil && !reduced
        let arcs = spinning(in: root)
        let codex = arcs.filter { $0.name?.hasPrefix("codex.") == true }
        let matches = codex.count == (expected ? 1 : 0)
        RingLog.record(matches ? "audit" : "mismatch", [
            "expected": expected, "count": codex.count, "layers": arcs.compactMap(\.name),
            "expanded": expanded, "reduced": reduced
        ])
        if !expected {
            for arc in codex { stop(arc, reason: "audit") }
        }
    }
}

// 仅在额度或颜色变化时生成新图。把旋转交给合成器，保留当前动画相位。
private struct SpinningQuotaArc: NSViewRepresentable, Equatable {
    let fraction: CGFloat
    let palette: UsageRingPalette

    final class ArcView: NSView {
        let arc = CALayer()
        var rendered: SpinningQuotaArc?
        private let id = String(UUID().uuidString.prefix(8))

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                RingMotion.stop(arc, reason: "detach")
            } else {
                startIfNeeded()
            }
        }

        func startIfNeeded() {
            guard window != nil, let rendered else { return }
            let agent = rendered.palette == .codex ? "codex" : "antigravity"
            RingMotion.start(arc, name: agent + "." + id)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> ArcView {
        let view = ArcView(frame: CGRect(x: 0, y: 0, width: ringDiameter, height: ringDiameter))
        view.wantsLayer = true
        view.setAccessibilityElement(false)
        // AppKit 的宿主图层以左下角为锚点，单独的子图层才能绕圆心旋转。
        view.arc.frame = view.bounds
        // 4 倍预绘制配合线性采样，保留小尺寸圆弧的清晰边缘。
        view.arc.contentsScale = 4
        view.arc.minificationFilter = .linear
        view.layer?.addSublayer(view.arc)
        return view
    }

    func updateNSView(_ view: ArcView, context: Context) {
        defer { view.startIfNeeded() }
        guard view.rendered != self else { return }
        if view.rendered?.palette != palette { RingMotion.stop(view.arc, reason: "agent_change") }
        let stroke = RotatingQuotaStroke(fraction: fraction, palette: palette, degrees: -90)
            .frame(width: ringDiameter, height: ringDiameter)
        let renderer = ImageRenderer(content: stroke)
        renderer.scale = view.arc.contentsScale
        guard let image = renderer.cgImage else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.arc.contents = image
        CATransaction.commit()
        view.rendered = self
    }

    static func dismantleNSView(_ view: ArcView, coordinator: ()) {
        view.rendered = nil
        RingMotion.stop(view.arc, reason: "dismantle")
    }
}

// 旋转和减少动态效果时使用同一份弧线、渐变及工作点绘制逻辑。
struct RotatingQuotaStroke: View {
    let fraction: CGFloat
    let palette: UsageRingPalette
    let degrees: Double

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = (min(size.width, size.height) - ringStroke) / 2
            let start = Angle.degrees(degrees)
            let end = Angle.degrees(degrees + 360 * fraction)
            func point(at angle: Angle) -> CGPoint {
                let radians = CGFloat(angle.radians)
                return CGPoint(x: center.x + radius * cos(radians), y: center.y + radius * sin(radians))
            }
            let tip = point(at: end)
            guard fraction > 0 else {
                let dot = CGRect(x: tip.x - ringStroke / 2, y: tip.y - ringStroke / 2, width: ringStroke, height: ringStroke)
                context.fill(Path(ellipseIn: dot), with: .color(palette.workingHead))
                return
            }

            let style = StrokeStyle(lineWidth: ringStroke, lineCap: .round)
            var arc = Path()
            arc.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: false)
            // 渐变从尾端圆帽之前起步，整个圆帽同色；沿实有额度弧恢复到原色。
            let capMargin = asin(min(1, ringStroke / (2 * radius))) / (2 * .pi)
            let tail = palette.idle.opacity(0.52)
            let bodyGradient = Gradient(stops: [
                .init(color: tail, location: 0),
                .init(color: tail, location: capMargin),
                .init(color: palette.idle, location: capMargin + 0.65 * fraction)
            ])
            context.stroke(arc, with: .conicGradient(bodyGradient, center: center,
                angle: .degrees(degrees - 360 * capMargin)), style: style)

            // 弧头独立叠在最上面，满额时两端重合也能看到运动方向。
            let headStart = Angle.degrees(end.degrees - min(54, 90 * fraction))
            var head = Path()
            head.addArc(center: center, radius: radius, startAngle: headStart, endAngle: end, clockwise: false)
            let highlight = Gradient(stops: [
                .init(color: palette.idle, location: 0),
                .init(color: palette.workingHead, location: 0.8)
            ])
            context.stroke(head, with: .linearGradient(highlight, startPoint: point(at: headStart), endPoint: tip), style: style)
        }
    }
}
