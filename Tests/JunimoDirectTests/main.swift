import Foundation
@testable import JunimoCore

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("Test failed: \(message)\n", stderr)
        exit(1)
    }
}

// v7 快照在 Codex 用量可用而 Grok 不可用时，应分别解码两个来源并保留稳定完成事件。
let stateJSON = """
{
  "revision": 7,
  "grok": {"status":"unavailable"},
  "codex": {
    "status": "available",
    "primary": {"remainingPercent": 82, "windowDurationMinutes": 300, "resetsAt": 1783655023}
  },
  "activity": {
    "status": "available",
    "completionEvent": {
      "id": "turn-1",
      "threadId": "thread-1",
      "title": "实现轻量 Junimo",
      "completedAt": 1783655000
    }
  }
}
"""

// 旧后端没有游标时保留定时刷新，损坏的新快照不能启用长轮询，读到带版本的完整快照后才切换。
let pollingClient = LocalBackendClient()
let fixtureURL = URL(fileURLWithPath: "/state")
func stateResponse(version: String?) -> HTTPURLResponse {
    let fields = version.map { ["X-Junimo-State-Version": $0] }
    return HTTPURLResponse(url: fixtureURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: fields)!
}
_ = try pollingClient.decodeState(Data(stateJSON.utf8), response: stateResponse(version: nil))
expect(!pollingClient.supportsLongPolling, "旧版 v7 应继续定时刷新")
_ = try? pollingClient.decodeState(Data(), response: stateResponse(version: "2"))
expect(!pollingClient.supportsLongPolling, "没有解码成功的版本不能当作游标")
_ = try pollingClient.decodeState(Data(stateJSON.utf8), response: stateResponse(version: "2"))
expect(pollingClient.supportsLongPolling, "带版本的快照应启用长轮询")

let state = try JSONDecoder().decode(SurfaceState.self, from: Data(stateJSON.utf8))
expect(state.grok.status == .unavailable, "Grok availability should remain independent")
expect(state.revision == 7, "State should preserve backend revision")
expect(state.codex.compactSummary == "82%", "State should show the remaining percentage without its window duration")
expect(state.activity.status == .available, "State should preserve activity availability")
expect(state.activity.completionEvent?.id == "turn-1", "State should preserve stable turn identity")
expect(state.activity.completionEvent?.title == "实现轻量 Junimo", "State should preserve the task title")

// 周窗口为零时应显示 0%，并保留周额度的重置时间。
let weeklyJSON = Data("""
{"status":"available","primary":{"remainingPercent":0,"windowDurationMinutes":10080,"resetsAt":1784241823}}
""".utf8)
let weeklyQuota = try JSONDecoder().decode(CodexUsageSnapshot.self, from: weeklyJSON)
expect(weeklyQuota.compactSummary == "0%", "耗尽的周额度应显示 0%")
expect(weeklyQuota.primary?.resetsAt == 1784241823, "应保留周额度重置时间")

// 用量 loading、unavailable 与异常百分比应稳定降级，不得制造看似可信的额度。
expect(CodexUsageSnapshot(status: .loading).compactSummary == "…", "Loading usage should stay compact")
expect(CodexUsageSnapshot(status: .unavailable).compactSummary == "—", "Unavailable usage should be explicit")
expect(
    CodexUsageSnapshot(
        status: .available,
        primary: CodexUsageWindow(remainingPercent: 101, windowDurationMinutes: 300)
    ).compactSummary == "100%",
    "Usage display should clamp invalid percentages"
)

// 不同额度周期的剩余 0% 和 100% 都应完整显示百分比，不附加周期文字。
for (remaining, duration, summary) in [(0, 300, "0%"), (100, 10_080, "100%")] {
    expect(
        CodexUsageSnapshot(
            status: .available,
            primary: CodexUsageWindow(remainingPercent: remaining, windowDurationMinutes: duration)
        ).compactSummary == summary,
        "Usage summary should preserve the full percentage without a duration"
    )
}

// 后端已建立历史基线后，Swift 收到的第一条完成事件必须立即提醒，重复快照不得再次提醒。
var gate = CodexCompletionNotificationGate()
let fresh = CodexCompletionEvent(id: "turn-new", threadId: "thread-new", title: "新任务", completedAt: 2)
expect(gate.observe(fresh) == fresh, "The first backend completion event should notify")
expect(gate.observe(fresh) == nil, "The same turn should not notify twice")

