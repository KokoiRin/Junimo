import AppKit
import ApplicationServices
import Combine
import JunimoCore
import SwiftUI

struct AppBarRunningApplication {
    let bundleID: String
    let processID: pid_t
    let isHidden: Bool
}

@MainActor
final class AppBarPresentation: ObservableObject {
    @Published var enabled: Bool
    @Published var availableWidth: CGFloat = AppBarLayout.maximumWidth
    @Published var activeBundleID: String?
    @Published private(set) var visibleBundleIDs: Set<String> = []
    @Published var icons: [String: NSImage] = [:]
    @Published var error: String?
    private let defaults: UserDefaults
    private let runningApplicationsProvider: @MainActor () -> [AppBarRunningApplication]
    private let processesWithoutUsableWindowsProvider: @MainActor (Set<pid_t>) async -> Set<pid_t>
    private var runningFavorites: [AppBarRunningApplication] = []
    private var processesWithoutUsableWindows: Set<pid_t> = []
    private var windowProbe: Task<Void, Never>?

    init(
        defaults: UserDefaults = .standard,
        runningApplicationsProvider: @escaping @MainActor () -> [AppBarRunningApplication] = AppBarPresentation.systemRunningApplications,
        processesWithoutUsableWindowsProvider: @escaping @MainActor (Set<pid_t>) async -> Set<pid_t> = AppBarPresentation.systemProcessesWithoutUsableWindows
    ) {
        self.defaults = defaults
        self.runningApplicationsProvider = runningApplicationsProvider
        self.processesWithoutUsableWindowsProvider = processesWithoutUsableWindowsProvider
        defaults.removeObject(forKey: "appBar.placement")
        enabled = defaults.object(forKey: "appBar.enabled") as? Bool ?? true
    }

    static func systemRunningApplications() -> [AppBarRunningApplication] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard !app.isTerminated, let bundleID = app.bundleIdentifier else { return nil }
            return AppBarRunningApplication(bundleID: bundleID, processID: app.processIdentifier, isHidden: app.isHidden)
        }
    }

    static func systemProcessesWithoutUsableWindows(_ candidates: Set<pid_t>) async -> Set<pid_t> {
        await Task.detached(priority: .utility) {
            guard AXIsProcessTrusted() else { return Set<pid_t>() }
            return Set(candidates.filter { processID in
                let application = AXUIElementCreateApplication(processID)
                AXUIElementSetMessagingTimeout(application, 0.15)
                var value: CFTypeRef?
                let status = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value)
                return hasNoUsableWindows(status: status, windows: value as? [AXUIElement]) { window in
                    AXUIElementSetMessagingTimeout(window, 0.15)
                    var minimized: CFTypeRef?
                    return AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimized) == .success
                        && (minimized as? Bool) == true
                }
            })
        }.value
    }

    nonisolated static func hasNoUsableWindows<Window>(status: AXError, windows: [Window]?,
                                                       isMinimized: (Window) -> Bool) -> Bool {
        if status == .noValue { return true }
        guard status == .success, let windows else { return false }
        // 关闭最后一个窗口后进程可能继续运行，此时 AXWindows 返回空列表。
        return windows.allSatisfy(isMinimized)
    }

    func toggle() { enabled.toggle(); defaults.set(enabled, forKey: "appBar.enabled") }

    func displayedItems(from items: [AppShortcut]) -> [AppShortcut] {
        items.filter { visibleBundleIDs.contains($0.bundleId) }
    }

    func refreshVisibility(of items: [AppShortcut]) {
        let current = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if activeBundleID != current {
            activeBundleID = current
        }
        let favoriteIDs = Set(items.map(\.bundleId))
        runningFavorites = runningApplicationsProvider().filter { favoriteIDs.contains($0.bundleID) }
        processesWithoutUsableWindows.formIntersection(runningFavorites.map(\.processID))
        publishVisibleApplications()

        // 隐藏状态立即更新，跨进程读取窗口状态放到后台，避免卡住面板和手势。
        let candidates = Set(runningFavorites.lazy.filter { !$0.isHidden }.map(\.processID))
        guard windowProbe == nil, enabled, !candidates.isEmpty else { return }
        windowProbe = Task { [weak self, processesWithoutUsableWindowsProvider] in
            let unavailable = await processesWithoutUsableWindowsProvider(candidates)
            guard let self, !Task.isCancelled else { return }
            windowProbe = nil
            processesWithoutUsableWindows.subtract(candidates)
            processesWithoutUsableWindows.formUnion(unavailable)
            publishVisibleApplications()
        }
    }

    private func publishVisibleApplications() {
        let visible = Set(runningFavorites.compactMap { app in
            app.isHidden || processesWithoutUsableWindows.contains(app.processID) ? nil : app.bundleID
        })
        if visibleBundleIDs != visible {
            visibleBundleIDs = visible
        }
    }

    func stopWindowProbe() {
        windowProbe?.cancel()
        windowProbe = nil
    }

    func refreshApplications(_ items: [AppShortcut]) {
        refreshVisibility(of: items)
        let workspace = NSWorkspace.shared
        var images: [String: NSImage] = [:]

        for item in items {
            if let cached = icons[item.bundleId] {
                images[item.bundleId] = cached
                continue
            }
            if let url = workspace.urlForApplication(withBundleIdentifier: item.bundleId) {
                let icon = workspace.icon(forFile: url.path)
                icon.size = NSSize(width: 24, height: 24)
                images[item.bundleId] = icon
            }
        }
        if images.keys != icons.keys {
            icons = images
        }
    }
}

