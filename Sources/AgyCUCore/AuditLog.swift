import CoreGraphics
import Darwin
import Foundation

/// Filesystem paths and secure permissions for `agy-cu` runtime artifacts.
public enum StoragePaths {
    public static let rootDir = "/tmp/agy-cu"
    public static let capturesDir = "/tmp/agy-cu/captures"
    public static let outputsDir = "/tmp/agy-cu/outputs"
    public static let auditLogPath = "/tmp/agy-cu/audit.jsonl"

    public static func ensureDirectories() {
        let fm = FileManager.default
        for dir in [rootDir, capturesDir, outputsDir] {
            if !fm.fileExists(atPath: dir) {
                try? fm.createDirectory(
                    atPath: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } else {
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
            }
        }
    }

    /// Delete capture images older than `maxAgeSeconds` (default 10 minutes).
    public static func pruneExpiredCaptures(maxAgeSeconds: TimeInterval = 600) {
        ensureDirectories()
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-maxAgeSeconds)
        for dir in [capturesDir, outputsDir] {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in entries {
                let full = (dir as NSString).appendingPathComponent(name)
                if let attrs = try? fm.attributesOfItem(atPath: full),
                   let mtime = attrs[.modificationDate] as? Date,
                   mtime < cutoff {
                    try? fm.removeItem(atPath: full)
                }
            }
        }
    }

    /// Delete explicit session capture files on `cu_release`.
    public static func deleteFiles(_ paths: [String]) {
        let fm = FileManager.default
        for p in paths {
            try? fm.removeItem(atPath: p)
        }
    }
}

/// Append-only redacted JSONL audit log for all computer-use actions.
public final class AuditLogger {
    private let logPath: String
    private let isoFormatter: ISO8601DateFormatter
    private let lock = NSLock()

    public init(logPath: String = StoragePaths.auditLogPath) {
        self.logPath = logPath
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoFormatter = fmt
    }

    public func record(
        tool: String,
        windowId: CGWindowID?,
        bundleId: String?,
        ok: Bool,
        method: String? = nil,
        errorCode: String? = nil,
        targetSummary: String? = nil,
        extra: [String: Any] = [:]
    ) {
        StoragePaths.ensureDirectories()
        var entry: [String: Any] = [
            "ts": isoFormatter.string(from: Date()),
            "tool": tool,
            "ok": ok
        ]
        if let wid = windowId { entry["window_id"] = Int(wid) }
        if let bid = bundleId { entry["bundle_id"] = bid }
        if let m = method { entry["method"] = m }
        if let ec = errorCode { entry["error_code"] = ec }
        if let ts = targetSummary { entry["target"] = ts }
        for (k, v) in extra {
            entry[k] = v
        }

        let line = JSONCodec.stringify(entry) + "\n"
        guard let data = line.data(using: .utf8) else { return }

        lock.lock()
        defer { lock.unlock() }
        let parentDir = (logPath as NSString).deletingLastPathComponent
        if !parentDir.isEmpty {
            try? FileManager.default.createDirectory(
                atPath: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let fd = Darwin.open(logPath, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }
        data.withUnsafeBytes { buf in
            var written = 0
            while written < buf.count {
                let n = Darwin.write(fd, buf.baseAddress!.advanced(by: written), buf.count - written)
                if n <= 0 { break }
                written += n
            }
        }
    }
}
