import Darwin
import Foundation
@testable import JunimoCore

func fail(_ message: String) -> Never {
    fputs("Backend contract test failed: \(message)\n", stderr)
    exit(1)
}

enum ContractTestError: Error {
    case failed(String)
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw ContractTestError.failed(message)
    }
}

@MainActor
func waitForShortcuts(_ store: AppShortcutsStore, matching expected: AppShortcutList) async throws {
    for _ in 0..<100 {
        if store.isLoaded, store.revision == expected.revision, store.items == expected.items { return }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    throw ContractTestError.failed("收藏列表未同步到版本 \(expected.revision)")
}

guard CommandLine.arguments.count == 2 else {
    fail("expected the junimo-backend executable path")
}
setenv("JUNIMO_BACKEND_EXECUTABLE", CommandLine.arguments[1], 1)

Task {
    // Swift 启动真实后端后，连续读取应得到递增的快照版本，并能读到 Codex 工作状态。
    let port = 46_000 + Int(getpid() % 1_000)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("junimo-shortcuts-contract-\(UUID().uuidString)")
    setenv("JUNIMO_DATA_DIR", directory.path, 1)
    defer { try? FileManager.default.removeItem(at: directory) }
    let backend = LocalBackendClient(port: port)
    do {
        try await backend.start()
        let first = try await backend.loadState()
        let second = try await backend.loadState()

        try expect(first.revision > 0, "initial state should carry a positive revision")
        try expect(second.revision > first.revision, "later state should carry a newer revision")
        try expect(first.activity.isWorking != nil, "backend must include Codex working status")
        try expect(
            [.loading, .available, .unavailable].contains(first.codex.status),
            "Codex usage should decode a declared availability state"
        )
        try expect([.loading, .available, .unavailable].contains(first.grok.status), "Grok usage should decode independently from Codex")
        try expect(
            [.loading, .available, .unavailable].contains(first.activity.status),
            "Codex activity should decode independently from usage"
        )

        // 上一实例在同一游标留下高版本的工作中快照时，新实例超时应返回无变化，不能重放旧任务。
        for attempt in 0..<10 {
            guard let cursor = backend.currentStateVersion() else { fail("缺少状态游标") }
            let url = URL(string: "http://127.0.0.1:\(port)/state?after=\(cursor)&wait=40")!
            let request = URLRequest(url: url)
            let headers = ["X-Junimo-Instance-ID": "previous", "X-Junimo-State-Version": "\(cursor + 1)",
                           "Content-Type": "application/json"]
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
            var old = first
            old.activity.isWorking = true
            old.revision = 999_999
            let cache = URLCache.shared
            cache.storeCachedResponse(CachedURLResponse(response: response, data: try JSONEncoder().encode(old),
                                                        storagePolicy: .allowedInMemoryOnly), for: request)
            defer { cache.removeCachedResponse(for: request) }
            try expect(cache.cachedResponse(for: request) != nil, "旧实例缓存未准备好")
            if let change = try await backend.waitForStateChange(waitMilliseconds: 40) {
                try expect(change.revision != old.revision, "长轮询重放了旧实例的工作状态")
                try expect(attempt < 9, "始终未观测到无变化的长轮询")
                continue
            }
            try expect(backend.currentStateVersion() == cursor, "304 不应推进状态游标")
            break
        }

        // 真实客户端必须读取首次导入的收藏、保存调序结果，并从后端重启后的磁盘恢复同一列表。
        let imported = try await backend.loadAppShortcuts()
        try expect(imported.items.map(\.bundleId) == ["com.openai.codex"], "missing initial app import")
        let saved = [AppShortcut(bundleId: "com.apple.finder", name: "Finder"), AppShortcut(bundleId: "com.openai.codex", name: "Codex")]
        let result = try await backend.saveAppShortcuts(saved, revision: imported.revision)
        try expect(result.items == saved, "saved list should match confirmed backend response")

        // 真实 Swift-backend 请求应只在可见收藏内循环，空栏返回空目标，过时列表返回可识别的冲突。
        let next = try await backend.selectAppShortcut(AppShortcutSelectionRequest(
            revision: result.revision, visibleCount: 2, activeId: "com.apple.finder", direction: 1))
        try expect(next == saved[1], "selection should decode the adjacent visible app")
        let wrapped = try await backend.selectAppShortcut(AppShortcutSelectionRequest(
            revision: result.revision, visibleCount: 1, activeId: "com.apple.finder", direction: 1))
        try expect(wrapped == saved[0], "selection must exclude overflow apps")
        let empty = try await backend.selectAppShortcut(AppShortcutSelectionRequest(
            revision: result.revision, visibleCount: 0, activeId: "", direction: -1))
        try expect(empty == nil, "empty bar should not select an app")
        var rejectedStaleSelection = false
        do {
            _ = try await backend.selectAppShortcut(AppShortcutSelectionRequest(
                revision: imported.revision, visibleCount: 1, activeId: "", direction: 1))
        } catch AppShortcutError.conflict { rejectedStaleSelection = true }
        try expect(rejectedStaleSelection, "stale selection should return a typed conflict")

        // 真实 HTTP 客户端提交旧版本时必须收到冲突，刚保存的收藏和顺序不能被空列表覆盖。
        var rejectedStaleSave = false
        do { _ = try await backend.saveAppShortcuts([], revision: imported.revision) }
        catch AppShortcutError.conflict { rejectedStaleSave = true }
        try expect(rejectedStaleSave, "stale HTTP write should return a typed conflict")
        let afterConflict = try await backend.loadAppShortcuts()
        try expect(afterConflict == result, "conflict must preserve the saved snapshot")

        // 已有同协议后端占用端口时，另一客户端必须启动失败，不能冒用已有后端或关闭它。
        let duplicate = LocalBackendClient(port: port)
        var rejectedDuplicate = false
        do {
            try await duplicate.start()
        } catch {
            rejectedDuplicate = true
        }
        duplicate.stop()
        try expect(rejectedDuplicate, "a foreign backend must not satisfy startup")
        let stillOwned = try await backend.loadState()
        try expect(stillOwned.revision > second.revision, "original backend must remain usable")

        // 长轮询接口在保存新收藏后应立刻唤醒并返回更新后的列表。
        let watchedRevision = result.revision
        let longPollTask = Task { try await backend.waitForAppShortcutsChange(after: watchedRevision) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let updatedForLongPoll = [AppShortcut(bundleId: "com.apple.finder", name: "Finder")]
        let savedAfterPoll = try await backend.saveAppShortcuts(updatedForLongPoll, revision: watchedRevision)
        let pushedShortcuts = try await longPollTask.value
        try expect(pushedShortcuts == savedAfterPoll, "app-shortcuts long poll should wake immediately on save")

        // 真实客户端恢复为双项列表后再测试重启持久性。
        let restoredInput = try await backend.saveAppShortcuts(saved, revision: savedAfterPoll.revision)
        try expect(restoredInput.items == saved, "restoring two-item list should succeed")

        // 同一客户端重复 start 应复用自己拥有的后端，停止后重新启动则建立新的实例。
        try await backend.start()
        backend.stop()
        try await backend.start()
        _ = try await backend.loadState()
        let restored = try await backend.loadAppShortcuts()
        try expect(restored.items == saved, "backend restart should preserve app order")

        // 后端停止后用旧备份替换收藏文件，重启后应用栏应读到较低版本，从该版本继续收更新并拒绝旧实例的写入。
        let store = await AppShortcutsStore(backend: backend, refreshIntervalNanoseconds: 20_000_000)
        await store.start()
        try await waitForShortcuts(store, matching: restored)
        let oldInstanceID = backend.shortcutsInstanceID
        backend.stop()
        let backup = AppShortcutList(items: imported.items, revision: imported.revision)
        let backupURL = directory.appendingPathComponent("app-shortcuts.json")
        try JSONEncoder().encode(backup).write(to: backupURL, options: .atomic)
        try await backend.start()
        _ = try await backend.loadState()
        try await waitForShortcuts(store, matching: backup)
        try expect(oldInstanceID != backend.shortcutsInstanceID, "重启应使用新实例标识")
        var rejectedOldInstanceWrite = false
        do { _ = try await backend.saveAppShortcuts([], revision: backup.revision, instanceID: oldInstanceID) }
        catch AppShortcutError.conflict { rejectedOldInstanceWrite = true }
        try expect(rejectedOldInstanceWrite, "版本号相同也不能用旧实例覆盖恢复后的收藏")
        let afterRestore = try await backend.saveAppShortcuts(saved, revision: backup.revision)
        try await waitForShortcuts(store, matching: afterRestore)
        await store.stop()

        backend.stop()
        print("Junimo Swift-backend v7 contract tests passed")
        try? FileManager.default.removeItem(at: directory)
        exit(0)
    } catch {
        backend.stop()
        fail(String(describing: error))
    }
}

RunLoop.main.run()
