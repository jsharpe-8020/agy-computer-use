import Foundation
import OSAKit

/// In-process compiled `OSAScript` cache executing AppleScripts on a dedicated serial queue.
/// Eliminates the ~100 ms `/usr/bin/osascript` fork/compile/teardown floor while staying
/// strictly bounded by `with timeout of N seconds` + semaphore wait with subprocess fallback.
public final class OSAScriptCache: @unchecked Sendable {
    public struct ExecResult: Sendable {
        public let stdout: String
        public let stderr: String
        public let exitCode: Int32
    }

    private struct CacheKey: Hashable {
        let source: String
        let timeoutSec: Int
    }

    private struct CompiledEntry {
        let script: OSAScript
        let hasHandler: Bool
    }

    public static let handlerName = "agy_exec"

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "agy-cu.osa", qos: .userInteractive)
    private var cache: [CacheKey: CompiledEntry] = [:]
    private let maxEntries: Int

    public init(maxEntries: Int = 64) {
        self.maxEntries = max(8, maxEntries)
    }

    public var cachedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cache.count
    }

    public func clear() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }

    /// Rewrites `on run argv` / `end run` into a named handler `on agy_exec(argv)` / `end agy_exec`
    /// because `OSAScript.executeHandler(withName: "run", ...)` returns error `-1708` on macOS.
    /// Scripts without `on run argv` are wrapped directly in `with timeout of N seconds ... end timeout`.
    public static func rewriteForHandler(_ script: String, timeoutSeconds: Int) -> (source: String, hasHandler: Bool) {
        let tSec = max(1, min(120, timeoutSeconds))
        let lines = script.components(separatedBy: "\n")

        var onRunIdx: Int?
        var endRunIdx: Int?

        for (i, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces).lowercased()
            if onRunIdx == nil && (trimmed == "on run argv" || trimmed.hasPrefix("on run argv ")) {
                onRunIdx = i
            } else if onRunIdx != nil && trimmed == "end run" {
                endRunIdx = i
            }
        }

        if let start = onRunIdx, let end = endRunIdx, end > start {
            var rewritten: [String] = []
            rewritten.reserveCapacity(lines.count + 4)
            for (i, line) in lines.enumerated() {
                if i == start {
                    rewritten.append("on \(handlerName)(argv)")
                    rewritten.append("    with timeout of \(tSec) seconds")
                } else if i == end {
                    rewritten.append("    end timeout")
                    rewritten.append("end \(handlerName)")
                } else {
                    rewritten.append(line)
                }
            }
            return (rewritten.joined(separator: "\n"), true)
        }

        let wrapped = """
        with timeout of \(tSec) seconds
        \(script)
        end timeout
        """
        return (wrapped, false)
    }

    private static func sanitizeTimeout(_ raw: Double) -> Double {
        (raw.isFinite && raw > 0) ? min(max(raw, 0.1), 120.0) : 5.0
    }

    /// Execute `script` synchronously on the calling thread (safe inside a clean `--osa-worker`
    /// main thread without AppKit/HIToolbox initialized, and for pure non-remote AppleScripts).
    public func executeOnCurrentThread(
        _ script: String,
        args: [String] = [],
        timeoutSec: Double = 5.0
    ) -> ExecResult? {
        let safeSec = Self.sanitizeTimeout(timeoutSec)
        let ceilSec = max(1, min(120, Int(ceil(safeSec))))
        let key = CacheKey(source: script, timeoutSec: ceilSec)

        let entry: CompiledEntry
        lock.lock()
        let existing = cache[key]
        lock.unlock()

        if let existing {
            entry = existing
        } else {
            let (rewritten, hasHandler) = Self.rewriteForHandler(script, timeoutSeconds: ceilSec)
            let compiled = OSAScript(source: rewritten)
            var compileErr: NSDictionary?
            guard compiled.compileAndReturnError(&compileErr) else {
                return nil
            }
            entry = CompiledEntry(script: compiled, hasHandler: hasHandler)
            lock.lock()
            if cache.count >= maxEntries {
                cache.removeAll()
            }
            cache[key] = entry
            lock.unlock()
        }

        var runErr: NSDictionary?
        let descriptor: NSAppleEventDescriptor?
        if entry.hasHandler {
            descriptor = entry.script.executeHandler(
                withName: Self.handlerName,
                arguments: [args],
                error: &runErr
            )
        } else {
            descriptor = entry.script.executeAndReturnError(&runErr)
        }

        if let runErr {
            let errNum = (runErr["OSAScriptErrorNumberKey"] as? NSNumber)?.int32Value ?? -1
            let errMsg = (runErr["OSAScriptErrorMessageKey"] as? String) ?? runErr.description
            if errNum == -1712 {
                return ExecResult(
                    stdout: "",
                    stderr: "osascript timed out after \(timeoutSec)s (AppleEvent -1712: \(errMsg))",
                    exitCode: -1
                )
            }
            return ExecResult(
                stdout: "",
                stderr: "\(errMsg) (\(errNum))",
                exitCode: 1
            )
        }
        return ExecResult(stdout: Self.descriptorToString(descriptor), stderr: "", exitCode: 0)
    }

    /// Execute `script` via cached compiled `OSAScript` on the dedicated serial OSA queue.
    /// Returns `nil` when compilation fails or when the queue fails to complete within the deadline,
    /// signaling the caller to fall back cleanly to `/usr/bin/osascript`.
    public func execute(
        _ script: String,
        args: [String] = [],
        timeoutSec: Double = 5.0
    ) -> ExecResult? {
        let ceilSec = max(1, Int(ceil(timeoutSec)))
        let deadline = max(timeoutSec + 0.75, Double(ceilSec) + 0.5)

        let sem = DispatchSemaphore(value: 0)
        var out: ExecResult?
        let outLock = NSLock()

        queue.async(execute: { [weak self] () -> Void in
            defer { sem.signal() }
            guard let self else { return }
            let res = self.executeOnCurrentThread(script, args: args, timeoutSec: timeoutSec)
            outLock.lock()
            out = res
            outLock.unlock()
        })

        if sem.wait(timeout: .now() + deadline) == .timedOut {
            return ExecResult(
                stdout: "",
                stderr: "osascript timed out after \(timeoutSec)s (in-process OSA queue deadline exceeded; side-effect status unknown)",
                exitCode: -1
            )
        }

        outLock.lock()
        defer { outLock.unlock() }
        return out
    }

    /// Main-thread worker loop for `agy-cu --osa-worker`.
    /// Runs compiled `OSAScript` with zero AppKit/HIToolbox initialized so remote Chrome AppleEvents
    /// never deadlock inside `AEDefaultActiveProc -> WNEInternal`.
    public static func runWorkerLoop() {
        let cache = OSAScriptCache(maxEntries: 64)
        let stdoutHandle = FileHandle.standardOutput
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let data = trimmed.data(using: .utf8),
                  let req = JSONCodec.parseObject(data),
                  let script = req["script"] as? String else {
                let errLine = JSONCodec.stringify(["ok": false, "stdout": "", "stderr": "invalid worker request", "exit_code": 1]) + "\n"
                if let d = errLine.data(using: .utf8) { stdoutHandle.write(d); fflush(stdout) }
                continue
            }
            let args = (req["args"] as? [String]) ?? []
            let timeoutSec = (req["timeout_sec"] as? NSNumber)?.doubleValue ?? 5.0
            let reply: [String: Any]
            if let res = cache.executeOnCurrentThread(script, args: args, timeoutSec: timeoutSec) {
                reply = [
                    "ok": true,
                    "stdout": res.stdout,
                    "stderr": res.stderr,
                    "exit_code": Int(res.exitCode)
                ]
            } else {
                reply = ["ok": false, "stdout": "", "stderr": "compile_failed", "exit_code": 2]
            }
            if let d = (JSONCodec.stringify(reply) + "\n").data(using: .utf8) {
                stdoutHandle.write(d)
                fflush(stdout)
            }
        }
    }

    private static func descriptorToString(_ desc: NSAppleEventDescriptor?) -> String {
        guard let desc else { return "" }
        if let s = desc.stringValue {
            return s
        }
        return desc.description
    }
}

