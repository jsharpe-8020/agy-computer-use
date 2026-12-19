import Foundation
import JavaScriptCore

/// In-process sandboxed JavaScriptCore control-flow runtime for `cu_script`.
/// Gives any MCP model (DeepSeek, Claude, Gemini, Cursor, Codex) single-turn programmable
/// orchestration (loops, conditionals, local AX filtering, persistent JS state) inside the
/// same zero-dependency Swift binary, with every safety gate enforced on every bridge call.
public final class ScriptEngine {
    public typealias ToolInvoker = (String, [String: Any]) -> (payload: [String: Any], isError: Bool)

    private static let maxCodeBytes = 32_768
    private static let maxInspectedItems = 50
    private static let maxInspectedItemBytes = 32_768
    private static let fatalCodes: Set<String> = [
        CUErrorCode.deniedApp.rawValue,
        CUErrorCode.userTookOver.rawValue,
        CUErrorCode.sessionReleased.rawValue,
        CUErrorCode.focusEscapedToDeniedApp.rawValue,
        CUErrorCode.secretFieldBlocked.rawValue,
        CUErrorCode.needsHuman.rawValue,
        CUErrorCode.confirmRequired.rawValue
    ]

    public static let defaultMaxLeakedWorkers = 4

    private let lock = NSLock()
    private let execLock = NSLock()
    private let maxLeakedWorkers: Int
    private var activeTimedOutWorkers: Int = 0
    private var context: JSContext?
    private var needsReset = false
    private let watchdog: EventTapWatchdog
    private let invoker: ToolInvoker

    private final class WorkerBox {
        private let stateLock = NSLock()
        var timedOut = false

        func markTimedOut() -> Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            if timedOut { return false }
            timedOut = true
            return true
        }

