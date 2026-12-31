import Darwin
import Foundation
import OSLog

// 只有桌面应用显式启用。事件在主线程打时间戳，文件操作交给串行队列。
@MainActor
public enum RingLog {
    private static var file: URL?
    private static let writer = DispatchQueue(label: "local.junimo.ring-log", qos: .utility)
    private static var revision: UInt64 = 0

    public static func start(in directory: URL) {
        revision = 0
        file = directory.appendingPathComponent("ring-shell.jsonl")
        record("shell_start")
    }

    static func applied(_ snapshot: SurfaceState) {
        revision = snapshot.revision
        record("applied", [
            "working": snapshot.activity.isWorking == true,
            "visible": snapshot.showsCodex,
            "approval": snapshot.activity.approvalThreadId != nil,
            "gravity": snapshot.antigravity?.isWorking == true
        ])
    }

    public static func record(_ event: String, _ fields: [String: Any] = [:]) {
        guard let file else { return }
        var row = fields
        row["event"] = event
        row["shell"] = getpid()
        row["ms"] = Int64(Date().timeIntervalSince1970 * 1000)
        row["revision"] = row["revision"] ?? revision
        guard var data = try? JSONSerialization.data(withJSONObject: row) else { return }
        data.append(10)
        writer.async { [data] in
            do { try append(data, to: file) }
            catch { Logger(subsystem: "local.junimo.shell", category: "ring").error("圆环日志写入失败") }
        }
    }

    public static func stop() {
        record("shell_stop")
        file = nil
        writer.sync {}
    }

    private nonisolated static func append(_ data: Data, to file: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let path = file.path
        if let size = try? fm.attributesOfItem(atPath: path)[.size] as? NSNumber,
           size.intValue + data.count > 512 * 1024, rename(path, path + ".1") != 0 {
            throw CocoaError(.fileWriteUnknown)
        }
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
    }
}