@MainActor
struct AppBarView: View {
    @ObservedObject var store: AppShortcutsStore
    @ObservedObject var presentation: AppBarPresentation
    var open: (AppShortcut) -> Void
    var manage: () -> Void
    var showMore: ([AppShortcut]) -> Void = { _ in }

    var body: some View {
        let displayed = presentation.displayedItems(from: store.items)
        let layout = AppBarCapacity(count: displayed.count,
                                    availableWidth: presentation.availableWidth)
        HStack(spacing: 0) {
            ForEach(Array(displayed.prefix(layout.visibleCount))) { item in
                Button { open(item) } label: {
                    AppBarIcon(item: item, presentation: presentation)
                }
                .buttonStyle(.plain)
                .help(item.name)
                .accessibilityLabel("切换到 \(item.name)")
                .accessibilityIdentifier("appBar.\(item.bundleId)")
            }
            if layout.hasOverflow {
                Button { showMore(Array(displayed.dropFirst(layout.visibleCount))) } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(width: AppBarLayout.cellSize, height: AppBarLayout.cellSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("更多常用应用")
                .accessibilityLabel("更多常用应用")
            }
        }
        .padding(.horizontal, 4)
        .foregroundStyle(.white.opacity(0.9))
        .background(junimoSurfaceFill, in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.09), lineWidth: 1))
        .clipShape(Capsule())
        .contextMenu { Button("管理常用应用…", action: manage) }
        .accessibilityIdentifier("appBar.right")
    }
}

@MainActor
struct AppBarIcon: View {
    let item: AppShortcut
    @ObservedObject var presentation: AppBarPresentation
    var body: some View {
        let isActive = presentation.activeBundleID == item.bundleId
        Group {
            if let image = presentation.icons[item.bundleId] {
                Image(nsImage: image).resizable().interpolation(.high)
            } else { Image(systemName: "app.dashed").resizable().scaledToFit() }
        }
        .frame(width: AppBarLayout.iconSize, height: AppBarLayout.iconSize)
        .frame(width: AppBarLayout.cellSize, height: AppBarLayout.cellSize)
        .background(isActive ? junimoAccent.opacity(0.16) : .clear,
                    in: RoundedRectangle(cornerRadius: 7).inset(by: 1.5))
        .overlay {
            if isActive {
                RoundedRectangle(cornerRadius: 7).inset(by: 1.5)
                    .stroke(junimoAccent.opacity(0.85), lineWidth: 1.25)
            }
        }
        .accessibilityValue(isActive ? "当前应用" : "未选中")
        .contentShape(Rectangle())
    }
}

@MainActor
struct AppShortcutManagerView: View {
    @ObservedObject var store: AppShortcutsStore
    @ObservedObject var presentation: AppBarPresentation
    var add: () -> Void
    @State private var selection: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("常用应用").font(.title2.bold())
                Spacer()
                Text("\(store.items.count) / 12").foregroundStyle(.secondary)
            }
            Text("仅在应用栏中显示已启动的收藏应用，避免误触打开未运行的应用。").foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(store.items) { item in
                        Button { selection = item.bundleId } label: {
                            HStack(spacing: 10) {
                                if let icon = presentation.icons[item.bundleId] {
                                    Image(nsImage: icon).resizable().frame(width: 26, height: 26)
                                } else {
                                    Image(systemName: "app.dashed").frame(width: 26, height: 26)
                                }
                                Text(item.name).lineLimit(1).help(item.name)
                                if presentation.icons[item.bundleId] == nil {
                                    Text("未安装").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(selection == item.bundleId ? Color.accentColor.opacity(0.2) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                    }
                }.padding(4)
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                if store.isLoaded && store.items.isEmpty { Text("还没有常用应用，点击“添加”选择。").foregroundStyle(.secondary) }
            }
            HStack {
                Button("添加…", action: add)
                Button("移除") { change { $0.removeAll { $0.id == selection } } }
                    .disabled(selection == nil)
                Divider().frame(height: 16)
                Button("上移") { move(-1) }.disabled(selectedIndex == nil || selectedIndex == 0)
                Button("下移") { move(1) }.disabled(selectedIndex == nil || selectedIndex == store.items.count - 1)
                Spacer()
                if store.isSaving { ProgressView().controlSize(.small) }
            }.disabled(!store.isLoaded || store.isSaving)
            if let error = store.error ?? presentation.error {
                Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled)
            }
            if !store.isLoaded { Text("正在连接后端…").foregroundStyle(.secondary) }
        }
        .padding(20)
        .frame(width: 460, height: 370)
        .background(Color(nsColor: .windowBackgroundColor))
    }
    private var selectedIndex: Int? { store.items.firstIndex { $0.id == selection } }
    private func change(_ mutation: (inout [AppShortcut]) -> Void) {
        var proposed = store.items
        mutation(&proposed)
        let revision = store.revision
        Task { await store.save(proposed, basedOn: revision) }
    }
    private func move(_ delta: Int) {
        guard let index = selectedIndex, store.items.indices.contains(index + delta) else { return }
        change { $0.swapAt(index, index + delta) }
    }
}
