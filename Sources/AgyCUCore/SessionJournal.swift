import Darwin
import Foundation

/// Durable append-only JSONL session journal enabling sub-5 ms crash recovery,
/// orphaned ephemeral Chrome tab sweeping after `SIGKILL`, and `--cli replay`.
public final class SessionJournal: @unchecked Sendable {
    public struct FoldedTab: Sendable {
        public let tabId: Int
        public var chromeWindowId: Int?
        public var initialURL: String
        public var lastAgentURL: String
        public var ephemeral: Bool
        public var openedInForeground: Bool
        public var pinnedReason: String?
    }

    public struct FoldedApp: Sendable {
        public let pid: pid_t
        public let bundleId: String
        public let ephemeral: Bool
        public var pinnedReason: String?
    }

    public struct FoldResult: @unchecked Sendable {
        public let path: String
        public let pid: pid_t
        public let sessionId: String
        public let eventCount: Int
        public let hasSessionEnd: Bool
        public let unpinnedEphemeralTabs: [FoldedTab]
        public let pinnedTabsCount: Int
        public let unpinnedEphemeralApps: [FoldedApp]
        public let errorCount: Int
        public let toolCalls: Int
        public let totalTimingMs: Double
        public let inFlightIntents: [[String: Any]]
        public let failedSteps: [[String: Any]]

        public func toDict() -> [String: Any] {
            [
                "path": path,
                "pid": Int(pid),
                "session_id": sessionId,
                "event_count": eventCount,
                "has_session_end": hasSessionEnd,
                "unpinned_ephemeral_tabs": unpinnedEphemeralTabs.map { t in
                    [
                        "tab_id": t.tabId,
                        "initial_url": t.initialURL,
                        "last_agent_url": t.lastAgentURL,
                        "opened_in_foreground": t.openedInForeground
                    ] as [String: Any]
                },
                "pinned_tabs_count": pinnedTabsCount,
                "unpinned_ephemeral_apps": unpinnedEphemeralApps.map { a in
                    ["pid": Int(a.pid), "bundle_id": a.bundleId] as [String: Any]
                },
                "in_flight_intents": inFlightIntents,
                "failed_steps": failedSteps,
                "error_count": errorCount,
                "tool_calls": toolCalls,
                "total_timing_ms": (totalTimingMs * 100).rounded() / 100
            ]
        }
    }

    public struct ReapReport: Sendable {
        public let scannedJournals: Int
        public let liveSkipped: Int
        public let cleanSkipped: Int
        public let orphanedFound: Int
        public let tabsClosed: Int
        public let tabsAlreadyClosed: Int
        public let tabsSkipped: Int
        public let elapsedMs: Double
        public let dryRun: Bool

        public func toDict() -> [String: Any] {
            [
                "ok": true,
                "dry_run": dryRun,
                "scanned_journals": scannedJournals,
                "live_skipped": liveSkipped,
                "clean_skipped": cleanSkipped,
                "orphaned_found": orphanedFound,
                "tabs_closed": tabsClosed,
                "tabs_already_closed": tabsAlreadyClosed,
                "tabs_skipped": tabsSkipped,
                "elapsed_ms": (elapsedMs * 1000).rounded() / 1000
            ]
        }
    }

