import AgyCUCore
import Darwin
import Foundation

private final class StdoutWriter: @unchecked Sendable {
    private let lock = NSLock()

    func writeLine(_ line: String) {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        lock.lock()
        FileHandle.standardOutput.write(data)
        fflush(stdout)
        lock.unlock()
    }
}

private func writeStderr(_ message: String) {
    if let data = (message + "\n").data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

private func flagValue(_ args: [String], name: String) -> String? {
    guard let idx = args.firstIndex(of: name), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

@main
struct AgyCUEntrypoint {
    static func main() {
        let args = CommandLine.arguments
        signal(SIGPIPE, SIG_IGN)

        // Clean main-thread OSAKit worker mode (zero AppKit/HIToolbox initialized).
        if args.contains("--osa-worker") {
            OSAScriptCache.runWorkerLoop()
            exit(0)
        }

        Task {
            await runAsyncMain(args: args)
        }
        dispatchMain()
    }

    static func runAsyncMain(args: [String]) async {
        let stdoutWriter = StdoutWriter()

        let profile: MCPToolProfile = {
            if let raw = flagValue(args, name: "--profile")?.lowercased(),
               let parsed = MCPToolProfile(rawValue: raw) {
                return parsed
            }
            return MCPToolProfile.fromEnvironment()
        }()
        let socketPath = flagValue(args, name: "--socket") ?? DaemonServer.defaultSocketPath

        // Thin relay mode connecting to an existing resident daemon (with optional --autostart).
        let autoStart = args.contains("--autostart") || (ProcessInfo.processInfo.environment["AGY_CU_DAEMON"]?.lowercased() == "auto")
        if args.contains("--connect") || (ProcessInfo.processInfo.environment["AGY_CU_DAEMON"]?.lowercased() == "auto" && !args.contains("--daemon") && !args.contains("--cli")) {
            do {
                try DaemonClient.relayStdio(socketPath: socketPath, autostart: autoStart, profile: profile)
                exit(0)
            } catch {
                writeStderr("agy-cu --connect failed: \(error.localizedDescription)")
                exit(1)
            }
        }

        // Resident Unix-socket daemon mode sharing warm runtimes across clients.
        if args.contains("--daemon") {
            let runtime = SharedRuntime()
            let daemon = DaemonServer(socketPath: socketPath, profile: profile, runtime: runtime, startEventTapPerSession: true)
            do {
                try daemon.start()
            } catch {
                writeStderr("agy-cu --daemon failed: \(error.localizedDescription)")
                exit(1)
            }

            var nodeHub: RemoteNodeHub?
            if let portRaw = flagValue(args, name: "--node-port") {
                guard let portNum = UInt16(portRaw), portNum > 0 else {
                    writeStderr("agy-cu --node-port requires a valid TCP port (1-65535).")
                    daemon.stop()
                    exit(2)
                }
                guard let token = ProcessInfo.processInfo.environment["AGY_CU_NODE_TOKEN"],
                      !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    writeStderr("agy-cu --node-port requires non-empty AGY_CU_NODE_TOKEN.")
                    daemon.stop()
                    exit(1)
                }
                do {
                    let hub = try RemoteNodeHub(port: portNum, authToken: token)
                    try hub.start()
                    nodeHub = hub
                    writeStderr("agy-cu remote node hub listening on 127.0.0.1:\(hub.boundPort)")
                } catch {
                    writeStderr("agy-cu --node-port failed: \(error.localizedDescription)")
                    daemon.stop()
                    exit(1)
                }
            }

            signal(SIGTERM, SIG_IGN)
            signal(SIGINT, SIG_IGN)
            signal(SIGHUP, SIG_IGN)
            let stopHandler: () -> Void = {
                nodeHub?.stop()
                daemon.stop()
                runtime.shutdown()
                _exit(0)
            }
            let s1 = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .utility))
            s1.setEventHandler(handler: stopHandler); s1.resume()
            let s2 = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .utility))
            s2.setEventHandler(handler: stopHandler); s2.resume()
            let s3 = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .global(qos: .utility))
            s3.setEventHandler(handler: stopHandler); s3.resume()

            writeStderr("agy-cu v\(MCPServer.serverVersion) daemon listening on \(socketPath) (profile=\(profile.rawValue))")
            daemon.runUntilStopped()
            nodeHub?.stop()
            runtime.shutdown()
            exit(0)
        }

        let isCLI = args.count >= 2 && args[1] == "--cli"
        let session = CUSession(startEventTap: !isCLI)
        defer { session.shutdownCleanup(closeEphemeralTabs: false) }

        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        signal(SIGHUP, SIG_IGN)
        let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .utility))
        sigTermSrc.setEventHandler {
            session.shutdownCleanup(closeEphemeralTabs: true)
            _exit(0)
        }
        sigTermSrc.resume()
        let sigIntSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .utility))
        sigIntSrc.setEventHandler {
            session.shutdownCleanup(closeEphemeralTabs: true)
            _exit(0)
        }
        sigIntSrc.resume()
        let sigHupSrc = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .global(qos: .utility))
        sigHupSrc.setEventHandler {
            session.shutdownCleanup(closeEphemeralTabs: true)
            _exit(0)
        }
        sigHupSrc.resume()

        if isCLI {
            let sub = args.count >= 3 ? args[2] : "status"
            switch sub {
            case "status":
                let res = await session.callTool(name: "cu_status", args: [:])
                stdoutWriter.writeLine(JSONCodec.stringify(res.payload, pretty: true))
                exit(res.isError ? 1 : 0)
            case "apps":
                let res = await session.callTool(name: "cu_apps", args: ["action": "list"])
                stdoutWriter.writeLine(JSONCodec.stringify(res.payload, pretty: true))
                exit(res.isError ? 1 : 0)
            case "reap":
                let dryRun = args.contains("--dry-run")
                let report = SessionJournal.reapOrphanedSessions(dryRun: dryRun)
                stdoutWriter.writeLine(JSONCodec.stringify(report.toDict(), pretty: true))
                exit(0)
            case "replay":
                guard args.count >= 4 else {
                    writeStderr("Usage: agy-cu --cli replay <path-to-journal.jsonl>")
                    exit(2)
                }
                let fold = SessionJournal.foldJournal(atPath: args[3])
                stdoutWriter.writeLine(JSONCodec.stringify(fold.toDict(), pretty: true))
                exit(0)
            case "export-fault":
                guard args.count >= 4 else {
                    writeStderr("Usage: agy-cu --cli export-fault <path-to-journal.jsonl>")
                    exit(2)
                }
                let skeleton = SessionJournal.exportFaultSkeleton(atPath: args[3])
                stdoutWriter.writeLine(JSONCodec.stringify(skeleton, pretty: true))
                exit(0)
            case "recipes":
                let list = RecipeStore().list().map { $0.toSummaryDict() }
                stdoutWriter.writeLine(JSONCodec.stringify(["ok": true, "count": list.count, "recipes": list], pretty: true))
                exit(0)
            case "approvals":
                let pending = ExactApprovalStore().listPending().map { $0.toDict() }
                stdoutWriter.writeLine(JSONCodec.stringify(["ok": true, "count": pending.count, "approvals": pending], pretty: true))
                exit(0)
            case "approve":
                guard args.count >= 4 else {
                    writeStderr("Usage: agy-cu --cli approve <approval_id>")
                    exit(2)
                }
                do {
                    let rec = try ExactApprovalStore().approve(id: args[3])
                    stdoutWriter.writeLine(JSONCodec.stringify(["ok": true, "approved": rec.toDict()], pretty: true))
                    exit(0)
                } catch let err as CUError {
                    stdoutWriter.writeLine(JSONCodec.stringify(err.toDictionary(), pretty: true))
                    exit(1)
                } catch {
                    stdoutWriter.writeLine(JSONCodec.stringify(["ok": false, "error_code": "APPROVAL_INVALID", "message": error.localizedDescription], pretty: true))
                    exit(1)
                }
            default:
                writeStderr("Usage: agy-cu [--profile full|minimal] [--daemon [--node-port <p>]|--connect [--autostart]] [--socket <path>] [--cli status|apps|reap|replay|export-fault|recipes|approvals|approve <id>]")
                exit(2)
            }
        }

        // Concurrent stdio JSON-RPC dispatch: independent read-only calls and
        // notifications/cancelled execute immediately without head-of-line blocking.
        let server = MCPServer(session: session, profile: profile)
        final class InFlightTaskRegistry: @unchecked Sendable {
            private let lock = NSLock()
            private var tasks: [UInt64: Task<Void, Never>] = [:]
            private var nextId: UInt64 = 0

            func nextKey() -> UInt64 {
                lock.withLock {
                    nextId &+= 1
                    return nextId
                }
            }

            func insert(_ tid: UInt64, task: Task<Void, Never>) {
                lock.withLock { tasks[tid] = task }
            }

            func remove(_ tid: UInt64) {
                lock.withLock { _ = tasks.removeValue(forKey: tid) }
            }

            func snapshot() -> [Task<Void, Never>] {
                lock.withLock { Array(tasks.values) }
            }
        }
        let registry = InFlightTaskRegistry()

        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            // Handle notifications/cancelled inline before dispatching anything else.
            if trimmed.contains("notifications/cancelled"),
               let data = trimmed.data(using: .utf8),
               let obj = JSONCodec.parseObject(data),
               (obj["method"] as? String) == "notifications/cancelled" {
                _ = await server.handleJSONLine(trimmed)
                continue
            }

            let tid = registry.nextKey()
            let task = Task.detached(priority: .userInitiated) {
                defer { registry.remove(tid) }
                if let response = await server.handleJSONLine(trimmed) {
                    stdoutWriter.writeLine(response)
                }
            }
            registry.insert(tid, task: task)
        }
        for task in registry.snapshot() {
            await task.value
        }
        session.shutdownCleanup(closeEphemeralTabs: true)
        exit(0)
    }
}