/// Persistent warm `agy-cu --osa-worker` helper process running compiled `OSAScript` on its
/// clean main thread (avoiding AppKit/HIToolbox `WNEInternal` deadlocks and eliminating ~100 ms
/// `/usr/bin/osascript` fork + compile overhead on every Chrome call).
public final class PersistentOSAWorker: @unchecked Sendable {
    private let lock = NSLock()
    private var proc: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var readBuffer = Data()
    private let explicitBinaryPath: String?

    public init(binaryPath: String? = nil) {
        self.explicitBinaryPath = binaryPath
    }

    deinit {
        shutdown()
    }

    private func resolveWorkerBinary() -> String? {
        if let explicit = explicitBinaryPath, FileManager.default.isExecutableFile(atPath: explicit) {
            return explicit
        }
        let selfExe = Bundle.main.executableURL?.path ?? CommandLine.arguments[0]
        if URL(fileURLWithPath: selfExe).lastPathComponent == "agy-cu",
           FileManager.default.isExecutableFile(atPath: selfExe) {
            return selfExe
        }
        let sibling = URL(fileURLWithPath: selfExe).deletingLastPathComponent().appendingPathComponent("agy-cu").path
        if FileManager.default.isExecutableFile(atPath: sibling) {
            return sibling
        }
        return nil
    }

