import Darwin
import Foundation

/// Spill-to-file output truncation guard preventing oversized DOM/eval/script payloads
/// from blowing the LLM context window. Head (60%) + tail (35%) preview is returned inline;
/// full bytes are stored atomically in `/tmp/agy-cu/outputs` (`0o700` dir, `0o600` file).
public enum OutputGuard {
    public struct TruncateResult: Sendable {
        public let text: String
        public let truncated: Bool
        public let fullPath: String?
        public let totalBytes: Int
    }

    public static var defaultMaxBytes: Int {
        if let raw = ProcessInfo.processInfo.environment["AGY_CU_MAX_PAYLOAD_BYTES"],
           let parsed = Int(raw), parsed >= 1024 {
            return parsed
        }
        return 48_000
    }

    public static func truncateIfNeeded(
        _ text: String,
        maxBytes: Int = OutputGuard.defaultMaxBytes,
        label: String = "output",
        outputsDir: String = StoragePaths.outputsDir
    ) -> TruncateResult {
        let data = Data(text.utf8)
        let total = data.count
        guard maxBytes >= 256, total > maxBytes else {
            return TruncateResult(text: text, truncated: false, fullPath: nil, totalBytes: total)
        }

        let safeLabel = label
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9_-]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let prefixName = safeLabel.isEmpty ? "output" : String(safeLabel.prefix(24))
        let fileName = "\(prefixName)-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6)).txt"
        let fullPath = (outputsDir as NSString).appendingPathComponent(fileName)

        let fm = FileManager.default
        var savedPath: String?
        var dirSt = stat()
        let exists = Darwin.lstat(outputsDir, &dirSt) == 0
        let dirSafe: Bool
        if exists {
            let mode = dirSt.st_mode & S_IFMT
            dirSafe = (mode == S_IFDIR)
            if dirSafe {
                _ = Darwin.chmod(outputsDir, 0o700)
            }
        } else {
            try? fm.createDirectory(atPath: outputsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            dirSafe = (Darwin.lstat(outputsDir, &dirSt) == 0) && ((dirSt.st_mode & S_IFMT) == S_IFDIR)
        }
        if dirSafe {
            let fd = Darwin.open(fullPath, O_CREAT | O_WRONLY | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
            if fd >= 0 {
                data.withUnsafeBytes { buf in
                    var written = 0
                    while written < buf.count {
                        let n = Darwin.write(fd, buf.baseAddress!.advanced(by: written), buf.count - written)
                        if n <= 0 { break }
                        written += n
                    }
                }
                _ = Darwin.close(fd)
                savedPath = fullPath
            }
        }

        let headBytes = max(64, Int(Double(maxBytes) * 0.60))
        let tailBytes = max(32, Int(Double(maxBytes) * 0.35))
        let head = decodeUTF8Prefix(data, limit: headBytes)
        let tail = decodeUTF8Suffix(data, limit: tailBytes)
        let omitted = max(0, total - head.utf8.count - tail.utf8.count)
        let locNote = savedPath.map { " Full output saved to \($0)" } ?? ""
        let preview = "\(head)\n\n... [TRUNCATED \(omitted) of \(total) bytes.\(locNote)] ...\n\n\(tail)"
        return TruncateResult(text: preview, truncated: true, fullPath: savedPath, totalBytes: total)
    }

    private static func decodeUTF8Prefix(_ data: Data, limit: Int) -> String {
        var end = min(limit, data.count)
        while end > 0 && end < data.count && (data[end] & 0xC0) == 0x80 {
            end -= 1
        }
        return String(decoding: data.prefix(end), as: UTF8.self)
    }

    private static func decodeUTF8Suffix(_ data: Data, limit: Int) -> String {
        let count = data.count
        var start = max(0, count - limit)
        while start < count && (data[start] & 0xC0) == 0x80 {
            start += 1
        }
        return String(decoding: data.suffix(count - start), as: UTF8.self)
    }

    /// Attach explicit untrusted-content taint metadata on external DOM / AX payloads
    /// so downstream harnesses can separate tool instructions from untrusted page/app text.
    public static func attachTaintMetadata(_ payload: inout [String: Any], source: String) {
        payload["content_trust"] = "untrusted_external"
        payload["taint_boundary"] = source
    }
}

/// Lightweight per-phase latency collector with optional OTLP-compatible JSONL span export
/// enabled when `AGY_CU_OTEL_LOG=<path>` is set (inspired by `block/goose` native OTel).
public final class PhaseTimer: @unchecked Sendable {
    private let lock = NSLock()
    private let startTime: CFAbsoluteTime
    private var phasesMs: [String: Double] = [:]

    public init() {
        self.startTime = CFAbsoluteTimeGetCurrent()
    }

    public func record(_ phase: String, durationMs: Double) {
        let rounded = (durationMs * 100.0).rounded() / 100.0
        lock.lock()
        phasesMs[phase] = rounded
        lock.unlock()
    }

    public func measure<T>(_ phase: String, _ block: () throws -> T) rethrows -> T {
        let t0 = CFAbsoluteTimeGetCurrent()
        defer { record(phase, durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0) }
        return try block()
    }

    public func snapshot() -> [String: Double] {
        let total = ((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0 * 100.0).rounded() / 100.0
        lock.lock()
        var out = phasesMs
        lock.unlock()
        out["total"] = total
        return out
    }

    public static func emitOTelSpan(
        tool: String,
        ok: Bool,
        phasesMs: [String: Double],
        errorCode: String? = nil,
        logPath: String? = ProcessInfo.processInfo.environment["AGY_CU_OTEL_LOG"]
    ) {
        guard let rawPath = logPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty else {
            return
        }
        let parent = (rawPath as NSString).deletingLastPathComponent
        if !parent.isEmpty {
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var span: [String: Any] = [
            "trace_id": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            "span_id": String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased(),
            "name": "agy_cu.\(tool)",
            "status": ok ? "OK" : "ERROR",
            "ts": ISO8601DateFormatter().string(from: Date()),
            "attributes": phasesMs
        ]
        if let ec = errorCode { span["error_code"] = ec }
        let line = JSONCodec.stringify(span) + "\n"
        guard let data = line.data(using: .utf8) else { return }
        let fd = Darwin.open(rawPath, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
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
