import Foundation

public protocol ShellBackendClient: AnyObject {
    var supportsLongPolling: Bool { get }
    func start() async throws
    func stop()
    func loadState() async throws -> SurfaceState
    func waitForStateChange() async throws -> SurfaceState?
}

public extension ShellBackendClient {
    var supportsLongPolling: Bool { false }
    func waitForStateChange() async throws -> SurfaceState? {
        try await loadState()
    }
}

public final class LocalBackendClient: ShellBackendClient, AppShortcutsBackend {
    private struct HealthResponse: Decodable {
        var status: String
        var protocolVersion: Int
        var instanceId: String?
    }

    // 304 在本地协议中表示没有新状态。共享缓存可能把上一实例的旧响应体
    // 和本次 304 的新实例头合并，导致旧 revision 跨进程覆盖当前状态。
    private static let transport: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    private static let supportedProtocolVersion = 7
    private static let longPollWaitMilliseconds = 25_000
    private static let longPollRequestTimeout: TimeInterval = 35
    private static let stateVersionHeader = "X-Junimo-State-Version"
    private let port: Int
    private let ringLogDirectory: URL?
    private let connectionLock = NSLock()
    private var lastStateVersion: UInt64?
    private var process: Process?
    private var instanceID: String?

    // 新版 v7 在完整状态响应中提供游标；旧版 v7 同样能通过健康检查。
    public var supportsLongPolling: Bool { currentStateVersion() != nil }
    public var shortcutsInstanceID: String? { connectionLock.withLock { instanceID } }

    public init(port: Int = 44832, ringLogDirectory: URL? = nil) {
        self.ringLogDirectory = ringLogDirectory
        self.port = port
    }

    public func start() async throws {
        if let process {
            if process.isRunning {
                try await waitUntilHealthy()
                return
            }
            stop()
        }
        guard let executableURL = backendExecutableURL() else {
            throw BackendError.executableNotFound
        }

        let process = Process()
        let instanceID = UUID().uuidString
        process.executableURL = executableURL
        process.environment = ProcessInfo.processInfo.environment.merging([
            "JUNIMO_BACKEND_PORT": "\(port)",
            "JUNIMO_INSTANCE_ID": instanceID
        ]) { _, new in new }
        if let ringLogDirectory { process.environment?["JUNIMO_RING_LOG_DIR"] = ringLogDirectory.path }
        self.process = process
        resetConnection(instanceID: instanceID)
        do {
            try process.run()
            try await waitUntilHealthy()
        } catch {
            stop()
            throw error
        }
    }

    public func stop() {
        if let process, process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        process = nil
        resetConnection(instanceID: nil)
    }

    public func loadState() async throws -> SurfaceState {
        guard process?.isRunning == true else { throw BackendError.backendExited }
        let (data, response) = try await Self.transport.data(from: baseURL.appendingPathComponent("state"))
        try validate(response)
        return try decodeState(data, response: response)
    }

    public func waitForStateChange() async throws -> SurfaceState? {
        try await waitForStateChange(waitMilliseconds: Self.longPollWaitMilliseconds)
    }