// 空轮询不应改变通知门状态，后续不同 turn 仍应各自投递一次。
expect(gate.observe(nil) == nil, "An empty poll should not notify")
let next = CodexCompletionEvent(id: "turn-next", threadId: "thread-next", title: "下一个任务", completedAt: 3)
expect(gate.observe(next) == next, "A different stable turn should notify")

// 两个不同轮次都提醒后，重连读到先前轮次的快照不能再次弹窗。
expect(gate.observe(fresh) == nil, "重放旧轮次不能再次提醒")

// 后端设定的最后一秒仍可展示，过期后即使是首次收到或已在队列中等候，也应静默。
let timed = CodexCompletionEvent(id: "timed", threadId: "thread", title: "排队任务", completedAt: 10, notifyUntil: 25)
var recovered = CodexCompletionNotificationGate()
expect(timed.canNotify(at: 25) && !timed.canNotify(at: 26), "横幅展示前必须核对有效期")
expect(recovered.observe(timed, now: 26) == nil, "过期的首个快照不能提醒")

// Antigravity 通知门应按到达顺序过滤重复事件，并在超过容量上限时淘汰最早记录。
var gravityGate = AntigravityCompletionNotificationGate(capacity: 2)
let g1 = AntigravityCompletion(id: "ag-1", title: "任务一")
let g2 = AntigravityCompletion(id: "ag-2", title: "任务二")
let g3 = AntigravityCompletion(id: "ag-3", title: "任务三")
expect(gravityGate.observe([g1, g1, g2]) == [g1, g2], "Duplicate Antigravity events in the same poll should fire once")
expect(gravityGate.observe([g1, g2]).isEmpty, "Previously delivered Antigravity events must not re-fire")
expect(gravityGate.observe([g3]) == [g3], "New Antigravity events should fire and evict oldest beyond capacity")
expect(gravityGate.observe([g1]) == [g1], "Evicted IDs should no longer be retained in memory")

// 晚于 Stop 有效期才收到的 Antigravity 完成事件应静默，同批仍在有效期内的另一轮可以提醒一次。
let expiredGravity = AntigravityCompletion(id: "old", title: "旧轮次", stoppedAt: 100, notifyUntil: 130)
let recentGravity = AntigravityCompletion(id: "new", title: "新轮次", stoppedAt: 125, notifyUntil: 155)
var timedGravityGate = AntigravityCompletionNotificationGate()
expect(timedGravityGate.observe([expiredGravity, recentGravity], now: 140) == [recentGravity], "过期事件应从批次中跳过")
expect(timedGravityGate.observe([recentGravity], now: 141).isEmpty, "仍在有效期内的事件不能重复提醒")

// 完成通知中的有效 Codex 任务 ID 应生成对应任务深链接，无效 ID 则交给应用级回退处理。
let codexThreadID = "019d1f61-0dd7-7dd1-b6f4-0d64c4c162a1"
expect(
    CodexTaskLink.url(threadID: codexThreadID)?.absoluteString == "codex://threads/\(codexThreadID)",
    "A Codex thread should preserve its identity in the deep link"
)
expect(CodexTaskLink.url(threadID: "thread-new") == nil, "An invalid thread ID should not create a broken deep link")
expect(CodexTaskLink.bundleIdentifier == "com.openai.codex", "The fallback should target the Codex application")

final class FakeWorkspace: QuickLaunchOpening {
    var applicationBundleIdentifiers: [String] = []
    var URLs: [URL] = []

    func openApplication(bundleIdentifier: String) -> Bool {
        applicationBundleIdentifiers.append(bundleIdentifier)
        return true
    }

    func openURL(_ url: URL) -> Bool {
        URLs.append(url)
        return true
    }
}

// 旧快照不显示授权入口，新快照仅多出授权会话时也要刷新，点击后应直达对应会话且不发送任何决定。
let waiting = try JSONDecoder().decode(CodexActivitySnapshot.self, from: Data("""
{"status":"available","approvalThreadId":"\(codexThreadID)"}
""".utf8))
expect(state.activity.approvalThreadId == nil, "旧快照不能产生授权标志")
expect(waiting.approvalThreadId == codexThreadID, "等待授权的会话应原样保留")
let pendingState = SurfaceState(activity: waiting)
expect(!pendingState.hasSamePayload(as: SurfaceState(activity: CodexActivitySnapshot(status: .available))), "授权状态变化应刷新外壳")
let approvalWorkspace = FakeWorkspace()
QuickLauncher(workspace: approvalWorkspace).openCodexTask(threadID: codexThreadID)
expect(approvalWorkspace.URLs == [CodexTaskLink.url(threadID: codexThreadID)!] && approvalWorkspace.applicationBundleIdentifiers.isEmpty, "授权入口应直达请求会话")