    public func execute(_ script: String, args: [String] = [], timeoutSec: Double = 5.0) -> OSAScriptCache.ExecResult? {
        lock.lock()
        defer { lock.unlock() }

        guard ensureStartedLocked(), let inHandle = stdinHandle, let outHandle = stdoutHandle else {
            return nil
        }

        let safeTimeout = (timeoutSec.isFinite && timeoutSec > 0) ? min(max(timeoutSec, 0.1), 120.0) : 5.0
        let reqLine = JSONCodec.stringify([
            "script": script,
            "args": args,
            "timeout_sec": safeTimeout
        ]) + "\n"
        guard let reqData = reqLine.data(using: .utf8) else { return nil }

        do {
            try inHandle.write(contentsOf: reqData)
        } catch {
            shutdownLocked()
            return nil
        }

        let sem = DispatchSemaphore(value: 0)
        var lineDataOut: Data?
        var restDataOut: Data?
        let outLock = NSLock()
        let initialBuf = readBuffer
        readBuffer.removeAll(keepingCapacity: true)

        DispatchQueue.global(qos: .userInteractive).async {
            var buf = initialBuf
            while true {
                if let nl = buf.firstIndex(of: 0x0A) {
                    let line = Data(buf[buf.startIndex..<nl])
                    let rest = Data(buf[(nl + 1)...])
                    outLock.lock()
                    lineDataOut = line
                    restDataOut = rest
                    outLock.unlock()
                    sem.signal()
                    return
                }
                let chunk = outHandle.availableData
                if chunk.isEmpty {
                    sem.signal()
                    return
                }
                buf.append(chunk)
            }
        }

        let deadline = max(safeTimeout + 0.75, 2.0)
        if sem.wait(timeout: .now() + deadline) == .timedOut {
            shutdownLocked()
            return OSAScriptCache.ExecResult(
                stdout: "",
                stderr: "osascript timed out after \(safeTimeout)s (osa-worker killed; side-effect status unknown)",
                exitCode: -1
            )
        }

        outLock.lock()
        let lineData = lineDataOut
        let restData = restDataOut
        outLock.unlock()
        if let restData {
            readBuffer = restData
        }
        guard let lineData,
              let obj = JSONCodec.parseObject(lineData),
              (obj["ok"] as? Bool) == true else {
            return nil
        }
        return OSAScriptCache.ExecResult(
            stdout: obj["stdout"] as? String ?? "",
            stderr: obj["stderr"] as? String ?? "",
            exitCode: Int32((obj["exit_code"] as? NSNumber)?.intValue ?? 0)
        )
    }

    public func shutdown() {
        lock.lock()
        shutdownLocked()
        lock.unlock()
    }

    private func ensureStartedLocked() -> Bool {
        if let p = proc, p.isRunning {
            return true
        }
        shutdownLocked()
        guard let bin = resolveWorkerBinary() else { return false }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["--osa-worker"]
        let inPipe = Pipe()
        let outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle(forWritingAtPath: "/dev/null")
        do {
            try p.run()
        } catch {
            return false
        }
        proc = p
        stdinHandle = inPipe.fileHandleForWriting
        stdoutHandle = outPipe.fileHandleForReading
        readBuffer.removeAll(keepingCapacity: true)
        return true
    }

    private func shutdownLocked() {
        try? stdinHandle?.close()
        try? stdoutHandle?.close()
        stdinHandle = nil
        stdoutHandle = nil
        readBuffer.removeAll()
        if let p = proc {
            if p.isRunning {
                Darwin.kill(p.processIdentifier, SIGKILL)
                p.waitUntilExit()
            }
            proc = nil
        }
    }
}