    func waitForStateChange(waitMilliseconds: Int) async throws -> SurfaceState? {
        guard let after = currentStateVersion() else {
            return try await loadState()
        }
        guard process?.isRunning == true else { throw BackendError.backendExited }
        var components = URLComponents(url: baseURL.appendingPathComponent("state"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "after", value: "\(after)"),
            URLQueryItem(name: "wait", value: "\(waitMilliseconds)")
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = Self.longPollRequestTimeout
        let (data, response) = try await Self.transport.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode == 304 {
            try validateInstance(http)
            if ringLogDirectory != nil { await RingLog.record("unchanged", ["version": after]) }
            return nil
        }
        try validate(response)
        return try decodeState(data, response: response)
    }

    public func loadAppShortcuts() async throws -> AppShortcutList {
        try await requestShortcuts(items: nil)
    }

    public func waitForAppShortcutsChange(after revision: UInt64) async throws -> AppShortcutList? {
        guard process?.isRunning == true else { throw BackendError.backendExited }
        var components = URLComponents(url: baseURL.appendingPathComponent("app-shortcuts"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "after", value: "\(revision)"),
            URLQueryItem(name: "wait", value: "\(Self.longPollWaitMilliseconds)")
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = Self.longPollRequestTimeout
        let (data, response) = try await Self.transport.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode == 304 {
            try validateInstance(http)
            return nil
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try validateInstance(http)
            throw AppShortcutError.message(String(data: data, encoding: .utf8) ?? "常用应用请求失败")
        }
        try validate(response)
        return try JSONDecoder().decode(AppShortcutList.self, from: data)
    }

    public func saveAppShortcuts(_ items: [AppShortcut], revision: UInt64) async throws -> AppShortcutList {
        try await saveAppShortcuts(items, revision: revision, instanceID: shortcutsInstanceID)
    }

    public func saveAppShortcuts(_ items: [AppShortcut], revision: UInt64, instanceID: String?) async throws -> AppShortcutList {
        guard let instanceID, instanceID == shortcutsInstanceID else { throw AppShortcutError.conflict }
        return try await requestShortcuts(items: items, revision: revision, expectedInstanceID: instanceID)
    }

    public func selectAppShortcut(_ selection: AppShortcutSelectionRequest) async throws -> AppShortcut? {
        guard process?.isRunning == true else { throw BackendError.backendExited }
        var request = URLRequest(url: baseURL.appendingPathComponent("app-shortcuts/selection"))
        request.httpMethod = "POST"
        request.timeoutInterval = 2
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(shortcutsInstanceID, forHTTPHeaderField: "X-Junimo-Instance-ID")
        request.httpBody = try JSONEncoder().encode(selection)
        let (data, response) = try await Self.transport.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode == 409 {
            try validateInstance(http)
            throw AppShortcutError.conflict
        }
        try validate(response)
        struct Selection: Decodable { let item: AppShortcut? }
        return try JSONDecoder().decode(Selection.self, from: data).item
    }

    private func requestShortcuts(items: [AppShortcut]?, revision: UInt64 = 0, expectedInstanceID: String? = nil) async throws -> AppShortcutList {
        guard process?.isRunning == true else { throw BackendError.backendExited }
        var request = URLRequest(url: baseURL.appendingPathComponent("app-shortcuts"))
        request.timeoutInterval = 5
        if let items {
            request.httpMethod = "PUT"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(expectedInstanceID, forHTTPHeaderField: "X-Junimo-Instance-ID")
            request.httpBody = try JSONEncoder().encode(AppShortcutList(items: items, revision: revision))
        }
        let (data, response) = try await Self.transport.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try validateInstance(http)
            if http.statusCode == 409 { throw AppShortcutError.conflict }
            throw AppShortcutError.message(String(data: data, encoding: .utf8) ?? "常用应用请求失败")
        }
        try validate(response)
        return try JSONDecoder().decode(AppShortcutList.self, from: data)
    }

    private var baseURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    // 协议兼容不代表进程归属一致；只接受本次启动生成的实例标识。
    private func isHealthy() async throws -> Bool {
        guard let instanceID = shortcutsInstanceID, process?.isRunning == true else { return false }
        do {
            let (data, response) = try await Self.transport.data(from: baseURL.appendingPathComponent("health"))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                return false
            }
            let health = try JSONDecoder().decode(HealthResponse.self, from: data)
            return health.status == "ok" && health.protocolVersion == Self.supportedProtocolVersion
                && health.instanceId == instanceID
        } catch {
            return false
        }
    }

    private func waitUntilHealthy() async throws {
        for _ in 0..<30 {
            guard process?.isRunning == true else { throw BackendError.backendExited }
            if try await isHealthy() {
                return
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw BackendError.healthCheckTimedOut
    }

    private func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
            throw BackendError.invalidResponse
        }
        try validateInstance(http)
    }

    private func validateInstance(_ http: HTTPURLResponse) throws {
        guard let instanceID = shortcutsInstanceID, http.value(forHTTPHeaderField: "X-Junimo-Instance-ID") == instanceID else {
            throw BackendError.instanceMismatch
        }
    }

    func currentStateVersion() -> UInt64? {
        connectionLock.withLock { lastStateVersion }
    }

    private func setLastStateVersion(_ version: UInt64?) {
        connectionLock.withLock { lastStateVersion = version }
    }

    private func resetConnection(instanceID: String?) {
        connectionLock.withLock {
            self.instanceID = instanceID
            lastStateVersion = nil
        }
    }

    func decodeState(_ data: Data, response: URLResponse) throws -> SurfaceState {
        let snapshot = try JSONDecoder().decode(SurfaceState.self, from: data)
        let http = response as? HTTPURLResponse
        let header = http?.value(forHTTPHeaderField: Self.stateVersionHeader)
        setLastStateVersion(header.flatMap(UInt64.init))
        return snapshot
    }

    private func backendExecutableURL() -> URL? {
        if let override = ProcessInfo.processInfo.environment["JUNIMO_BACKEND_EXECUTABLE"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        if let bundled = Bundle.main.url(forAuxiliaryExecutable: "junimo-backend") {
            return bundled
        }
        if let executableURL = Bundle.main.executableURL {
            let sibling = executableURL.deletingLastPathComponent().appendingPathComponent("junimo-backend")
            if FileManager.default.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }
        let direct = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/direct/junimo-backend")
        return FileManager.default.isExecutableFile(atPath: direct.path) ? direct : nil
    }
}

public enum BackendError: Error, Equatable {
    case executableNotFound
    case healthCheckTimedOut
    case invalidResponse
    case backendExited
    case instanceMismatch
}