// 新安装的默认目录只应包含 Codex，并通过稳定 Bundle ID 打开本机应用。
let workspace = FakeWorkspace()
let launcher = QuickLauncher(workspace: workspace)
expect(QuickLaunchCatalog.commands.map(\.id) == ["codex"], "The default catalog should expose only Codex")

let codexCommand = QuickLaunchCatalog.commands.first { $0.id == "codex" }!
expect(launcher.open(codexCommand), "Codex shortcut should open")
expect(workspace.applicationBundleIdentifiers == ["com.openai.codex"], "Codex should route by bundle identifier")

// 用户配置的网页、应用和图标预设应按文件顺序转换为已校验入口，视图无需理解 JSON 字段。
let customConfiguration = QuickLaunchConfiguration(items: [
    QuickLaunchItemConfiguration(
        id: "docs",
        title: "文档",
        icon: "document",
        type: .url,
        target: "https://example.com/docs"
    ),
    QuickLaunchItemConfiguration(
        id: "notes",
        title: "备忘录",
        icon: "app",
        type: .application,
        target: "com.apple.Notes"
    )
])
let customCommands = try QuickLaunchCatalog.decode(QuickLaunchCatalog.encode(customConfiguration))
expect(customCommands.map(\.id) == ["docs", "notes"], "Custom catalog should preserve configured order")
expect(customCommands.map(\.systemImage) == ["doc.text.fill", "app.fill"], "Icon presets should map to stable symbols")
expect(launcher.open(customCommands[0]), "A configured website should open")
expect(launcher.open(customCommands[1]), "A configured application should open")
expect(workspace.URLs == [URL(string: "https://example.com/docs")!], "A website should preserve its configured HTTPS target")
expect(
    workspace.applicationBundleIdentifiers == ["com.openai.codex", "com.apple.Notes"],
    "A custom application should append its configured bundle identifier"
)

// 配置出现重复 id 或非网页协议时必须整体拒绝，避免 SwiftUI 身份冲突或执行危险目标。
let duplicateConfiguration = QuickLaunchConfiguration(items: [
    QuickLaunchItemConfiguration(id: "same", title: "A", icon: "link", type: .url, target: "https://example.com/a"),
    QuickLaunchItemConfiguration(id: "same", title: "B", icon: "link", type: .url, target: "https://example.com/b")
])
do {
    _ = try QuickLaunchCatalog.commands(from: duplicateConfiguration)
    expect(false, "Duplicate IDs should be rejected")
} catch let error as QuickLaunchConfigurationError {
    expect(error == .duplicateID("same"), "Duplicate IDs should report the conflicting identity")
}
let unsafeConfiguration = QuickLaunchConfiguration(items: [
    QuickLaunchItemConfiguration(id: "script", title: "脚本", icon: "tools", type: .url, target: "file:///tmp/run.sh")
])
do {
    _ = try QuickLaunchCatalog.commands(from: unsafeConfiguration)
    expect(false, "Non-web URLs should be rejected")
} catch let error as QuickLaunchConfigurationError {
    expect(error == .invalidURLTarget("file:///tmp/run.sh"), "Unsafe URLs should report their target")
}

// 公开图标类型应覆盖常见应用、网页、阅读、内容和工具入口，且每种都映射到非空系统图标。
expect(QuickLaunchIconPreset.allCases.count == 11, "The documented icon preset set should stay complete")
expect(QuickLaunchIconPreset.allCases.allSatisfy { !$0.systemImage.isEmpty }, "Every icon preset should render a symbol")
let generatedDefaultJSON = String(decoding: try QuickLaunchCatalog.encode(QuickLaunchCatalog.defaultConfiguration), as: UTF8.self)
expect(generatedDefaultJSON.contains("\"iconOptions\""), "The generated file should show users every selectable icon name")

// 菜单栏 inset 为正常值或隐藏值时，折叠高度应跟随真实高度并保留 28pt 下限。
expect(NotchPanelMetrics.collapsedHeight(screenTop: 1000, visibleTop: 967) == 33, "Panel should follow the menu bar")
expect(NotchPanelMetrics.collapsedHeight(screenTop: 1000, visibleTop: 1000) == 28, "Panel should keep its minimum height")

print("JunimoCore companion tests passed")