        func isTimedOut() -> Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            return timedOut
        }
    }

    public var leakedWorkerCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeTimedOutWorkers
    }

    private final class RunState {
        private let stateLock = NSLock()
        let deadline: Date
        let maxCalls: Int
        private var callsExecuted = 0
        private var inspected: [Any] = []
        private var toolTrace: [[String: Any]] = []
        private var fatalError: CUError?
        private var cancelled = false

        init(deadline: Date, maxCalls: Int) {
            self.deadline = deadline
            self.maxCalls = maxCalls
        }

        func isCancelled() -> Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            return cancelled
        }

        func setCancelled() {
            stateLock.lock()
            cancelled = true
            stateLock.unlock()
        }

        func getFatalError() -> CUError? {
            stateLock.lock()
            defer { stateLock.unlock() }
            return fatalError
        }

        func setFatalErrorIfNil(_ err: CUError) {
            stateLock.lock()
            if fatalError == nil {
                fatalError = err
            }
            stateLock.unlock()
        }

        func tryReserveCall() -> Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            if cancelled || fatalError != nil || callsExecuted >= maxCalls {
                return false
            }
            callsExecuted += 1
            return true
        }

        func canAppendInspected(limit: Int) -> Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            return !cancelled && fatalError == nil && inspected.count < limit
        }

        func appendInspected(_ val: Any, limit: Int) {
            stateLock.lock()
            if !cancelled && fatalError == nil && inspected.count < limit {
                inspected.append(val)
            }
            stateLock.unlock()
        }

        func appendTrace(_ entry: [String: Any]) {
            stateLock.lock()
            if !cancelled {
                toolTrace.append(entry)
            }
            stateLock.unlock()
        }

        func snapshot() -> (calls: Int, inspected: [Any], trace: [[String: Any]], fatal: CUError?) {
            stateLock.lock()
            defer { stateLock.unlock() }
            return (callsExecuted, inspected, toolTrace, fatalError)
        }
    }

    private var activeRun: RunState?

    public init(
        watchdog: EventTapWatchdog,
        invoker: @escaping ToolInvoker,
        maxLeakedWorkers: Int = ScriptEngine.defaultMaxLeakedWorkers
    ) {
        self.watchdog = watchdog
        self.invoker = invoker
        self.maxLeakedWorkers = max(1, maxLeakedWorkers)
    }

    public func reset() {
        lock.lock()
        activeRun?.setCancelled()
        context = nil
        needsReset = false
        lock.unlock()
    }

    public func requestCancel() {
        lock.lock()
        activeRun?.setCancelled()
        lock.unlock()
    }

    private func ensureContextLocked() -> JSContext {
        if let existing = context, !needsReset {
            return existing
        }
        needsReset = false
        let vm = JSVirtualMachine()!
        let ctx = JSContext(virtualMachine: vm)!
        ctx.name = "agy-cu-script"

        // Register native inspect(val)
        let inspectBlock: @convention(block) (JSValue) -> Void = { [weak self] val in
            guard let self else { return }
            self.lock.lock()
            let run = self.activeRun
            self.lock.unlock()
            guard let run, run.canAppendInspected(limit: ScriptEngine.maxInspectedItems) else { return }
            let obj = val.toObject() ?? NSNull()
            if JSONSerialization.isValidJSONObject(["v": obj]),
               let data = try? JSONSerialization.data(withJSONObject: ["v": obj]),
               data.count <= ScriptEngine.maxInspectedItemBytes {
                run.appendInspected(obj, limit: ScriptEngine.maxInspectedItems)
            } else {
                let s = String(val.toString()?.prefix(4096) ?? "undefined")
                run.appendInspected(s, limit: ScriptEngine.maxInspectedItems)
            }
        }
        ctx.setObject(inspectBlock, forKeyedSubscript: "inspect" as NSString)

        // Register watchdog-aware sleep(ms) in 20ms slices
        let sleepBlock: @convention(block) (Double) -> Void = { [weak self] msRaw in
            guard let self else { return }
            let clamped = max(0, min(10_000, Int(msRaw.rounded())))
            let end = Date().addingTimeInterval(Double(clamped) / 1000.0)
            while Date() < end {
                self.lock.lock()
                let run = self.activeRun
                self.lock.unlock()
                if let run, let priorFatal = run.getFatalError() {
                    if let cur = JSContext.current() {
                        cur.exception = JSValue(newErrorFromMessage: "\(priorFatal.code.rawValue): \(priorFatal.message)", in: cur)
                    }
                    return
                }
                if let run, (run.isCancelled() || Date() >= run.deadline) {
                    if let cur = JSContext.current() {
                        cur.exception = JSValue(newErrorFromMessage: "SCRIPT_TIMEOUT: exceeded timeout during sleep", in: cur)
                    }
                    return
                }
                do {
                    try self.watchdog.checkForUserTakeover()
                } catch let err as CUError {
                    if let run { run.setFatalErrorIfNil(err) }
                    if let cur = JSContext.current() {
                        cur.exception = JSValue(newErrorFromMessage: "\(err.code.rawValue): \(err.message)", in: cur)
                    }
                    return
                } catch {}
                usleep(20_000)
            }
        }
        ctx.setObject(sleepBlock, forKeyedSubscript: "sleep" as NSString)

        // Single safe Swift bridge called by cu.* helpers
        let callBlock: @convention(block) (String, String) -> String = { [weak self] toolName, argsJSON in
            guard let self else {
                return "{\"ok\":false,\"error_code\":\"ACTION_FAILED\",\"message\":\"ScriptEngine released\"}"
            }
            self.lock.lock()
            let run = self.activeRun
            self.lock.unlock()
            guard let run, !run.isCancelled() else {
                if let cur = JSContext.current() {
                    cur.exception = JSValue(newErrorFromMessage: "SCRIPT_TIMEOUT: script cancelled", in: cur)
                }
                return "{}"
            }
            if let priorFatal = run.getFatalError() {
                if let cur = JSContext.current() {
                    cur.exception = JSValue(newErrorFromMessage: "\(priorFatal.code.rawValue): \(priorFatal.message)", in: cur)
                }
                return "{}"
            }
            if toolName == "cu_script" {
                let err = CUError(.invalidParams, "Recursive cu_script calls are blocked.")
                run.setFatalErrorIfNil(err)
                if let cur = JSContext.current() {
                    cur.exception = JSValue(newErrorFromMessage: "\(err.code.rawValue): \(err.message)", in: cur)
                }
                return "{}"
            }
            if Date() >= run.deadline {
                if let cur = JSContext.current() {
                    cur.exception = JSValue(newErrorFromMessage: "SCRIPT_TIMEOUT: script deadline exceeded", in: cur)
                }
                return "{}"
            }
            do {
                try self.watchdog.checkForUserTakeover()
            } catch let err as CUError {
                run.setFatalErrorIfNil(err)
                if let cur = JSContext.current() {
                    cur.exception = JSValue(newErrorFromMessage: "\(err.code.rawValue): \(err.message)", in: cur)
                }
                return "{}"
            } catch {}

            let parsedArgs: [String: Any]
            if argsJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || argsJSON == "undefined" || argsJSON == "null" {
                parsedArgs = [:]
            } else if let data = argsJSON.data(using: .utf8),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                parsedArgs = obj
            } else {
                let err = CUError(.invalidParams, "cu.\(toolName) arguments must serialize to a JSON object.")
                return err.toJSONString()
            }

            guard run.tryReserveCall() else {
                if let priorFatal = run.getFatalError() {
                    if let cur = JSContext.current() {
                        cur.exception = JSValue(newErrorFromMessage: "\(priorFatal.code.rawValue): \(priorFatal.message)", in: cur)
                    }
                    return "{}"
                }
                if run.isCancelled() {
                    if let cur = JSContext.current() {
                        cur.exception = JSValue(newErrorFromMessage: "SCRIPT_TIMEOUT: script cancelled", in: cur)
                    }
                    return "{}"
                }
                let err = CUError(.scriptTimeout, "cu_script exceeded max_calls (\(run.maxCalls)).")
                run.setFatalErrorIfNil(err)
                if let cur = JSContext.current() {
                    cur.exception = JSValue(newErrorFromMessage: "\(err.code.rawValue): \(err.message)", in: cur)
                }
                return "{}"
            }

            let t0 = ContinuousClock.now
            let result = self.invoker(toolName, parsedArgs)
            let dur = t0.duration(to: ContinuousClock.now)
            let ms = Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15

            if run.isCancelled() {
                if let cur = JSContext.current() {
                    cur.exception = JSValue(newErrorFromMessage: "SCRIPT_TIMEOUT: script cancelled", in: cur)
                }
                return "{}"
            }

            var trace: [String: Any] = [
                "tool": toolName,
                "ok": !result.isError,
                "ms": ((ms * 10.0).rounded() / 10.0)
            ]
            if let ec = result.payload["error_code"] as? String {
                trace["error_code"] = ec
            }
            run.appendTrace(trace)

            if result.isError, let ec = result.payload["error_code"] as? String,
               ScriptEngine.fatalCodes.contains(ec) {
                let msg = (result.payload["message"] as? String) ?? ec
                let code = CUErrorCode(rawValue: ec) ?? .actionFailed
                let err = CUError(code, msg, details: (result.payload["details"] as? [String: Any]) ?? [:])
                run.setFatalErrorIfNil(err)
                if let cur = JSContext.current() {
                    cur.exception = JSValue(newErrorFromMessage: "\(ec): \(msg)", in: cur)
                }
                return JSONCodec.stringify(result.payload)
            }
            return JSONCodec.stringify(result.payload)
        }
        ctx.setObject(callBlock, forKeyedSubscript: "__agyCall" as NSString)

        let bootstrapJS = """
        (function() {
          function call(name, args) {
            var raw = __agyCall(name, JSON.stringify(args === undefined || args === null ? {} : args));
            return JSON.parse(raw);
          }
          globalThis.cu = Object.freeze({
            call: function(name, args) { return call(String(name), args || {}); },
            status: function() { return call("cu_status", {}); },
            apps: function(a) { return call("cu_apps", a || { action: "list" }); },
            scope: function(a) { return call("cu_scope", typeof a === "number" ? { window_id: a } : (a || {})); },
            observe: function(a) { return call("cu_observe", a || { mode: "ax" }); },
            click: function(a) { return call("cu_click", typeof a === "string" ? { ref: a } : (a || {})); },
            act: function(ref, action) { return call("cu_click", { ref: String(ref), ax_action: String(action) }); },
            type: function(a, ref) { return call("cu_type", typeof a === "string" ? (ref ? { text: a, ref: String(ref) } : { text: a }) : (a || {})); },
            key: function(a, repeat) { return call("cu_key", typeof a === "string" ? (repeat ? { combo: a, repeat: repeat } : { combo: a }) : (a || {})); },
            scroll: function(a) { return call("cu_scroll", a || {}); },
            drag: function(a) { return call("cu_drag", a || {}); },
            wait: function(a) { return call("cu_wait", a || {}); },
            run: function(a) { return call("cu_run", a || {}); },
            chrome: function(a) { return call("cu_chrome", a || { action: "tabs" }); },
            filePick: function(a) { return call("cu_file_pick", a || {}); },
            system: function(a) { return call("cu_system", typeof a === "string" ? { action: a } : (a || {})); },
            release: function(a) { return call("cu_release", a || {}); }
          });
        })();
        """
        ctx.evaluateScript(bootstrapJS)
        context = ctx
        return ctx
    }

    public func execute(
        code: String,
        timeoutMs: Int = 15_000,
        maxCalls: Int = 64,
        resetBefore: Bool = false
    ) throws -> [String: Any] {
        guard code.utf8.count <= ScriptEngine.maxCodeBytes else {
            throw CUError(.invalidParams, "cu_script code exceeds max size (\(ScriptEngine.maxCodeBytes) bytes).")
        }
        execLock.lock()
        defer { execLock.unlock() }
        let clampedTimeout = max(100, min(60_000, timeoutMs))
        let clampedCalls = max(1, min(200, maxCalls))

        lock.lock()
        if activeTimedOutWorkers >= maxLeakedWorkers {
            let count = activeTimedOutWorkers
            lock.unlock()
            throw CUError(
                .scriptTimeout,
                "cu_script blocked: \(count) prior timed-out JS worker thread(s) are still running. Wait for them to exit or restart the MCP process.",
                details: ["leaked_worker_count": count, "max_leaked_workers": maxLeakedWorkers]
            )
        }
        if resetBefore {
            context = nil
            needsReset = false
        }
        let ctx = ensureContextLocked()
        let run = RunState(
            deadline: Date().addingTimeInterval(Double(clampedTimeout) / 1000.0),
            maxCalls: clampedCalls
        )
        activeRun = run
        lock.unlock()

        defer {
            lock.lock()
            if activeRun === run { activeRun = nil }
            lock.unlock()
        }

        let t0 = ContinuousClock.now
        let sem = DispatchSemaphore(value: 0)
        let workerBox = WorkerBox()
        var capturedValue: Any = NSNull()
        var capturedException: String?
        let wrapped = "(function() {\n\(code)\n})()"

        let worker = Thread { [weak self] in
            ctx.exception = nil
            let res = ctx.evaluateScript(wrapped)
            if workerBox.isTimedOut() {
                if let self {
                    self.lock.lock()
                    self.activeTimedOutWorkers = max(0, self.activeTimedOutWorkers - 1)
                    self.lock.unlock()
                }
                return
            }
            if let exc = ctx.exception {
                capturedException = exc.toString() ?? "JavaScript execution error"
                ctx.exception = nil
            } else if let res, !res.isUndefined, !res.isNull {
                let obj = res.toObject() ?? NSNull()
                if JSONSerialization.isValidJSONObject(["v": obj]) {
                    capturedValue = obj
                } else {
                    capturedValue = res.toString() ?? ""
                }
            }
            sem.signal()
        }
        worker.name = "com.8020lab.agy-cu.jsc-worker"
        worker.start()

        let waitResult = sem.wait(timeout: .now() + .milliseconds(clampedTimeout))
        let dur = t0.duration(to: ContinuousClock.now)
        let wallMs = ((Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15) * 10.0).rounded() / 10.0

        if waitResult == .timedOut {
            run.setCancelled()
            lock.lock()
            if workerBox.markTimedOut() {
                activeTimedOutWorkers += 1
            }
            needsReset = true
            context = nil
            let leakedCount = activeTimedOutWorkers
            lock.unlock()
            let snap = run.snapshot()
            throw CUError(
                .scriptTimeout,
                "cu_script timed out after \(clampedTimeout) ms. Context reset on next call.",
                details: [
                    "calls_executed": snap.calls,
                    "tool_trace": snap.trace,
                    "wall_ms": wallMs,
                    "leaked_worker_count": leakedCount
                ]
            )
        }

        let snap = run.snapshot()
        if let fatal = snap.fatal {
            var details = fatal.details
            details["calls_executed"] = snap.calls
            details["tool_trace"] = snap.trace
            details["inspected"] = snap.inspected
            details["wall_ms"] = wallMs
            throw CUError(fatal.code, fatal.message, details: details)
        }

        if let excMsg = capturedException {
            let code: CUErrorCode = excMsg.contains("SCRIPT_TIMEOUT") ? .scriptTimeout : .scriptError
            throw CUError(
                code,
                excMsg,
                details: [
                    "calls_executed": snap.calls,
                    "tool_trace": snap.trace,
                    "inspected": snap.inspected,
                    "wall_ms": wallMs
                ]
            )
        }

        return [
            "ok": true,
            "result": capturedValue,
            "inspected": snap.inspected,
            "calls_executed": snap.calls,
            "tool_trace": snap.trace,
            "wall_ms": wallMs
        ]
    }
}
