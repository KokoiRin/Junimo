import Combine
import Foundation

public struct AppShortcut: Codable, Equatable, Identifiable {
    public var bundleId: String
    public var name: String
    public var id: String { bundleId }
    public init(bundleId: String, name: String) { self.bundleId = bundleId; self.name = name }
}

public struct AppShortcutList: Codable, Equatable {
    public var items: [AppShortcut]
    public var revision: UInt64
    public init(items: [AppShortcut], revision: UInt64 = 1) { self.items = items; self.revision = revision }
}

public enum AppShortcutError: LocalizedError {
    case message(String)
    case conflict
    public var errorDescription: String? {
        if case let .message(message) = self { return message }
        return "收藏已在其他地方更新，请查看最新列表后重新操作。"
    }
}

public protocol AppShortcutsBackend: AnyObject {
    var supportsLongPolling: Bool { get }
    var shortcutsInstanceID: String? { get }
    func loadAppShortcuts() async throws -> AppShortcutList
    func waitForAppShortcutsChange(after revision: UInt64) async throws -> AppShortcutList?
    func saveAppShortcuts(_ items: [AppShortcut], revision: UInt64, instanceID: String?) async throws -> AppShortcutList
    func selectAppShortcut(_ request: AppShortcutSelectionRequest) async throws -> AppShortcut?
}

public extension AppShortcutsBackend {
    var supportsLongPolling: Bool { false }
    var shortcutsInstanceID: String? { nil }
    func waitForAppShortcutsChange(after revision: UInt64) async throws -> AppShortcutList? {
        try await loadAppShortcuts()
    }
}

public struct AppShortcutSelectionRequest: Codable {
    public let revision: UInt64
    public let visibleCount: Int
    public let visibleIds: [String]?
    public let activeId: String
    public let direction: Int
    public init(revision: UInt64, visibleCount: Int, visibleIds: [String]? = nil, activeId: String, direction: Int) {
        self.revision = revision
        self.visibleCount = visibleCount
        self.visibleIds = visibleIds
        self.activeId = activeId
        self.direction = direction
    }
}

// 列表只在后端确认后发布；界面不自行推断保存成功或覆盖失败前的收藏。
@MainActor
public final class AppShortcutsStore: ObservableObject {
    @Published public private(set) var items: [AppShortcut] = []
    @Published public private(set) var revision: UInt64 = 0
    @Published public private(set) var isLoaded = false
    @Published public private(set) var isSaving = false
    @Published public private(set) var error: String?
    private let backend: AppShortcutsBackend
    private var loadTask: Task<Void, Never>?
    private var confirmedInstanceID: String?
    private var hasLoadError = false
    private let refreshInterval: UInt64

    public init(backend: AppShortcutsBackend, refreshIntervalNanoseconds: UInt64 = 1_000_000_000) {
        self.backend = backend
        self.refreshInterval = refreshIntervalNanoseconds
    }
    public func start() {
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let instanceID = backend.shortcutsInstanceID
                var shouldSleep = !backend.supportsLongPolling
                if !isSaving {
                    do {
                        let value: AppShortcutList?
                        if backend.supportsLongPolling && isLoaded && confirmedInstanceID == instanceID {
                            value = try await backend.waitForAppShortcutsChange(after: revision)
                        } else {
                            value = try await backend.loadAppShortcuts()
                        }
                        guard !Task.isCancelled else { return }
                        if !isSaving && backend.shortcutsInstanceID == instanceID {
                            if let value {
                                if !accept(value, instanceID: instanceID) { shouldSleep = true }
                            }
                            if hasLoadError { error = nil; hasLoadError = false }
                        }
                    } catch {
                        guard !Task.isCancelled else { return }
                        shouldSleep = true
                        if !isSaving && (self.error == nil || hasLoadError) {
                            self.error = "读取常用应用失败：\(error.localizedDescription)"
                            hasLoadError = true
                        }
                    }
                } else {
                    shouldSleep = true
                }
                if shouldSleep {
                    try? await Task.sleep(nanoseconds: refreshInterval)
                }
            }
        }
    }
    public func stop() { loadTask?.cancel(); loadTask = nil }
    public func save(_ proposed: [AppShortcut], basedOn revision: UInt64) async {
        guard isLoaded, !isSaving else { return }
        let instanceID = confirmedInstanceID
        guard backend.shortcutsInstanceID == instanceID else {
            error = AppShortcutError.conflict.localizedDescription
            return
        }
        isSaving = true
        hasLoadError = false
        defer { isSaving = false }
        do {
            let value = try await backend.saveAppShortcuts(proposed, revision: revision, instanceID: instanceID)
            guard backend.shortcutsInstanceID == instanceID else { throw AppShortcutError.conflict }
            accept(value, instanceID: instanceID)
            error = nil
        } catch AppShortcutError.conflict {
            // 冲突不自动重放整表覆盖；重新读取后让用户按最新列表确认操作。
            let reloadInstanceID = backend.shortcutsInstanceID
            if let latest = try? await backend.loadAppShortcuts(),
               backend.shortcutsInstanceID == reloadInstanceID {
                accept(latest, instanceID: reloadInstanceID)
            }
            error = AppShortcutError.conflict.localizedDescription
        } catch { self.error = error.localizedDescription }
    }

    @discardableResult
    private func accept(_ value: AppShortcutList, instanceID: String?) -> Bool {
        // 收藏版本只在同一个后端实例内递增，恢复旧配置后，新实例的版本可能更小。
        guard instanceID != confirmedInstanceID || value.revision >= revision else { return false }
        confirmedInstanceID = instanceID
        if items != value.items { items = value.items }
        revision = value.revision
        isLoaded = true
        return true
    }
}

public enum AppBarLayout {
    public static let cellSize: CGFloat = 30
    public static let iconSize: CGFloat = 22
    public static let limit = 4
    public static let maximumWidth: CGFloat = 158
}

// 几何策略只计算可显示槽位；收藏顺序和数量校验由后端负责。
public struct AppBarCapacity: Equatable {
    public let visibleCount: Int
    public let hasOverflow: Bool
    public let width: CGFloat
    public init(count: Int, availableWidth: CGFloat) {
        let slots = max(0, Int((availableWidth - 8) / AppBarLayout.cellSize))
        let capacity = min(AppBarLayout.limit, slots)
        hasOverflow = count > capacity && slots > 0
        visibleCount = hasOverflow ? min(AppBarLayout.limit, max(0, slots - 1), max(0, count - 1)) : min(count, capacity)
        width = CGFloat(visibleCount + (hasOverflow ? 1 : 0)) * AppBarLayout.cellSize + (slots > 0 && count > 0 ? 8 : 0)
    }
}