    public static var defaultDir: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".cache/agy-cu/journal")
    }

    public let journalDir: String
    public let sessionId: String
    public let pid: pid_t
    public let path: String

    private let lock = NSLock()
    private var seq: UInt64 = 0
    private let isoFormatter: ISO8601DateFormatter

    public init(
        journalDir: String = SessionJournal.defaultDir,
        pid: pid_t = getpid(),
        sessionId: String = String(UUID().uuidString.prefix(8)).lowercased(),
        writeStartEvent: Bool = true
    ) {
        self.journalDir = journalDir
        self.pid = pid
        self.sessionId = sessionId
        self.path = (journalDir as NSString).appendingPathComponent("\(pid)-\(sessionId).jsonl")
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoFormatter = fmt
        if writeStartEvent {
            append(type: "session_start", data: ["pid": Int(pid), "session_id": sessionId])
        }
    }

    @discardableResult
    public func append(type: String, parentSeq: UInt64? = nil, data: [String: Any] = [:]) -> UInt64 {
        lock.lock()
        let parent = parentSeq ?? seq
        seq &+= 1
        let curSeq = seq
        var entry: [String: Any] = [
            "seq": curSeq,
            "parent_seq": parent,
            "ts": isoFormatter.string(from: Date()),
            "type": type,
            "pid": Int(pid),
            "session_id": sessionId
        ]
        for (k, v) in data {
            entry[k] = v
        }
        let line = JSONCodec.stringify(entry) + "\n"
        guard let bytes = line.data(using: .utf8) else {
            lock.unlock()
            return curSeq
        }

        ensureDir(journalDir)
        let fd = Darwin.open(path, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        if fd >= 0 {
            bytes.withUnsafeBytes { buf in
                var written = 0
                while written < buf.count {
                    let n = Darwin.write(fd, buf.baseAddress!.advanced(by: written), buf.count - written)
                    if n <= 0 { break }
                    written += n
                }
            }
            _ = Darwin.close(fd)
        }
        lock.unlock()
        return curSeq
    }

    public func recordTabOpened(_ tab: OwnedChromeTab) {
        var data = tab.toDict()
        data["tab_id"] = tab.tabId
        append(type: "tab_opened", data: data)
    }

    public func recordTabUpdated(tabId: Int, url: String) {
        append(type: "tab_updated", data: ["tab_id": tabId, "last_agent_url": url])
    }

    public func recordTabPinned(tabId: Int, reason: String) {
        append(type: "tab_pinned", data: ["tab_id": tabId, "reason": reason])
    }

    public func recordTabClosed(tabId: Int) {
        append(type: "tab_closed", data: ["tab_id": tabId])
    }

    public func recordAppOpened(pid: pid_t, bundleId: String, ephemeral: Bool) {
        append(type: "app_opened", data: ["app_pid": Int(pid), "bundle_id": bundleId, "ephemeral": ephemeral])
    }

    public func recordAppClosed(pid: pid_t) {
        append(type: "app_closed", data: ["app_pid": Int(pid)])
    }

    public func recordToolCall(tool: String, ok: Bool, timingMs: Double, errorCode: String? = nil) {
        var d: [String: Any] = ["tool": tool, "ok": ok, "timing_ms": (timingMs * 100).rounded() / 100]
        if let ec = errorCode { d["error_code"] = ec }
        append(type: "tool_call", data: d)
    }

    /// Write-ahead intent log recorded BEFORE a side-effecting tool executes (Narsil WAL pattern).
    @discardableResult
    public func recordStepIntent(tool: String, target: String) -> UInt64 {
        append(type: "step_intent", data: ["tool": tool, "target": target])
    }

    public func recordStepCommitted(intentSeq: UInt64, tool: String, timingMs: Double) {
        append(type: "step_committed", parentSeq: intentSeq, data: [
            "intent_seq": intentSeq,
            "tool": tool,
            "timing_ms": (timingMs * 100).rounded() / 100
        ])
    }

    public func recordStepFailed(intentSeq: UInt64, tool: String, errorCode: String, timingMs: Double) {
        append(type: "step_failed", parentSeq: intentSeq, data: [
            "intent_seq": intentSeq,
            "tool": tool,
            "error_code": errorCode,
            "timing_ms": (timingMs * 100).rounded() / 100
        ])
    }

    public func recordSessionEnd(reason: String = "clean") {
        append(type: "session_end", data: ["reason": reason])
    }

    /// Fold an append-only journal JSONL into exact crash-recovery state.
    public static func foldJournal(atPath path: String) -> FoldResult {
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else {
            return FoldResult(
                path: path, pid: 0, sessionId: "", eventCount: 0, hasSessionEnd: false,
                unpinnedEphemeralTabs: [], pinnedTabsCount: 0, unpinnedEphemeralApps: [],
                errorCount: 0, toolCalls: 0, totalTimingMs: 0,
                inFlightIntents: [], failedSteps: []
            )
        }
        var pid: pid_t = 0
        var sessionId = ""
        var eventCount = 0
        var hasSessionEnd = false
        var tabs: [Int: FoldedTab] = [:]
        var apps: [pid_t: FoldedApp] = [:]
        var pinAllReason: String?
        var errorCount = 0
        var toolCalls = 0
        var totalTimingMs = 0.0
        var openIntents: [UInt64: [String: Any]] = [:]
        var failedSteps: [[String: Any]] = []

        // Fallback PID extraction from filename `<pid>-<session>.jsonl`
        let base = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        if let dash = base.firstIndex(of: "-"), let parsedPid = Int32(base[..<dash]) {
            pid = parsedPid
            sessionId = String(base[base.index(after: dash)...])
        }

        for line in content.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = line.data(using: .utf8),
                  let obj = JSONCodec.parseObject(data),
                  let type = obj["type"] as? String else {
                continue
            }
            eventCount += 1
            if pid == 0, let p = obj["pid"] as? Int { pid = pid_t(p) }
            if sessionId.isEmpty, let sid = obj["session_id"] as? String { sessionId = sid }

            switch type {
            case "tab_opened":
                if let tid = obj["tab_id"] as? Int {
                    tabs[tid] = FoldedTab(
                        tabId: tid,
                        chromeWindowId: obj["chrome_window_id"] as? Int,
                        initialURL: obj["initial_url"] as? String ?? "",
                        lastAgentURL: obj["last_agent_url"] as? String ?? (obj["initial_url"] as? String ?? ""),
                        ephemeral: obj["ephemeral"] as? Bool ?? true,
                        openedInForeground: obj["opened_in_foreground"] as? Bool ?? false,
                        pinnedReason: obj["pinned_reason"] as? String ?? pinAllReason
                    )
                }
            case "tab_updated":
                if let tid = obj["tab_id"] as? Int, let url = obj["last_agent_url"] as? String {
                    tabs[tid]?.lastAgentURL = url
                }
            case "tab_pinned":
                if let tid = obj["tab_id"] as? Int {
                    tabs[tid]?.pinnedReason = obj["reason"] as? String ?? "pinned"
                } else {
                    let r = obj["reason"] as? String ?? "pinned"
                    pinAllReason = r
                    for k in tabs.keys where tabs[k]?.pinnedReason == nil {
                        tabs[k]?.pinnedReason = r
                    }
                }
            case "tab_closed":
                if let tid = obj["tab_id"] as? Int {
                    tabs.removeValue(forKey: tid)
                }
            case "app_opened":
                if let apid = obj["app_pid"] as? Int {
                    apps[pid_t(apid)] = FoldedApp(
                        pid: pid_t(apid),
                        bundleId: obj["bundle_id"] as? String ?? "",
                        ephemeral: obj["ephemeral"] as? Bool ?? false,
                        pinnedReason: pinAllReason
                    )
                }
            case "app_closed":
                if let apid = obj["app_pid"] as? Int {
                    apps.removeValue(forKey: pid_t(apid))
                }
            case "step_intent":
                if let s = (obj["seq"] as? NSNumber)?.uint64Value {
                    openIntents[s] = [
                        "intent_seq": s,
                        "tool": obj["tool"] as? String ?? "",
                        "target": obj["target"] as? String ?? ""
                    ]
                }
            case "step_committed":
                if let iseq = (obj["intent_seq"] as? NSNumber)?.uint64Value {
                    openIntents.removeValue(forKey: iseq)
                }
                toolCalls += 1
                if let ms = obj["timing_ms"] as? Double { totalTimingMs += ms }
            case "step_failed":
                if let iseq = (obj["intent_seq"] as? NSNumber)?.uint64Value {
                    openIntents.removeValue(forKey: iseq)
                }
                toolCalls += 1
                errorCount += 1
                if let ms = obj["timing_ms"] as? Double { totalTimingMs += ms }
                failedSteps.append([
                    "tool": obj["tool"] as? String ?? "",
                    "error_code": obj["error_code"] as? String ?? "UNKNOWN",
                    "timing_ms": obj["timing_ms"] as? Double ?? 0
                ])
            case "tool_call":
                toolCalls += 1
                if (obj["ok"] as? Bool) == false { errorCount += 1 }
                if let ms = obj["timing_ms"] as? Double { totalTimingMs += ms }
            case "session_end":
                hasSessionEnd = true
            default:
                break
            }
        }

        let unpinnedTabs = tabs.values
            .filter { $0.ephemeral && $0.pinnedReason == nil }
            .sorted { $0.tabId < $1.tabId }
        let pinnedCount = tabs.values.filter { $0.pinnedReason != nil }.count
        let unpinnedApps = apps.values
            .filter { $0.ephemeral && $0.pinnedReason == nil }
            .sorted { $0.pid < $1.pid }
        let sortedIntents = openIntents.keys.sorted().compactMap { openIntents[$0] }

        return FoldResult(
            path: path,
            pid: pid,
            sessionId: sessionId,
            eventCount: eventCount,
            hasSessionEnd: hasSessionEnd,
            unpinnedEphemeralTabs: unpinnedTabs,
            pinnedTabsCount: pinnedCount,
            unpinnedEphemeralApps: unpinnedApps,
            errorCount: errorCount,
            toolCalls: toolCalls,
            totalTimingMs: totalTimingMs,
            inFlightIntents: sortedIntents,
            failedSteps: failedSteps
        )
    }

    /// Generate a deterministic held-out fault regression skeleton from a crashed or failing journal.
    public static func exportFaultSkeleton(atPath path: String) -> [String: Any] {
        let fold = foldJournal(atPath: path)
        return [
            "id": "FAULT-\(fold.sessionId.uppercased())",
            "source_journal": fold.path,
            "crashed_without_session_end": !fold.hasSessionEnd,
            "in_flight_intents": fold.inFlightIntents,
            "failed_steps": fold.failedSteps,
            "orphaned_tabs": fold.unpinnedEphemeralTabs.map { ["tab_id": $0.tabId, "url": $0.lastAgentURL] },
            "assertions": [
                "reap_recovers_orphaned_tabs": !fold.unpinnedEphemeralTabs.isEmpty,
                "in_flight_detected": !fold.inFlightIntents.isEmpty,
                "reproduced_error_count": fold.errorCount
            ]
        ]
    }

    public static func isProcessAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// Scan `journalDir` for dead-PID sessions missing `session_end`, safely sweep their unpinned
    /// ephemeral Chrome tabs (with `checkUserViewing: true`), and remove reaped journals.
    public static func reapOrphanedSessions(
        journalDir: String = SessionJournal.defaultDir,
        chromeBridge: ChromeBridge? = ChromeBridge(),
        dryRun: Bool = false
    ) -> ReapReport {
        let t0 = CFAbsoluteTimeGetCurrent()
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: journalDir) else {
            return ReapReport(
                scannedJournals: 0, liveSkipped: 0, cleanSkipped: 0, orphanedFound: 0,
                tabsClosed: 0, tabsAlreadyClosed: 0, tabsSkipped: 0,
                elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                dryRun: dryRun
            )
        }

        var scanned = 0
        var liveSkipped = 0
        var cleanSkipped = 0
        var orphaned = 0
        var tabsClosed = 0
        var tabsAlreadyClosed = 0
        var tabsSkipped = 0

        for name in entries where name.hasSuffix(".jsonl") {
            let fullPath = (journalDir as NSString).appendingPathComponent(name)
            scanned += 1
            let fold = foldJournal(atPath: fullPath)
            // Preserve unreadable or corrupted journals lacking a verifiable PID.
            if fold.pid <= 0 {
                continue
            }
            if isProcessAlive(fold.pid) {
                liveSkipped += 1
                continue
            }
            if fold.hasSessionEnd {
                cleanSkipped += 1
                if !dryRun {
                    try? fm.removeItem(atPath: fullPath)
                }
                continue
            }

            orphaned += 1
            var closeFailed = false
            if !dryRun && !fold.unpinnedEphemeralTabs.isEmpty, let bridge = chromeBridge {
                let batch = fold.unpinnedEphemeralTabs.map { t in
                    (
                        tabId: t.tabId,
                        expectedHost: ChromeBridge.expectedHostForClose(initialURL: t.initialURL, lastAgentURL: t.lastAgentURL),
                        checkUserViewing: true
                    )
                }
                do {
                    let results = try bridge.closeOwnedTabsBatch(batch, timeoutSec: 2.5)
                    for r in results {
                        if r.status == "CLOSED" { tabsClosed += 1 }
                        else if r.status == "ALREADY_CLOSED" { tabsAlreadyClosed += 1 }
                        else { tabsSkipped += 1 }
                    }
                } catch {
                    closeFailed = true
                    tabsSkipped += fold.unpinnedEphemeralTabs.count
                }
            } else {
                tabsSkipped += fold.unpinnedEphemeralTabs.count
            }

            if !dryRun && !closeFailed {
                try? fm.removeItem(atPath: fullPath)
            }
        }

        return ReapReport(
            scannedJournals: scanned,
            liveSkipped: liveSkipped,
            cleanSkipped: cleanSkipped,
            orphanedFound: orphaned,
            tabsClosed: tabsClosed,
            tabsAlreadyClosed: tabsAlreadyClosed,
            tabsSkipped: tabsSkipped,
            elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
            dryRun: dryRun
        )
    }

    private func ensureDir(_ dir: String) {
        var st = stat()
        if Darwin.lstat(dir, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
            return
        }
        try? FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = Darwin.chmod(dir, 0o700)
    }
}
