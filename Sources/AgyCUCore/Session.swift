import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

@_silgen_name("flock")
func posixFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Cross-process non-blocking file lock preventing multiple concurrent `agy-cu` instances
/// from stealing foreground window focus or wrestling over the physical mouse/keyboard.
public final class ForegroundLock {
    public static var defaultLockPath: String {
        let dir = (NSHomeDirectory() as NSString).appendingPathComponent(".cache/agy-cu")
        return (dir as NSString).appendingPathComponent("foreground.lock")
    }

    public let path: String
    private var fd: Int32 = -1
    private let threadLock = NSLock()

    public init(path: String = ForegroundLock.defaultLockPath) {
        self.path = path
    }

    deinit {
        release()
    }

    public var isHeld: Bool {
        threadLock.lock()
        defer { threadLock.unlock() }
        return fd >= 0
    }

    @discardableResult
    public func acquire() throws -> Bool {
        threadLock.lock()
        defer { threadLock.unlock() }
        if fd >= 0 {
            return true
        }
        let parentDir = (path as NSString).deletingLastPathComponent
        if !parentDir.isEmpty {
            var parentStat = stat()
            if Darwin.lstat(parentDir, &parentStat) == 0 && (parentStat.st_mode & S_IFMT) == S_IFLNK {
                throw CUError(.actionFailed, "Refusing symlinked lock directory '\(parentDir)'.")
            }
            try? FileManager.default.createDirectory(
                atPath: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = Darwin.chmod(parentDir, 0o700)
        }
        let openFd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard openFd >= 0 else {
            let err = errno
            throw CUError(.actionFailed, "Failed to open foreground lock '\(path)' (errno=\(err)).")
        }
        var st = stat()
        guard Darwin.fstat(openFd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.getuid() else {
            Darwin.close(openFd)
            throw CUError(.actionFailed, "Foreground lock '\(path)' failed regular-file/ownership verification.")
        }
        if posixFlock(openFd, LOCK_EX | LOCK_NB) != 0 {
            let lockErr = errno
            Darwin.close(openFd)
            if lockErr == EWOULDBLOCK || lockErr == EAGAIN {
                let ownerRaw = (try? String(contentsOfFile: path, encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let ownerDesc = ownerRaw.isEmpty ? "another agy-cu session" : "another agy-cu session (PID \(ownerRaw))"
                throw CUError(
                    .actionFailed,
                    "\(ownerDesc) currently holds foreground focus. Use cu_scope(..., background: true) or cu_chrome(...) to work without stealing the mouse/keyboard."
                )
            }
            throw CUError(.actionFailed, "Failed to acquire foreground lock '\(path)' (errno=\(lockErr)).")
        }

        _ = Darwin.ftruncate(openFd, 0)
        _ = Darwin.lseek(openFd, 0, SEEK_SET)
        let pidBytes = Array("\(getpid())\n".utf8)
        _ = pidBytes.withUnsafeBytes { buf in
            Darwin.write(openFd, buf.baseAddress, buf.count)
        }
        fd = openFd
        return true
    }

    public func release() {
        threadLock.lock()
        defer { threadLock.unlock() }
        guard fd >= 0 else { return }
        _ = posixFlock(fd, LOCK_UN)
        _ = Darwin.close(fd)
        fd = -1
    }
}

/// Async FIFO serialization gate allowing independent read-only MCP calls to execute
/// concurrently while strictly serializing window-mutating calls per session.
private actor AsyncSerialGate {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func release() {
        if waiters.isEmpty {
            locked = false
        } else {
            let next = waiters.removeFirst()
            next.resume()
        }
    }
}

/// Central stateful session controller orchestrating perception, actuation, policy,
/// event-driven AXObserver, listen-only CGEventTap watchdog, transactional `cu_run`, and plan cache.
public final class CUSession {
    public let policy: SecurityPolicy
    public let ax: AXEngine
    public let capture: CaptureEngine
    public let input: InputEngine
    public let audit: AuditLogger
    public let eventObserver: EventObserver
    public let planCache: PlanCache
    public let stuckDetector: StuckDetector
    public let journal: SessionJournal
    public let recipeStore: RecipeStore
    public let drivers: DriverRegistry
    public let leaseTable: ResourceLeaseTable?
    public let approvalStore: ExactApprovalStore
    public let idempotencyLedger: IdempotencyLedger
    public let retainedSnapshots = RetainedAXStore()
    public let clientId: String
    private let runner: ActionRunner
    private let chromeBridge: ChromeBridge
    private let foregroundLock: ForegroundLock
    private let mutationGate = AsyncSerialGate()
    public let ownedResources = OwnedResources()
    private var cancelFlag = false
    private var lastMutationTime: CFAbsoluteTime = 0
    private var lastSnapshotTime: CFAbsoluteTime = 0
    private var lastSnapshotObserverSeq: UInt64 = 0
    private var lastSnapshotOptionsKey: String = ""
    private var lastSnapshotBounds: GlobalRect?
    private lazy var scriptEngine: ScriptEngine = {
        ScriptEngine(watchdog: input.watchdog) { [weak self] toolName, toolArgs in
            guard let self else {
                return (CUError(.actionFailed, "Session deallocated").toDictionary(), true)
            }
            let sem = DispatchSemaphore(value: 0)
            var out: ToolResponse = ToolResponse(payload: CUError(.actionFailed, "Unresolved").toDictionary(), isError: true)
            Task.detached { [weak self] in
                guard let self else {
                    sem.signal()
                    return
                }
                // Re-entrant bypass: outer cu_script call already holds mutationGate.
                out = await self.callToolInternal(name: toolName, args: toolArgs, bypassGate: true)
                sem.signal()
            }
            sem.wait()
            return (out.payload, out.isError)
        }
    }()

    private var scopedWindowId: CGWindowID?
    private var scopedPid: pid_t?
    private var scopedBundleId: String?
    private var scopedAppName: String?
    private var scopedAXWindow: AXUIElement?
    private var scopedBackground: Bool = false
    private var scopedWebOnly: Bool = false

    private let stateLock = NSLock()
    private let cleanupLock = NSLock()
    private let chromeCleanupLock = NSLock()
    private var cleanupStarted = false
    private let cleanupDoneGroup = DispatchGroup()
    public var onShutdownCleanupHook: (() -> Void)?
    private var epoch: Int = 0
    private var lastSnapshot: AXSnapshot?
    private var lastSnapshotId: String?
    private var imageTransforms: [String: ImageTransform] = [:]
    private var sessionCapturePaths: [String] = []
    private var watchdogTripped: Bool = false
    private var sessionReleasedByHardKill: Bool = false
    private var originalAXFlagsByPid: [pid_t: (enhanced: Bool, manual: Bool)] = [:]
    private let tabIdleTTLSeconds: TimeInterval
    private var tabReaperTimer: DispatchSourceTimer?

    public init(
        policy: SecurityPolicy = SecurityPolicy(),
        ax: AXEngine = AXEngine(),
        capture: CaptureEngine = CaptureEngine(),
        input: InputEngine = InputEngine(),
        audit: AuditLogger = AuditLogger(),
        eventObserver: EventObserver = EventObserver(),
        planCache: PlanCache = PlanCache(filePath: PlanCache.defaultCachePath),
        recipeStore: RecipeStore = RecipeStore(),
        chromeBridge: ChromeBridge = ChromeBridge(),
        journal: SessionJournal? = nil,
        stuckDetector: StuckDetector? = nil,
        leaseTable: ResourceLeaseTable? = nil,
        approvalStore: ExactApprovalStore? = nil,
        idempotencyLedger: IdempotencyLedger = IdempotencyLedger(),
        clientId: String = "local",
        foregroundLockPath: String = ForegroundLock.defaultLockPath,
        startEventTap: Bool = true
    ) {
        self.policy = policy
        self.ax = ax
        self.capture = capture
        self.input = input
        self.audit = audit
        self.eventObserver = eventObserver
        self.planCache = planCache
        self.recipeStore = recipeStore
        self.chromeBridge = chromeBridge
        self.drivers = DriverRegistry.makeDefault(osaCache: chromeBridge.osaCache, cdpClient: chromeBridge.cdpClient)
        self.leaseTable = leaseTable
        self.approvalStore = approvalStore ?? ExactApprovalStore(storePath: startEventTap ? ExactApprovalStore.defaultStorePath : nil)
        self.idempotencyLedger = idempotencyLedger
        self.clientId = clientId
        self.stuckDetector = stuckDetector ?? StuckDetector(deadEndStorePath: startEventTap ? StuckDetector.defaultDeadEndPath : nil)
        self.journal = journal ?? SessionJournal(writeStartEvent: startEventTap)
        self.foregroundLock = ForegroundLock(path: foregroundLockPath)
        if let rawTTL = ProcessInfo.processInfo.environment["AGY_CU_TAB_IDLE_TTL_SEC"],
           let parsedTTL = Double(rawTTL.trimmingCharacters(in: .whitespacesAndNewlines)) {
            self.tabIdleTTLSeconds = max(0, parsedTTL)
        } else {
            self.tabIdleTTLSeconds = 600.0
        }
        self.runner = ActionRunner(
            ax: ax,
            input: input,
            policy: policy,
            audit: audit,
            eventObserver: eventObserver,
            planCache: planCache
        )
        if startEventTap {
            _ = input.watchdog.startTap()
            if ProcessInfo.processInfo.environment["AGY_CU_AUTO_REAP"] != "0" {
                let cb = chromeBridge
                DispatchQueue.global(qos: .background).async {
                    _ = SessionJournal.reapOrphanedSessions(chromeBridge: cb, dryRun: false)
                }
            }
            if tabIdleTTLSeconds > 0 {
                let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                timer.schedule(deadline: .now() + 30.0, repeating: 30.0)
                timer.setEventHandler { [weak self] in
                    self?.reapIdleEphemeralTabs()
                }
                self.tabReaperTimer = timer
                timer.resume()
            }
        }
    }

    public convenience init(sharedRuntime: SharedRuntime, clientId: String = "daemon-client", startEventTap: Bool = true) {
        let bridge = ChromeBridge(osaCache: sharedRuntime.osaCache, cdpClient: sharedRuntime.cdpClient)
        self.init(
            capture: sharedRuntime.captureEngine,
            audit: sharedRuntime.auditLogger,
            planCache: sharedRuntime.planCache,
            recipeStore: sharedRuntime.recipeStore,
            chromeBridge: bridge,
            leaseTable: sharedRuntime.leases,
            clientId: clientId,
            startEventTap: startEventTap
        )
    }

    public func requestCancel() {
        stateLock.withLock { cancelFlag = true }
        scriptEngine.requestCancel()
    }

    public func clearCancel() {
        stateLock.withLock { cancelFlag = false }
    }

    public func isCancelRequested() -> Bool {
        stateLock.withLock { cancelFlag }
    }

    private func checkCancelled() throws {
        if isCancelRequested() {
            throw CUError(.cancelled, "Operation cancelled by client request.")
        }
    }

    private static let readOnlyTools: Set<String> = [
        "cu_status"
    ]

    private static let readOnlyChromeActions: Set<String> = [
        "tabs", "extract_page", "dom_snapshot", "console_errors", "network_errors"
    ]

    private static let mutatingTools: Set<String> = [
        "cu_click", "cu_type", "cu_key", "cu_scroll", "cu_drag", "cu_run", "cu_file_pick"
    ]

    private static let mutatingChromeActions: Set<String> = [
        "navigate", "eval", "upload_file", "new_tab", "new_window", "close_tab", "close_window"
    ]

    private static func isEffectiveMutation(name: String, args: [String: Any]) -> Bool {
        if (args["dry_run"] as? Bool) == true { return false }
        if mutatingTools.contains(name) { return true }
        if name == "cu_chrome" {
            let act = ((args["action"] as? String) ?? "").lowercased()
            return mutatingChromeActions.contains(act)
        }
        if name == "cu_system" {
            let act = ((args["action"] as? String) ?? "").lowercased()
            return act != "volume_get" && act != "dark_mode_get"
        }
        return false
    }

    private func approvalStateBinding(name: String, args: [String: Any], curBundleId: String, preStateHash: String) -> String {
        if name == "cu_chrome" {
            let tid = (args["tab_id"] as? NSNumber).map { String($0.intValue) } ?? ""
            let url = (args["url"] as? String)
                ?? (args["expected_url_contains"] as? String)
                ?? (tid.isEmpty ? nil : (Int(tid).flatMap { ownedResources.ownedChromeTab($0)?.lastAgentURL }))
                ?? ""
            let domHash = (args["expected_dom_hash"] as? String) ?? ""
            return "chrome:\(tid):\(url):\(domHash)"
        }
        if name == "cu_system" {
            return "system:\(((args["action"] as? String) ?? "").lowercased())"
        }
        return "native:\(curBundleId):\(preStateHash)"
    }

    private func enforceConfirmGate(
        tool: String,
        args: [String: Any],
        stateBinding: String,
        reason: String,
        preview: String,
        extraDetails: [String: Any] = [:]
    ) throws {
        if let rawToken = args["confirm_token"] as? String {
            let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                _ = try approvalStore.consumeIfValid(
                    token: token,
                    tool: tool,
                    args: args,
                    stateBinding: stateBinding
                )
                return
            }
        }
        let rec = try approvalStore.issuePending(
            tool: tool,
            args: args,
            stateBinding: stateBinding,
            reason: reason,
            preview: preview
        )
        var details = extraDetails
        details["approval_id"] = rec.approvalId
        details["approval_expires_at"] = rec.expiresAt
        details["approval_command"] = "agy-cu --cli approve \(rec.approvalId)"
        throw CUError(.confirmRequired, reason, details: details)
    }

    /// Pre-click occlusion check (NOCA visual preflight): fail closed if another window covers the target point.
    public static func validatePointUnoccluded(
        point: GlobalPoint,
        expectedWindowId: CGWindowID,
        topmostWindowProvider: ((GlobalPoint) -> CGWindowID?)?
    ) throws {
        guard let topWid = topmostWindowProvider?(point), topWid != expectedWindowId else {
            return
        }
        throw CUError(
            .windowOccluded,
            "Target point (\(Int(point.x.rounded())),\(Int(point.y.rounded()))) on window \(expectedWindowId) is occluded by window \(topWid). Observe fresh state or raise the window before pointer input.",
            details: [
                "topmost_window_id": Int(topWid),
                "expected_window_id": Int(expectedWindowId),
                "x": Int(point.x.rounded()),
                "y": Int(point.y.rounded())
            ]
        )
    }

    private func liveTopmostWindowProvider() -> (GlobalPoint) -> CGWindowID? {
        return { [weak self] pt in
            self?.input.watchdog.topmostWindowAtPointProvider?(pt)
                ?? EventTapWatchdog.defaultTopmostWindowAtPoint(pt)
        }
    }

    private func verifyExpectedStateHash(
        _ rawExpected: Any?,
        scope: (descriptor: WindowDescriptor, axWindow: AXUIElement),
        beforeSnap: inout AXSnapshot
    ) throws {
        guard let rawStr = rawExpected as? String else { return }
        let expected = rawStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !expected.isEmpty else { return }
        guard expected.count >= 8 else {
            throw CUError(.invalidParams, "expected_state_hash must be at least 8 hex characters.")
        }
        if !eventObserver.isRunning || eventObserver.currentSequence() != lastSnapshotObserverSeq {
            let newEpoch = bumpEpoch()
            let refreshed = ax.captureSnapshot(
                windowId: scope.descriptor.windowId,
                pid: scope.descriptor.pid,
                axWindow: scope.axWindow,
                epoch: newEpoch,
                maxNodes: 200,
                webOnly: scopedWebOnly,
                isBrowser: AXEngine.isBrowserOrElectron(scope.descriptor.bundleId)
            )
            beforeSnap = refreshed
            lastSnapshot = refreshed
            lastSnapshotObserverSeq = eventObserver.currentSequence()
            lastSnapshotId = retainedSnapshots.store(refreshed)
        }
        let actual = beforeSnap.stateHash.lowercased()
        if !actual.hasPrefix(expected) {
            throw CUError(
                .stateMismatch,
                "UI state_hash drifted before action (expected '\(expected)', actual '\(actual.prefix(16))'). Run cu_observe(mode:'ax') and re-plan.",
                details: ["expected_state_hash": expected, "actual_state_hash": actual]
            )
        }
    }

    private func isConcurrentEligible(name: String, args: [String: Any]) -> Bool {
        if Self.readOnlyTools.contains(name) { return true }
        if name == "cu_apps" {
            return ((args["action"] as? String) ?? "list").lowercased() == "list"
        }
        if name == "cu_chrome" {
            let act = ((args["action"] as? String) ?? "").lowercased()
            return Self.readOnlyChromeActions.contains(act)
        }
        return false
    }

    /// Decide whether a tab close should skip if the user is actively viewing the tab.
    /// Implicit background/exit cleanups always guard active user-viewed tabs.
    public static func shouldCheckUserViewing(
        openedInForeground: Bool,
        implicitCleanup: Bool,
        force: Bool = false
    ) -> Bool {
        if force { return false }
        if implicitCleanup { return true }
        return !openedInForeground
    }

    private func reapIdleEphemeralTabs() {
        chromeCleanupLock.lock()
        defer { chromeCleanupLock.unlock() }
        let isCleaning = cleanupLock.withLock { cleanupStarted }
        let hardKilled = stateLock.withLock { sessionReleasedByHardKill || input.watchdog.isHardKilled }
        guard !isCleaning, !hardKilled, tabIdleTTLSeconds > 0 else { return }
        let stale = ownedResources.idleEphemeralUnpinnedChromeTabs(olderThan: tabIdleTTLSeconds)
        guard !stale.isEmpty else { return }
        let batch = stale.map {
            (
                tabId: $0.tabId,
                expectedHost: ChromeBridge.expectedHostForClose(initialURL: $0.initialURL, lastAgentURL: $0.lastAgentURL),
                checkUserViewing: CUSession.shouldCheckUserViewing(openedInForeground: $0.openedInForeground, implicitCleanup: true)
            )
        }
        guard let results = try? chromeBridge.closeOwnedTabsBatch(batch, timeoutSec: 2.5) else { return }
        for r in results {
            switch r.status {
            case "CLOSED", "ALREADY_CLOSED":
                ownedResources.removeChromeTab(tabId: r.tabId)
            case "SKIPPED_USER_VIEWING":
                ownedResources.pinChromeTab(tabId: r.tabId, reason: "user_viewing")
                journal.recordTabPinned(tabId: r.tabId, reason: "user_viewing")
            case "SKIPPED_USER_NAVIGATED":
                ownedResources.pinChromeTab(tabId: r.tabId, reason: "user_navigated")
                journal.recordTabPinned(tabId: r.tabId, reason: "user_navigated")
            default:
                ownedResources.pinChromeTab(tabId: r.tabId, reason: "close_blocked")
                journal.recordTabPinned(tabId: r.tabId, reason: "close_blocked")
            }
        }
    }

    deinit {
        shutdownCleanup(closeEphemeralTabs: false)
    }

    /// Deterministically and idempotently releases locks, restores AXEnhancedUserInterface/AXManualAccessibility,
    /// deletes captures, stops background threads, and optionally sweeps unpinned ephemeral Chrome tabs on clean EOF.
    /// Concurrent callers wait until the first cleanup completes before returning (preventing premature `_exit(0)` on signals).
    public func shutdownCleanup(closeEphemeralTabs: Bool = false) {
        cleanupLock.lock()
        if cleanupStarted {
            cleanupLock.unlock()
            cleanupDoneGroup.wait()
            return
        }
        cleanupStarted = true
        cleanupDoneGroup.enter()
        cleanupLock.unlock()
        defer { cleanupDoneGroup.leave() }

        stateLock.lock()
        let hardKilled = sessionReleasedByHardKill || input.watchdog.isHardKilled
        let pathsToDelete = sessionCapturePaths
        stateLock.unlock()

        tabReaperTimer?.cancel()
        tabReaperTimer = nil

        StoragePaths.deleteFiles(pathsToDelete)
        input.releaseAllHeldInputs()
        scriptEngine.reset()
        clearScope(markHardKilled: hardKilled)
        capture.stopWarmStream()
        eventObserver.stop()
        input.watchdog.stopTap()

        onShutdownCleanupHook?()

        if closeEphemeralTabs && !hardKilled {
            chromeCleanupLock.lock()
            defer { chromeCleanupLock.unlock() }
            let ephemeralTabs = ownedResources.ephemeralUnpinnedChromeTabs()
            if !ephemeralTabs.isEmpty {
                let batch = ephemeralTabs.map {
                    (
                        tabId: $0.tabId,
                        expectedHost: ChromeBridge.expectedHostForClose(initialURL: $0.initialURL, lastAgentURL: $0.lastAgentURL),
                        checkUserViewing: CUSession.shouldCheckUserViewing(openedInForeground: $0.openedInForeground, implicitCleanup: true)
                    )
                }
                if let results = try? chromeBridge.closeOwnedTabsBatch(batch, timeoutSec: 2.5) {
                    for r in results where r.status == "CLOSED" || r.status == "ALREADY_CLOSED" {
                        ownedResources.removeChromeTab(tabId: r.tabId)
                        journal.recordTabClosed(tabId: r.tabId)
                    }
                }
            }
        }
        journal.recordSessionEnd(reason: hardKilled ? "hard_kill" : "clean")
    }

    // MARK: - Tool Dispatch

    public struct ToolResponse {
        public let payload: [String: Any]
        public let imageBase64: String?
        public let imageMimeType: String?
        public let isError: Bool

        public init(payload: [String: Any], imageBase64: String? = nil, imageMimeType: String? = nil, isError: Bool = false) {
            self.payload = payload
            self.imageBase64 = imageBase64
            self.imageMimeType = imageMimeType
            self.isError = isError
        }
    }

    public func callTool(name: String, args: [String: Any]) async -> ToolResponse {
        await callToolInternal(name: name, args: args, bypassGate: false)
    }

    private func callToolInternal(name: String, args: [String: Any], bypassGate: Bool) async -> ToolResponse {
        let timer = PhaseTimer()
        let needsGate = !bypassGate && !isConcurrentEligible(name: name, args: args)
        if needsGate {
            await mutationGate.acquire()
        }
        defer {
            if needsGate {
                Task { await mutationGate.release() }
            }
        }

        let (preStateHash, curBundleId) = stateLock.withLock { (lastSnapshot?.stateHash ?? "", scopedBundleId ?? "") }
        let targetKey = Self.stuckTargetKey(name: name, args: args)
        let isMutating = Self.mutatingTools.contains(name)
        let isEffectiveMut = Self.isEffectiveMutation(name: name, args: args)
        let idemKey: String? = {
            guard isEffectiveMut, let raw = args["idempotency_key"] as? String else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()
        if let idemKey {
            switch idempotencyLedger.reserve(key: idemKey, tool: name, args: args) {
            case .acquired:
                break
            case .replay(let cachedPayload, let cachedIsError, let ds):
                var replay = cachedPayload
                replay["idempotent_replay"] = true
                replay["dispatch_status"] = ds.rawValue
                return ToolResponse(payload: replay, isError: cachedIsError)
            case .conflict(let msg):
                var errDict = CUError(.idempotencyConflict, msg, details: ["idempotency_key": idemKey]).toDictionary()
                errDict["dispatch_status"] = DispatchStatus.notDispatched.rawValue
                return ToolResponse(payload: errDict, isError: true)
            case .uncertainDuplicate(let msg):
                var errDict = CUError(.stateMismatch, msg, details: ["idempotency_key": idemKey]).toDictionary()
                errDict["dispatch_status"] = DispatchStatus.uncertain.rawValue
                return ToolResponse(payload: errDict, isError: true)
            }
        }
        var idemSettled = false
        var mutationStarted = false
        var intentSeq: UInt64?
        if isMutating {
            clearCancel()
            intentSeq = journal.recordStepIntent(tool: name, target: targetKey)
        }
        // Enforce tiered policy rules (`deny` / `ask` / `allow`) with immutable hard-denylist precedence.
        if isMutating || name == "cu_chrome" || name == "cu_system" {
            let ctx = extractPolicyContext(name: name, args: args, curBundleId: curBundleId)
            let ruleRes = policy.evaluateRule(
                bundleId: ctx.bundleId,
                domain: ctx.domain,
                action: ctx.action,
                riskTier: ctx.riskTier
            )
            if ruleRes.decision == .deny {
                let err = CUError(.deniedApp, ruleRes.reason ?? "Blocked by policy rule.")
                if let iseq = intentSeq { journal.recordStepFailed(intentSeq: iseq, tool: name, errorCode: err.code.rawValue, timingMs: 0) }
                var errDict = err.toDictionary()
                if isEffectiveMut { errDict["dispatch_status"] = DispatchStatus.notDispatched.rawValue }
                if let idemKey {
                    idempotencyLedger.settle(key: idemKey, payload: errDict, isError: true, dispatchStatus: .notDispatched)
                    idemSettled = true
                }
                return ToolResponse(payload: errDict, isError: true)
            }
            if ruleRes.decision == .ask {
                let binding = approvalStateBinding(name: name, args: args, curBundleId: curBundleId, preStateHash: preStateHash)
                let askReason = ruleRes.reason ?? "Confirmation required by policy rule."
                do {
                    try enforceConfirmGate(
                        tool: name,
                        args: args,
                        stateBinding: binding,
                        reason: askReason,
                        preview: "\(name)(\(targetKey))"
                    )
                } catch let gateErr as CUError {
                    if let iseq = intentSeq { journal.recordStepFailed(intentSeq: iseq, tool: name, errorCode: gateErr.code.rawValue, timingMs: 0) }
                    var errDict = gateErr.toDictionary()
                    if isEffectiveMut { errDict["dispatch_status"] = DispatchStatus.notDispatched.rawValue }
                    if let idemKey {
                        idempotencyLedger.settle(key: idemKey, payload: errDict, isError: true, dispatchStatus: .notDispatched)
                        idemSettled = true
                    }
                    return ToolResponse(payload: errDict, isError: true)
                } catch {
                    let fallbackErr = CUError(.approvalInvalid, error.localizedDescription)
                    if let iseq = intentSeq { journal.recordStepFailed(intentSeq: iseq, tool: name, errorCode: fallbackErr.code.rawValue, timingMs: 0) }
                    var errDict = fallbackErr.toDictionary()
                    if isEffectiveMut { errDict["dispatch_status"] = DispatchStatus.notDispatched.rawValue }
                    if let idemKey {
                        idempotencyLedger.settle(key: idemKey, payload: errDict, isError: true, dispatchStatus: .notDispatched)
                        idemSettled = true
                    }
                    return ToolResponse(payload: errDict, isError: true)
                }
            }
        }
        defer {
            if let idemKey, !idemSettled {
                idempotencyLedger.settle(
                    key: idemKey,
                    payload: ["ok": false, "error_code": CUErrorCode.actionFailed.rawValue, "message": "Uncertain incomplete dispatch"],
                    isError: true,
                    dispatchStatus: mutationStarted ? .uncertain : .notDispatched
                )
            }
        }

        let knownDeadEnd = (isMutating && !curBundleId.isEmpty && !preStateHash.isEmpty)
            ? stuckDetector.lookupDeadEnd(bundleId: curBundleId, stateHash: preStateHash, tool: name, targetKey: targetKey)
            : nil

        func attachTiming(_ payload: [String: Any], phases: [String: Double]) -> [String: Any] {
            var copy = payload
            var t = (copy["timing_ms"] as? [String: Any]) ?? [:]
            for (k, v) in phases { t[k] = v }
            copy["timing_ms"] = t
            if let de = knownDeadEnd, copy["dead_end_hint"] == nil {
                copy["dead_end_hint"] = de
            }
            return copy
        }

        do {
            if isEffectiveMut { mutationStarted = true }
            var resp: ToolResponse
            switch name {
            case "cu_status":
                resp = try handleStatus()
            case "cu_apps":
                resp = try await handleApps(args)
            case "cu_scope":
                stuckDetector.reset()
                resp = try handleScope(args)
            case "cu_observe":
                resp = try await handleObserve(args)
            case "cu_click":
                resp = try handleClick(args)
            case "cu_type":
                resp = try handleType(args)
            case "cu_key":
                resp = try handleKey(args)
            case "cu_scroll":
                resp = try handleScroll(args)
            case "cu_drag":
                resp = try handleDrag(args)
            case "cu_wait":
                clearCancel()
                resp = try await handleWait(args)
            case "cu_run":
                resp = try handleRun(args)
            case "cu_chrome":
                resp = try handleChrome(args)
            case "cu_file_pick":
                resp = try handleFilePick(args)
            case "cu_script":
                clearCancel()
                resp = try handleScript(args)
            case "cu_system":
                resp = try handleSystem(args)
            case "cu_release":
                stuckDetector.reset()
                resp = try await handleRelease(args)
            default:
                throw CUError(.invalidParams, "Unknown tool '\(name)'.")
            }

            let phases = timer.snapshot()
            let elapsedMs = phases["total"] ?? 0
            if isMutating {
                stateLock.withLock { lastMutationTime = CFAbsoluteTimeGetCurrent() }
                let postStateHash = stateLock.withLock { lastSnapshot?.stateHash ?? "" }
                if !resp.isError && !curBundleId.isEmpty && !preStateHash.isEmpty && postStateHash != preStateHash {
                    stuckDetector.clearDeadEnd(bundleId: curBundleId, stateHash: preStateHash, tool: name, targetKey: targetKey)
                }
                if let iseq = intentSeq {
                    if resp.isError {
                        journal.recordStepFailed(intentSeq: iseq, tool: name, errorCode: (resp.payload["error_code"] as? String) ?? "ERROR", timingMs: elapsedMs)
                    } else {
                        journal.recordStepCommitted(intentSeq: iseq, tool: name, timingMs: elapsedMs)
                    }
                }
                let verdict = stuckDetector.record(
                    tool: name,
                    targetKey: targetKey,
                    preStateHash: preStateHash,
                    postStateHash: postStateHash,
                    errorCode: resp.isError ? (resp.payload["error_code"] as? String) : nil
                )
                switch verdict {
                case .ok:
                    break
                case .warn(let reason, let count, let hint):
                    var p = resp.payload
                    p["stuck_warning"] = ["reason": reason, "count": count, "hint": hint]
                    resp = ToolResponse(payload: p, imageBase64: resp.imageBase64, imageMimeType: resp.imageMimeType, isError: resp.isError)
                case .block(let reason, let count, let hint):
                    if !curBundleId.isEmpty && !preStateHash.isEmpty {
                        stuckDetector.recordDeadEnd(bundleId: curBundleId, stateHash: preStateHash, tool: name, targetKey: targetKey, reason: hint)
                    }
                    throw CUError(.stuckLoop, hint, details: ["reason": reason, "count": count, "target": targetKey])
                }
            }

            PhaseTimer.emitOTelSpan(tool: name, ok: !resp.isError, phasesMs: phases, errorCode: resp.isError ? (resp.payload["error_code"] as? String) : nil)
            var finalPayload = attachTiming(resp.payload, phases: phases)
            if isEffectiveMut {
                let ds: DispatchStatus = {
                    if let raw = finalPayload["dispatch_status"] as? String, let parsed = DispatchStatus(rawValue: raw) {
                        return parsed
                    }
                    if resp.isError, let codeStr = finalPayload["error_code"] as? String, let code = CUErrorCode(rawValue: codeStr) {
                        return DispatchStatus.classify(error: CUError(code, ""), mutationStarted: mutationStarted)
                    }
                    return .dispatched
                }()
                finalPayload["dispatch_status"] = ds.rawValue
                if ds == .uncertain {
                    _ = bumpEpoch()
                    stateLock.withLock { lastMutationTime = CFAbsoluteTimeGetCurrent() }
                }
                if let idemKey {
                    idempotencyLedger.settle(key: idemKey, payload: finalPayload, isError: resp.isError, dispatchStatus: ds)
                    idemSettled = true
                }
            }
            return ToolResponse(payload: finalPayload, imageBase64: resp.imageBase64, imageMimeType: resp.imageMimeType, isError: resp.isError)
        } catch let err as CUError {
            let phases = timer.snapshot()
            let elapsedMs = phases["total"] ?? 0
            var effectiveErr = err
            if effectiveErr.code == .confirmRequired && effectiveErr.details["approval_id"] == nil {
                let binding = approvalStateBinding(name: name, args: args, curBundleId: curBundleId, preStateHash: preStateHash)
                do {
                    let rec = try approvalStore.issuePending(
                        tool: name,
                        args: args,
                        stateBinding: binding,
                        reason: effectiveErr.message,
                        preview: "\(name)(\(targetKey))"
                    )
                    var details = effectiveErr.details
                    details["approval_id"] = rec.approvalId
                    details["approval_expires_at"] = rec.expiresAt
                    details["approval_command"] = "agy-cu --cli approve \(rec.approvalId)"
                    effectiveErr = CUError(.confirmRequired, effectiveErr.message, details: details)
                } catch let storeErr as CUError {
                    effectiveErr = storeErr
                } catch {
                    effectiveErr = CUError(.approvalInvalid, "Failed to persist approval request: \(error.localizedDescription)")
                }
            }
            if let iseq = intentSeq {
                journal.recordStepFailed(intentSeq: iseq, tool: name, errorCode: effectiveErr.code.rawValue, timingMs: elapsedMs)
            }
            if effectiveErr.code == .userTookOver {
                watchdogTripped = true
                ownedResources.pinAll(reason: "USER_TOOK_OVER")
                journal.append(type: "tab_pinned", data: ["reason": "USER_TOOK_OVER"])
            } else if effectiveErr.code == .sessionReleased {
                ownedResources.pinAll(reason: "SESSION_RELEASED")
                journal.append(type: "tab_pinned", data: ["reason": "SESSION_RELEASED"])
                clearScope(markHardKilled: true)
            } else if effectiveErr.code == .needsHuman || effectiveErr.code == .confirmRequired {
                ownedResources.pinAll(reason: effectiveErr.code.rawValue)
                journal.append(type: "tab_pinned", data: ["reason": effectiveErr.code.rawValue])
            }
            var extraPayload: [String: Any] = [:]
            if isMutating && effectiveErr.code != .stuckLoop && effectiveErr.code != .userTookOver && effectiveErr.code != .sessionReleased {
                let verdict = stuckDetector.record(
                    tool: name,
                    targetKey: targetKey,
                    preStateHash: preStateHash,
                    postStateHash: preStateHash,
                    errorCode: effectiveErr.code.rawValue
                )
                switch verdict {
                case .ok:
                    break
                case .warn(let reason, let count, let hint):
                    extraPayload["stuck_warning"] = ["reason": reason, "count": count, "hint": hint]
                case .block(let reason, let count, let hint):
                    if !curBundleId.isEmpty && !preStateHash.isEmpty {
                        stuckDetector.recordDeadEnd(bundleId: curBundleId, stateHash: preStateHash, tool: name, targetKey: targetKey, reason: hint)
                    }
                    effectiveErr = CUError(.stuckLoop, hint, details: [
                        "reason": reason,
                        "count": count,
                        "target": targetKey,
                        "last_error_code": effectiveErr.code.rawValue
                    ])
                }
            }
            PhaseTimer.emitOTelSpan(tool: name, ok: false, phasesMs: phases, errorCode: effectiveErr.code.rawValue)
            audit.record(
                tool: name,
                windowId: scopedWindowId,
                bundleId: scopedBundleId,
                ok: false,
                errorCode: effectiveErr.code.rawValue,
                targetSummary: effectiveErr.message,
                extra: ["timing_ms": (elapsedMs * 100.0).rounded() / 100.0]
            )
            var outDict = effectiveErr.toDictionary()
            for (k, v) in extraPayload { outDict[k] = v }
            if isEffectiveMut {
                let ds: DispatchStatus = {
                    if let raw = effectiveErr.details["dispatch_status"] as? String,
                       let parsed = DispatchStatus(rawValue: raw) {
                        return parsed
                    }
                    return DispatchStatus.classify(error: effectiveErr, mutationStarted: mutationStarted)
                }()
                outDict["dispatch_status"] = ds.rawValue
                if ds == .uncertain {
                    _ = bumpEpoch()
                    stateLock.withLock { lastMutationTime = CFAbsoluteTimeGetCurrent() }
                }
                if let idemKey {
                    idempotencyLedger.settle(key: idemKey, payload: outDict, isError: true, dispatchStatus: ds)
                    idemSettled = true
                }
            }
            return ToolResponse(payload: attachTiming(outDict, phases: phases), isError: true)
        } catch {
            let phases = timer.snapshot()
            let elapsedMs = phases["total"] ?? 0
            let err = CUError(.actionFailed, error.localizedDescription)
            if let iseq = intentSeq {
                journal.recordStepFailed(intentSeq: iseq, tool: name, errorCode: err.code.rawValue, timingMs: elapsedMs)
            }
            PhaseTimer.emitOTelSpan(tool: name, ok: false, phasesMs: phases, errorCode: err.code.rawValue)
            audit.record(
                tool: name,
                windowId: scopedWindowId,
                bundleId: scopedBundleId,
                ok: false,
                errorCode: err.code.rawValue,
                targetSummary: err.message,
                extra: ["timing_ms": (elapsedMs * 100.0).rounded() / 100.0]
            )
            var outDict = err.toDictionary()
            if isEffectiveMut {
                let ds = DispatchStatus.classify(error: err, mutationStarted: mutationStarted)
                outDict["dispatch_status"] = ds.rawValue
                if ds == .uncertain {
                    _ = bumpEpoch()
                    stateLock.withLock { lastMutationTime = CFAbsoluteTimeGetCurrent() }
                }
                if let idemKey {
                    idempotencyLedger.settle(key: idemKey, payload: outDict, isError: true, dispatchStatus: ds)
                    idemSettled = true
                }
            }
            return ToolResponse(payload: attachTiming(outDict, phases: phases), isError: true)
        }
    }

    private static func stuckTargetKey(name: String, args: [String: Any]) -> String {
        if let ref = args["ref"] as? String { return ref }
        if let combo = args["combo"] as? String { return combo }
        if let action = args["action"] as? String { return action }
        if let x = (args["x"] as? NSNumber)?.intValue, let y = (args["y"] as? NSNumber)?.intValue {
            return "\(x),\(y)"
        }
        return name
    }

    // MARK: - Tool Implementations

    private func handleStatus() throws -> ToolResponse {
        let axTrusted = ax.isTrusted()
        let srGranted = capture.hasScreenRecordingPermission()
        let displays = DisplayGeometry.currentDisplays().map { $0.toDict() }
        let front = ax.frontmostAppInfo()

        var remediation: [String] = []
        if !axTrusted {
            remediation.append("Enable Accessibility for your terminal host in System Settings -> Privacy & Security -> Accessibility.")
        }
        if !srGranted {
            remediation.append("Screen Recording is off: AX-first mode works now, while pixel/OCR observation needs System Settings -> Privacy & Security -> Screen & System Audio Recording enabled for your terminal host.")
        }

        var sessionInfo: [String: Any] = [
            "scoped": scopedWindowId != nil,
            "epoch": currentEpoch(),
            "watchdog_tripped": watchdogTripped,
            "hard_killed": sessionReleasedByHardKill || input.watchdog.isHardKilled,
            "event_tap_active": input.watchdog.tapActive,
            "ax_observer_active": eventObserver.isRunning,
            "cached_images": imageTransforms.count,
            "cached_plans": planCache.count(),
            "owned_chrome_tabs": ownedResources.chromeTabCount(),
            "owned_apps": ownedResources.appCount()
        ]
        if let wid = scopedWindowId { sessionInfo["window_id"] = Int(wid) }
        if let bid = scopedBundleId { sessionInfo["bundle_id"] = bid }
        if let name = scopedAppName { sessionInfo["app_name"] = name }

        let customPolicyLoaded = FileManager.default.fileExists(atPath: policy.policyPath)
        var payload: [String: Any] = [
            "ok": true,
            "version": MCPServer.serverVersion,
            "ax": axTrusted,
            "screen_recording": srGranted,
            "tier": srGranted ? "ax+vision+capture" : (axTrusted ? "ax_only" : "unavailable"),
            "displays": displays,
            "session": sessionInfo,
            "policy_path": policy.policyPath,
            "policy_loaded": customPolicyLoaded,
            "custom_policy_loaded": customPolicyLoaded,
            "policy_mode": customPolicyLoaded ? "builtin+custom" : "builtin_defaults",
            "drivers": drivers.statusSummary(),
            "recipes_count": recipeStore.list().count
        ]
        if let lt = leaseTable {
            payload["leases"] = lt.snapshot()
        }
        if let front {
            payload["frontmost"] = [
                "pid": Int(front.pid),
                "bundle_id": front.bundleId,
                "app_name": front.appName
            ]
        }
        if !remediation.isEmpty {
            payload["remediation"] = remediation
        }

        audit.record(tool: "cu_status", windowId: scopedWindowId, bundleId: scopedBundleId, ok: true)
        return ToolResponse(payload: payload)
    }

    private func handleApps(_ args: [String: Any]) async throws -> ToolResponse {
        let action = (args["action"] as? String)?.lowercased() ?? "list"
        if action == "list" {
            let windows = ax.listWindows(policy: policy)
            let list = windows.map { $0.toDict() }
            audit.record(tool: "cu_apps", windowId: nil, bundleId: nil, ok: true, method: "list", targetSummary: "count=\(list.count)")
            return ToolResponse(payload: [
                "ok": true,
                "action": "list",
                "count": list.count,
                "windows": list
            ])
        }

        if action == "open" {
            try checkKillLatch(for: "cu_apps(open)")
            input.watchdog.armKillOnly()
            let bundleId = (args["bundle_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let appName = (args["app_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let background = (args["background"] as? Bool) ?? false
            let ephemeral = (args["ephemeral"] as? Bool) ?? false

            var appURL: URL?
            if let bid = bundleId, !bid.isEmpty {
                appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid)
            } else if let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                if name.contains("/") || name.contains("..") || name.contains("\0") {
                    throw CUError(.invalidParams, "Invalid app_name '\(name)': path separators and traversal segments are forbidden.")
                }
                let candidates = [
                    "/System/Applications/\(name).app",
                    "/System/Applications/Utilities/\(name).app",
                    "/Applications/\(name).app"
                ]
                for c in candidates where FileManager.default.fileExists(atPath: c) {
                    appURL = URL(fileURLWithPath: c)
                    break
                }
            } else {
                throw CUError(.invalidParams, "cu_apps(action:'open') requires bundle_id or app_name.")
            }

            guard let resolvedURL = appURL else {
                throw CUError(.outOfScope, "Could not locate application for \(bundleId ?? appName ?? "unknown").")
            }

            let bundle = Bundle(url: resolvedURL)
            let resolvedBundleId = bundle?.bundleIdentifier ?? bundleId ?? ""
            let resolvedName = (bundle?.infoDictionary?["CFBundleName"] as? String) ?? appName ?? resolvedURL.deletingPathExtension().lastPathComponent
            let exePath = bundle?.executableURL?.path ?? resolvedURL.path

            if case .failure(let err) = policy.authorizeApp(
                pid: 0,
                bundleId: resolvedBundleId,
                appName: resolvedName,
                executablePath: exePath,
                checkAncestry: false
            ) {
                throw err
            }

            if !background {
                try foregroundLock.acquire()
            }
            defer {
                if !background && scopedWindowId == nil {
                    foregroundLock.release()
                }
            }

            let preRunningApps: [NSRunningApplication] = {
                if !resolvedBundleId.isEmpty {
                    return NSRunningApplication.runningApplications(withBundleIdentifier: resolvedBundleId).filter { !$0.isTerminated }
                }
                return NSWorkspace.shared.runningApplications.filter {
                    !$0.isTerminated && ($0.localizedName?.lowercased() == resolvedName.lowercased())
                }
            }()
            let wasAlreadyRunning = !preRunningApps.isEmpty
            var preExistingWinIds = Set<CGWindowID>()
            for running in preRunningApps {
                preExistingWinIds.formUnion(ax.allWindowIds(forPid: running.processIdentifier))
            }

            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = !background
            cfg.addsToRecentItems = !background
            let launched = try await NSWorkspace.shared.openApplication(at: resolvedURL, configuration: cfg)

            var matchedWindows: [WindowDescriptor] = []
            let maxPollSec: TimeInterval = (launched.activationPolicy == .regular) ? 4.0 : 0.6
            let deadline = Date().addingTimeInterval(maxPollSec)
            while Date() < deadline {
                let wins = ax.listWindows(policy: policy, filterPid: launched.processIdentifier)
                if !wins.isEmpty {
                    matchedWindows = wins
                    break
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }

            var postLaunchIds = ax.allWindowIds(forPid: launched.processIdentifier)
            postLaunchIds.formUnion(matchedWindows.map(\.windowId))
            let newlyCreatedIds = postLaunchIds.subtracting(preExistingWinIds)
            ownedResources.recordAppLaunch(
                pid: launched.processIdentifier,
                bundleId: resolvedBundleId,
                appName: resolvedName,
                launchDate: launched.launchDate,
                wasAlreadyRunning: wasAlreadyRunning,
                preExistingWindowIds: preExistingWinIds,
                ownedWindowIds: newlyCreatedIds,
                ephemeral: ephemeral
            )

            audit.record(tool: "cu_apps", windowId: matchedWindows.first?.windowId, bundleId: resolvedBundleId, ok: true, method: "open", targetSummary: resolvedName)
            return ToolResponse(payload: [
                "ok": true,
                "action": "open",
                "bundle_id": resolvedBundleId,
                "app_name": resolvedName,
                "pid": Int(launched.processIdentifier),
                "background": background,
                "ephemeral": ephemeral,
                "was_already_running": wasAlreadyRunning,
                "owned_window_ids": newlyCreatedIds.map { Int($0) }.sorted(),
                "windows": matchedWindows.map { $0.toDict() }
            ])
        }

        if action == "close" {
            try checkKillLatch(for: "cu_apps(close)")
            let bundleId = (args["bundle_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let pidParam = try parseStrictInt(args["pid"]).map { pid_t($0) }
            let winParam = try parseStrictInt(args["window_id"]).map { CGWindowID($0) }
            let scopeMode = ((args["scope"] as? String) ?? "auto").lowercased()
            guard ["auto", "window", "app"].contains(scopeMode) else {
                throw CUError(.invalidParams, "cu_apps(action:'close') scope must be 'auto', 'window', or 'app'.")
            }
            let allowUnowned = (args["allow_unowned"] as? Bool) ?? false

            let res = try await closeAppSafely(
                bundleId: bundleId,
                pid: pidParam,
                windowId: winParam,
                scopeMode: scopeMode,
                allowUnowned: allowUnowned
            )
            audit.record(tool: "cu_apps", windowId: winParam, bundleId: bundleId, ok: true, method: "close", targetSummary: scopeMode)
            return ToolResponse(payload: res)
        }

        throw CUError(.invalidParams, "Unsupported cu_apps action '\(action)'. Expected 'list', 'open', or 'close'.")
    }

    private func extractPolicyContext(name: String, args: [String: Any], curBundleId: String) -> (bundleId: String?, domain: String?, action: String, riskTier: String) {
        let bundleId: String? = (name == "cu_chrome") ? "com.google.Chrome" : (curBundleId.isEmpty ? nil : curBundleId)

        func hostFromString(_ raw: String?) -> String? {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
            return URL(string: candidate)?.host
        }

        var domain: String?
        if name == "cu_chrome" {
            domain = hostFromString(args["url"] as? String)
                ?? hostFromString(args["expected_url_contains"] as? String)
                ?? hostFromString(args["url_contains"] as? String)
            if domain == nil, let tid = (args["tab_id"] as? NSNumber)?.intValue {
                domain = hostFromString(ownedResources.ownedChromeTab(tid)?.lastAgentURL)
            }
        }

        let riskTier: String
        if name == "cu_chrome" {
            let act = ((args["action"] as? String) ?? "").lowercased()
            if Self.readOnlyChromeActions.contains(act) {
                riskTier = SecurityPolicy.ActionRiskTier.look.rawValue
            } else if act == "upload_file" || act == "close_window" {
                riskTier = SecurityPolicy.ActionRiskTier.final.rawValue
            } else {
                riskTier = SecurityPolicy.ActionRiskTier.change.rawValue
            }
        } else if name == "cu_system" {
            let act = ((args["action"] as? String) ?? "").lowercased()
            if ["volume_get", "dark_mode_get", "battery", "frontmost"].contains(act) {
                riskTier = SecurityPolicy.ActionRiskTier.look.rawValue
            } else if ["shutdown", "restart", "sleep", "lock_screen"].contains(act) {
                riskTier = SecurityPolicy.ActionRiskTier.final.rawValue
            } else {
                riskTier = SecurityPolicy.ActionRiskTier.change.rawValue
            }
        } else {
            let label = (args["label"] as? String)
                ?? (args["title"] as? String)
                ?? ((args["target"] as? [String: Any])?["label"] as? String)
            let combo = (args["combo"] as? String) ?? (args["keys"] as? String)
            riskTier = SecurityPolicy.classifyRiskTier(tool: name, label: label, keyCombo: combo).rawValue
        }

        return (bundleId, domain, name, riskTier)
    }

    private func handleScope(_ args: [String: Any]) throws -> ToolResponse {
        let widNum = (args["window_id"] as? NSNumber)?.uint32Value
        let wid = widNum.map { CGWindowID($0) }
        let bid = args["bundle_id"] as? String
        let background = (args["background"] as? Bool) ?? false
        let focus = background ? false : ((args["focus"] as? Bool) ?? true)

        let resolved = try ax.resolveWindow(windowId: wid, bundleId: bid, policy: policy)
        let desc = resolved.descriptor

        let prevWindowId = scopedWindowId
        if focus || !background {
            try foregroundLock.acquire()
            if focus {
                input.focusAppAndWindow(pid: desc.pid, axWindow: resolved.axWindow)
            }
        } else {
            foregroundLock.release()
        }

        if let lt = leaseTable {
            try lt.acquireWindow(desc.windowId, clientId: clientId)
            if let oldWid = prevWindowId, oldWid != desc.windowId {
                lt.releaseWindow(oldWid, clientId: clientId)
            }
        }

        if let prevPid = scopedPid, prevPid != desc.pid {
            restoreEnhancedUI(excludingPid: desc.pid)
        }

        if let prevWid = prevWindowId, prevWid != desc.windowId {
            retainedSnapshots.clear()
        }
        let newEpoch = bumpEpoch()
        scopedWindowId = desc.windowId
        scopedPid = desc.pid
        scopedBundleId = desc.bundleId
        scopedAppName = desc.appName
        scopedAXWindow = resolved.axWindow
        scopedBackground = background
        scopedWebOnly = false
        watchdogTripped = false
        sessionReleasedByHardKill = false
        ownedResources.addOwnedWindow(pid: desc.pid, windowId: desc.windowId)
        input.watchdog.arm(
            coexist: background,
            scopedWindowId: desc.windowId,
            scopedPid: desc.pid,
            scopedFrame: desc.frame
        )

        _ = eventObserver.start(pid: desc.pid, axWindow: resolved.axWindow) { [weak self] in
            guard let self else { return }
            _ = self.bumpEpoch()
            if let wid = self.scopedWindowId, let pid = self.scopedPid, let axWin = self.scopedAXWindow {
                let updated = self.ax.copyFrame(axWin)
                self.input.watchdog.updateScopedFrame(updated)
                _ = wid; _ = pid
            }
        }

        let isBrowser = AXEngine.isBrowserOrElectron(desc.bundleId)
        var webHydrated = false
        if isBrowser {
            trackAndEnableEnhancedUI(pid: desc.pid)
            webHydrated = ax.hydrateWebArea(pid: desc.pid, axWindow: resolved.axWindow, timeoutMs: 350)
        }

        let refreshed = (try? ax.refreshWindowDescriptor(windowId: desc.windowId, pid: desc.pid, axWindow: resolved.axWindow, policy: policy)) ?? desc
        let snap = ax.captureSnapshot(
            windowId: refreshed.windowId,
            pid: refreshed.pid,
            axWindow: resolved.axWindow,
            epoch: newEpoch,
            maxNodes: 200,
            enableEnhancedUI: isBrowser,
            isBrowser: isBrowser
        )
        if let sensitive = SecurityPolicy.sensitiveWindowReason(title: snap.windowTitle, url: snap.urlHint) {
            clearScope()
            throw CUError(.needsHuman, sensitive, details: ["window_id": Int(refreshed.windowId)])
        }

        lastSnapshot = snap
        lastSnapshotId = retainedSnapshots.store(snap)
        audit.record(tool: "cu_scope", windowId: refreshed.windowId, bundleId: refreshed.bundleId, ok: true, method: focus ? "scope+focus" : "scope", targetSummary: refreshed.title)

        var scopePayload: [String: Any] = [
            "ok": true,
            "epoch": newEpoch,
            "background": background,
            "state_hash": snap.stateHash,
            "snapshot_id": lastSnapshotId as Any,
            "ax_observer_active": eventObserver.isRunning,
            "event_tap_active": input.watchdog.tapActive,
            "window": refreshed.toDict(),
            "ax_node_count": snap.nodes.count,
            "focus_ref": snap.focusRef as Any
        ]
        if isBrowser {
            scopePayload["web_area_hydrated"] = webHydrated
        }
        if refreshed.bundleId == "com.google.Chrome" {
            scopePayload["routing_hint"] = "Google Chrome web content detected: prefer cu_chrome(action:'tabs'|'extract_page'|'dom_snapshot'|'eval'|'upload_file') for page content and web interactions; reserve cu_observe for native Chrome UI or modal dialogs."
        }
        return ToolResponse(payload: scopePayload)
    }

    private func handleObserve(_ args: [String: Any]) async throws -> ToolResponse {
        // Zero-IPC progressive reads over a retained AX snapshot (NOCA search/expand/inspect/read_text).
        let searchArg = args["search"] as? String
        let expandRef = args["expand_ref"] as? String
        let inspectRef = args["inspect_ref"] as? String
        let readTextRef = args["read_text_ref"] as? String
        let explicitSnapId = args["snapshot_id"] as? String
        if explicitSnapId != nil || searchArg != nil || expandRef != nil || inspectRef != nil || readTextRef != nil {
            try checkKillLatch(for: "cu_observe")
            guard let entry = retainedSnapshots.lookup(snapshotId: explicitSnapId) else {
                throw CUError(.staleRef, "No active retained snapshot found (expired or not captured). Run cu_observe(mode:'ax') first.")
            }
            if let activeWid = scopedWindowId, entry.snapshot.windowId != activeWid {
                throw CUError(.staleRef, "Retained snapshot belongs to window \(entry.snapshot.windowId), not active scoped window \(activeWid).")
            }
            let snap = entry.snapshot
            var payload: [String: Any] = [
                "ok": true,
                "from_retained_snapshot": true,
                "snapshot_id": entry.snapshotId,
                "epoch": snap.epoch,
                "state_hash": snap.stateHash,
                "window_id": Int(snap.windowId)
            ]
            if let q = searchArg {
                let roleFilter = args["role_filter"] as? String
                let offset = (args["offset"] as? NSNumber)?.intValue ?? 0
                let limit = (args["limit"] as? NSNumber)?.intValue ?? 20
                let res = RetainedAXStore.search(in: snap, query: q, roleFilter: roleFilter, offset: offset, limit: limit)
                for (k, v) in res { payload[k] = v }
                payload["operation"] = "search"
            } else if let ref = expandRef {
                let depth = (args["expand_depth"] as? NSNumber)?.intValue ?? 2
                let limit = (args["limit"] as? NSNumber)?.intValue ?? 100
                let res = try RetainedAXStore.expand(in: snap, ref: ref, depth: depth, limit: limit)
                for (k, v) in res { payload[k] = v }
                payload["operation"] = "expand"
            } else if let ref = inspectRef {
                let res = try RetainedAXStore.inspect(in: snap, ref: ref)
                for (k, v) in res { payload[k] = v }
                payload["operation"] = "inspect"
            } else if let ref = readTextRef {
                let offset = (args["offset"] as? NSNumber)?.intValue ?? 0
                let length = (args["length"] as? NSNumber)?.intValue ?? 4096
                let res = try RetainedAXStore.readText(in: snap, ref: ref, offset: offset, length: length)
                for (k, v) in res { payload[k] = v }
                payload["operation"] = "read_text"
            } else {
                let limit = max(1, min(400, (args["limit"] as? NSNumber)?.intValue ?? 150))
                let offset = max(0, (args["offset"] as? NSNumber)?.intValue ?? 0)
                let slice = offset < snap.nodes.count ? Array(snap.nodes[offset..<min(snap.nodes.count, offset + limit)]) : []
                payload["operation"] = "page"
                payload["ax_lines"] = slice.map { $0.compactLine }
                payload["ax_count"] = slice.count
                payload["retained_count"] = snap.nodes.count
                payload["offset"] = offset
                payload["complete"] = (offset + slice.count) >= snap.nodes.count
            }
            return ToolResponse(payload: payload)
        }

        if let widNum = (args["window_id"] as? NSNumber)?.uint32Value {
            let wid = CGWindowID(widNum)
            if scopedWindowId != wid {
                let keepBg = scopedWindowId != nil ? scopedBackground : true
                _ = try handleScope(["window_id": widNum, "focus": false, "background": keepBg])
            }
        }
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()

        let clock = ContinuousClock()
        let t0 = clock.now
        let mode = ((args["mode"] as? String) ?? "ax").lowercased()
        let query = args["query"] as? String
        let maxNodes = max(10, min(400, (args["max_nodes"] as? NSNumber)?.intValue ?? 150))
        let verbose = (args["verbose"] as? Bool) ?? false
        let grid = (args["grid"] as? Bool) ?? false
        let format = (args["format"] as? String) ?? "jpeg"
        let inlineImage = (args["inline_image"] as? Bool) ?? true
        let enableEnhancedUI = (args["enable_enhanced_ui"] as? Bool) ?? false
        let webOnly = (args["web_only"] as? Bool) ?? false
        let diffMode = (args["diff"] as? Bool) ?? false
        let includeMenus = (args["include_menus"] as? Bool) ?? false
        let allowCache = (args["cache"] as? Bool) ?? true
        let isBrowser = AXEngine.isBrowserOrElectron(scope.descriptor.bundleId)
        scopedWebOnly = webOnly

        let optionsKey = "\(webOnly)|\(includeMenus)|\(query ?? "")|\(verbose)|\(maxNodes)"
        let curObsSeq = eventObserver.currentSequence()
        let curObsCount = eventObserver.notificationCount()
        let nowAbs = CFAbsoluteTimeGetCurrent()

        if mode == "ax", allowCache,
           eventObserver.isRunning,
           curObsCount > 0,
           curObsSeq == lastSnapshotObserverSeq,
           lastSnapshotTime > lastMutationTime,
           (nowAbs - lastSnapshotTime) < 0.250,
           optionsKey == lastSnapshotOptionsKey,
           let prev = lastSnapshot,
           prev.windowId == scope.descriptor.windowId,
           let prevBounds = lastSnapshotBounds,
           abs(prevBounds.x - scope.descriptor.frame.x) <= 1.0,
           abs(prevBounds.y - scope.descriptor.frame.y) <= 1.0,
           abs(prevBounds.width - scope.descriptor.frame.width) <= 1.0,
           abs(prevBounds.height - scope.descriptor.frame.height) <= 1.0 {
            var cachedPayload: [String: Any] = [
                "ok": true,
                "mode": mode,
                "cached": true,
                "epoch": prev.epoch,
                "state_hash": prev.stateHash,
                "snapshot_id": lastSnapshotId as Any,
                "window_id": Int(scope.descriptor.windowId),
                "bundle_id": scope.descriptor.bundleId,
                "window_title": SecurityPolicy.sanitizeWindowTitle(prev.windowTitle, allowed: true).title,
                "window_frame": prev.windowFrame.toArray(),
                "focus_ref": prev.focusRef as Any,
                "secret_fields_redacted": prev.secretCount,
                "web_only": webOnly,
                "web_root_found": prev.webRootFound,
                "include_menus": includeMenus,
                "ax_count": prev.nodes.count,
                "ax_truncated": prev.truncated,
                "ax_visited": prev.visitedCount
            ]
            if diffMode {
                cachedPayload["diff_applied"] = true
                cachedPayload["diff_from_epoch"] = prev.epoch
                cachedPayload["unchanged"] = true
                cachedPayload["ax_diff"] = [] as [String]
                cachedPayload["ax_diff_count"] = 0
            } else {
                cachedPayload["diff_applied"] = false
                cachedPayload["ax_lines"] = prev.nodes.map { $0.compactLine }
            }
            let d = t0.duration(to: clock.now)
            let ms = Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
            cachedPayload["os_ms"] = (ms * 1000.0).rounded() / 1000.0
            return ToolResponse(payload: cachedPayload)
        }

        if enableEnhancedUI || (webOnly && isBrowser) {
            trackAndEnableEnhancedUI(pid: scope.descriptor.pid)
        }
        if webOnly && isBrowser {
            _ = ax.hydrateWebArea(pid: scope.descriptor.pid, axWindow: scope.axWindow, timeoutMs: 350)
        }

        let prevSnap = lastSnapshot
        let newEpoch = bumpEpoch()
        let retainCap = (query == nil) ? max(maxNodes, 600) : maxNodes
        let snap = ax.captureSnapshot(
            windowId: scope.descriptor.windowId,
            pid: scope.descriptor.pid,
            axWindow: scope.axWindow,
            epoch: newEpoch,
            query: query,
            maxNodes: retainCap,
            verbose: verbose,
            enableEnhancedUI: enableEnhancedUI,
            webOnly: webOnly,
            isBrowser: isBrowser,
            includeMenus: includeMenus
        )
        if let sensitive = SecurityPolicy.sensitiveWindowReason(title: snap.windowTitle, url: snap.urlHint) {
            throw CUError(.needsHuman, sensitive, details: ["window_id": Int(scope.descriptor.windowId)])
        }
        lastSnapshot = snap
        let snapId = retainedSnapshots.store(snap)
        lastSnapshotId = snapId
        lastSnapshotTime = CFAbsoluteTimeGetCurrent()
        lastSnapshotObserverSeq = eventObserver.currentSequence()
        lastSnapshotOptionsKey = optionsKey
        lastSnapshotBounds = scope.descriptor.frame

        var payload: [String: Any] = [
            "ok": true,
            "mode": mode,
            "epoch": newEpoch,
            "state_hash": snap.stateHash,
            "snapshot_id": snapId,
            "retained_count": snap.nodes.count,
            "window_id": Int(scope.descriptor.windowId),
            "bundle_id": scope.descriptor.bundleId,
            "window_title": SecurityPolicy.sanitizeWindowTitle(snap.windowTitle, allowed: true).title,
            "window_frame": snap.windowFrame.toArray(),
            "focus_ref": snap.focusRef as Any,
            "secret_fields_redacted": snap.secretCount,
            "web_only": webOnly,
            "web_root_found": snap.webRootFound,
            "include_menus": includeMenus
        ]
        OutputGuard.attachTaintMetadata(&payload, source: "ax_tree")
        if scope.descriptor.bundleId == "com.google.Chrome" {
            payload["routing_hint"] = "Google Chrome web content detected: prefer cu_chrome(action:'tabs'|'extract_page'|'dom_snapshot'|'eval'|'upload_file') for page content and web interactions; reserve cu_observe for native Chrome UI or modal dialogs."
        }
        if let urlHint = snap.urlHint, !urlHint.isEmpty {
            payload["url_hint"] = urlHint
        }

        if mode == "ax" || mode == "both" {
            if diffMode, let prev = prevSnap, prev.windowId == snap.windowId {
                let diffLines = AXEngine.diff(before: prev, after: snap, cap: maxNodes)
                payload["diff_applied"] = true
                payload["diff_from_epoch"] = prev.epoch
                payload["ax_diff"] = diffLines
                payload["ax_diff_count"] = diffLines.count
                payload["ax_count"] = snap.nodes.count
            } else {
                payload["diff_applied"] = false
                payload["ax_lines"] = snap.nodes.prefix(maxNodes).map { $0.compactLine }
                payload["ax_count"] = min(snap.nodes.count, maxNodes)
            }
            payload["ax_truncated"] = snap.truncated || snap.nodes.count > maxNodes
            payload["ax_visited"] = snap.visitedCount
        }

        var imageBase64: String?
        var imageMime: String?

        if mode == "image" || mode == "ocr" || mode == "both" {
            var roiInWindow: WindowRect?
            if let regionArr = args["region"] as? [Any], regionArr.count == 4 {
                let nums = regionArr.compactMap { ($0 as? NSNumber)?.doubleValue }
                guard nums.count == 4 else {
                    throw CUError(.invalidParams, "region must be [x, y, width, height].")
                }
                if let sourceImageId = args["image_id"] as? String {
                    guard let prevTransform = imageTransforms[sourceImageId] else {
                        throw CUError(.staleImage, "Unknown or expired image_id '\(sourceImageId)' for zoom ROI.")
                    }
                    let imgRect = CoordinateSpace.imageRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
                    roiInWindow = try prevTransform.subROI(imageRect: imgRect)
                } else {
                    roiInWindow = CoordinateSpace.windowRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
                }
            }

            let mutTime = stateLock.withLock { lastMutationTime }
            let cap = try await capture.captureWindow(
                windowId: scope.descriptor.windowId,
                windowFrame: snap.windowFrame,
                windowEpoch: newEpoch,
                roiInWindow: roiInWindow,
                maxEdge: 1568,
                format: format,
                grid: grid,
                secretRects: snap.secretRects,
                lastMutationTime: mutTime
            )
            stateLock.withLock {
                imageTransforms[cap.imageId] = cap.transform
                sessionCapturePaths.append(cap.imagePath)
            }

            payload["image"] = [
                "image_id": cap.imageId,
                "image_path": cap.imagePath,
                "mime_type": cap.mimeType,
                "width": cap.width,
                "height": cap.height,
                "capture_source": cap.captureSource,
                "pixel_secrets_redacted": cap.redactedSecretCount,
                "transform": cap.transform.toMetadataDict()
            ]

            if mode == "ocr" || mode == "both" {
                let boxes = try capture.runOCR(cgImage: cap.cgImage)
                payload["ocr"] = boxes.map { $0.toDict() }
                payload["ocr_count"] = boxes.count
            }

            if inlineImage && (mode == "image" || mode == "both") {
                imageBase64 = cap.base64Data
                imageMime = cap.mimeType
            }
        } else if mode != "ax" {
            throw CUError(.invalidParams, "Unsupported observe mode '\(mode)'. Expected ax, image, ocr, or both.")
        }

        let d = t0.duration(to: clock.now)
        let ms = Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
        payload["os_ms"] = (ms * 1000.0).rounded() / 1000.0

        audit.record(tool: "cu_observe", windowId: scope.descriptor.windowId, bundleId: scope.descriptor.bundleId, ok: true, method: mode, targetSummary: "epoch=\(newEpoch)")
        return ToolResponse(payload: payload, imageBase64: imageBase64, imageMimeType: imageMime)
    }

    private func handleRun(_ args: [String: Any]) throws -> ToolResponse {
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()

        let includeMenus = ((args["include_menus"] as? Bool) ?? false) || ActionRunner.rawStepsTargetMenu(args["steps"])
        var initialSnap = ensureSnapshot(for: scope, includeMenus: includeMenus)
        try verifyExpectedStateHash(args["expected_state_hash"], scope: scope, beforeSnap: &initialSnap)
        var runArgs = args
        let recipeName = (args["recipe"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rName = recipeName, !rName.isEmpty,
           let stored = recipeStore.load(bundleId: scope.descriptor.bundleId, name: rName),
           !stored.demoted,
           let rawSteps = stored.steps {
            let paramDict = (args["params"] as? [String: Any]) ?? [:]
            var strParams: [String: String] = [:]
            for (k, v) in paramDict { strParams[k] = "\(v)" }
            let rendered = RecipeStore.renderSteps(rawSteps, params: strParams)
            if let encoded = try? JSONEncoder().encode(rendered),
               let jsonArr = try? JSONSerialization.jsonObject(with: encoded) {
                runArgs["steps"] = jsonArr
            }
        }

        let initialEpoch = currentEpoch()
        let res = try runner.execute(
            rawArgs: runArgs,
            windowId: scope.descriptor.windowId,
            pid: scope.descriptor.pid,
            bundleId: scope.descriptor.bundleId,
            axWindow: scope.axWindow,
            initialEpoch: initialEpoch,
            initialSnapshot: initialSnap,
            imageTransforms: imageTransforms,
            epochProvider: { [weak self] in self?.currentEpoch() ?? initialEpoch },
            epochBumper: { [weak self] in self?.bumpEpoch() ?? (initialEpoch + 1) },
            background: scopedBackground,
            webOnly: scopedWebOnly,
            includeMenus: includeMenus,
            topmostWindowProvider: liveTopmostWindowProvider(),
            isCancelled: { [weak self] in self?.isCancelRequested() ?? false }
        )
        if let rName = recipeName, !rName.isEmpty {
            if res.isError {
                recipeStore.demote(bundleId: scope.descriptor.bundleId, name: rName, reason: (res.payload["error_code"] as? String) ?? "RUN_FAILED")
            } else {
                recipeStore.recordSuccess(bundleId: scope.descriptor.bundleId, name: rName)
            }
        }
        if !res.isError, let saveName = (args["recipe_save"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !saveName.isEmpty,
           let stepsObj = runArgs["steps"],
           let sData = try? JSONSerialization.data(withJSONObject: stepsObj),
           let decodedSteps = try? JSONDecoder().decode([CompiledStep].self, from: sData) {
            try? recipeStore.save(StoredRecipe(
                name: saveName,
                bundleId: scope.descriptor.bundleId,
                kind: "cu_run",
                params: Array(((args["params"] as? [String: Any]) ?? [:]).keys).sorted(),
                steps: decodedSteps
            ))
        }
        lastSnapshot = res.finalSnapshot
        if res.hardKilled || input.watchdog.isHardKilled {
            ownedResources.pinAll(reason: "SESSION_RELEASED")
            clearScope(markHardKilled: true)
        } else if (res.payload["error_code"] as? String) == CUErrorCode.userTookOver.rawValue {
            watchdogTripped = true
            ownedResources.pinAll(reason: "USER_TOOK_OVER")
        } else if (res.payload["error_code"] as? String) == CUErrorCode.needsHuman.rawValue ||
                  (res.payload["error_code"] as? String) == CUErrorCode.confirmRequired.rawValue {
            ownedResources.pinAll(reason: (res.payload["error_code"] as? String) ?? "NEEDS_HUMAN")
        } else if (res.payload["error_code"] as? String) == CUErrorCode.focusEscapedToDeniedApp.rawValue {
            clearScope()
        }
        return ToolResponse(payload: res.payload, isError: res.isError)
    }

    private func handleClick(_ args: [String: Any]) throws -> ToolResponse {
        let clock = ContinuousClock()
        let t0 = clock.now
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()
        input.watchdog.beginExecutionWindow()
        defer { input.watchdog.endExecutionWindow() }

        let buttonRaw = ((args["button"] as? String) ?? "left").lowercased()
        guard let button = MouseButtonType(rawValue: buttonRaw) else {
            throw CUError(.invalidParams, "Invalid mouse button '\(buttonRaw)'. Expected left, right, or middle.")
        }
        let count = max(1, min(3, (args["count"] as? NSNumber)?.intValue ?? 1))
        let modList = (args["mods"] as? [String]) ?? []
        let modFlags = try KeyMap.parseModifiers(modList)
        let preferAX = (args["prefer_ax"] as? Bool) ?? true
        let dryRun = (args["dry_run"] as? Bool) ?? false

        var beforeSnap = ensureSnapshot(for: scope)
        try verifyExpectedStateHash(args["expected_state_hash"], scope: scope, beforeSnap: &beforeSnap)
        let epochBefore = currentEpoch()
        let obsSeq = eventObserver.currentSequence()

        var method = "cgevent"
        var resolvedTarget = ""

        if let ref = args["ref"] as? String {
            let (node, axEl) = try resolveRef(ref, in: beforeSnap)
            if let destructive = SecurityPolicy.destructiveActionReason(label: node.bestLabel, keyCombo: nil) {
                if !dryRun {
                    try enforceConfirmGate(
                        tool: "cu_click",
                        args: args,
                        stateBinding: "native:\(scope.descriptor.bundleId):\(beforeSnap.stateHash)",
                        reason: destructive,
                        preview: "cu_click(\(ref): \(node.bestLabel))",
                        extraDetails: ["ref": ref, "label": node.bestLabel]
                    )
                }
            }
            resolvedTarget = "\(ref) (\(node.bestLabel.isEmpty ? node.role : node.bestLabel))"

            if dryRun {
                let tier = SecurityPolicy.classifyRiskTier(tool: "cu_click", label: node.bestLabel)
                return ToolResponse(payload: [
                    "ok": true,
                    "dry_run": true,
                    "risk_tier": tier.rawValue,
                    "would_execute": "cu_click",
                    "target": resolvedTarget,
                    "method": (args["ax_action"] as? String).map { "ax_action:\($0)" } ?? (preferAX ? "ax_primary_or_cgevent" : "cgevent_at_ref")
                ])
            }

            if let requestedAction = (args["ax_action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !requestedAction.isEmpty {
                guard let executed = ax.performAction(axEl, named: requestedAction, availableActions: node.actions) else {
                    throw CUError(
                        .actionFailed,
                        "AX action '\(requestedAction)' failed or is unavailable on '\(ref)'. Advertised actions: \(node.actions.joined(separator: ", "))."
                    )
                }
                method = "ax_action:\(executed)"
                input.watchdog.markSyntheticEvent()
            } else if preferAX && button == .left && count == 1 && modFlags.isEmpty,
                      let axMethod = ax.performPrimaryAXAction(axEl, availableActions: node.actions) {
                method = axMethod
                input.watchdog.markSyntheticEvent()
            } else {
                try requireForegroundAccess(for: "cu_click CGEvent fallback")
                let liveFrame = try verifyWindowGeometryUnchanged(scope: scope, beforeSnap: beforeSnap)
                let effectiveFrame = liveFrame ?? scope.descriptor.frame
                let pt = CUSession.translatedPoint(node.frame.center, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
                try validatePointInWindow(pt, windowFrame: effectiveFrame)
                try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
                try CUSession.validatePointUnoccluded(point: pt, expectedWindowId: scope.descriptor.windowId, topmostWindowProvider: liveTopmostWindowProvider())
                try input.click(at: pt, button: button, count: count, modifiers: modFlags, restoreCursor: true)
                method = "cgevent_at_ref"
            }
        } else {
            try requireForegroundAccess(for: "cu_click pixel coordinates")
            let liveFrame = try verifyWindowGeometryUnchanged(scope: scope, beforeSnap: beforeSnap)
            let effectiveFrame = liveFrame ?? scope.descriptor.frame
            let isRelative = (args["relative"] as? Bool) == true
            let rawPt = try resolvePixelTarget(args: args, prefix: "", scope: scope, windowFrameOverride: effectiveFrame)
            let pt = isRelative ? rawPt : CUSession.translatedPoint(rawPt, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
            try validatePointInWindow(pt, windowFrame: effectiveFrame)
            resolvedTarget = "point(\(Int(pt.x.rounded())),\(Int(pt.y.rounded())))"
            try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
            try CUSession.validatePointUnoccluded(point: pt, expectedWindowId: scope.descriptor.windowId, topmostWindowProvider: liveTopmostWindowProvider())
            try input.click(at: pt, button: button, count: count, modifiers: modFlags, restoreCursor: true)
            method = isRelative ? "cgevent_relative" : "cgevent_pixel"
        }

        let obsWait = waitViaObserver(since: obsSeq, timeoutMs: 12)
        return try finalizeMutation(
            tool: "cu_click",
            scope: scope,
            beforeSnap: beforeSnap,
            epochBefore: epochBefore,
            method: method,
            resolvedTarget: resolvedTarget,
            startedAt: t0,
            obsWait: obsWait
        )
    }

    private func handleType(_ args: [String: Any]) throws -> ToolResponse {
        let clock = ContinuousClock()
        let t0 = clock.now
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()
        input.watchdog.beginExecutionWindow()
        defer { input.watchdog.endExecutionWindow() }

        guard let text = args["text"] as? String else {
            throw CUError(.invalidParams, "cu_type requires 'text'.")
        }
        let mode = ((args["mode"] as? String) ?? "auto").lowercased()
        let clearFirst = (args["clear_first"] as? Bool) ?? false

        var beforeSnap = ensureSnapshot(for: scope)
        try verifyExpectedStateHash(args["expected_state_hash"], scope: scope, beforeSnap: &beforeSnap)
        let epochBefore = currentEpoch()
        let obsSeq = eventObserver.currentSequence()

        var targetNode: AXNodeInfo?
        var targetAX: AXUIElement?
        if let ref = args["ref"] as? String {
            let resolved = try resolveRef(ref, in: beforeSnap)
            targetNode = resolved.node
            targetAX = resolved.el
        } else if let fRef = beforeSnap.focusRef, let resolved = try? resolveRef(fRef, in: beforeSnap) {
            targetNode = resolved.node
            targetAX = resolved.el
        }

        if let node = targetNode, node.isSecret {
            throw CUError(
                .secretFieldBlocked,
                "Refusing to type into secret/password element \(node.ref) (\(node.bestLabel)). Ask the human to enter credentials directly.",
                details: ["ref": node.ref]
            )
        }

        let isBg = scopedBackground
        try InputEngine.validateTypeMode(mode, background: isBg)
        let dryRun = (args["dry_run"] as? Bool) ?? false
        if dryRun {
            let resolvedDry = targetNode.map { "\($0.ref) (\($0.bestLabel.isEmpty ? $0.role : $0.bestLabel))" } ?? "focused_window"
            return ToolResponse(payload: [
                "ok": true,
                "dry_run": true,
                "risk_tier": SecurityPolicy.ActionRiskTier.change.rawValue,
                "would_execute": "cu_type",
                "target": resolvedDry,
                "char_count": text.count,
                "mode": mode
            ])
        }
        if !isBg {
            try foregroundLock.acquire()
        }

        let resolvedTarget = targetNode.map { "\($0.ref) (\($0.bestLabel.isEmpty ? $0.role : $0.bestLabel))" } ?? "focused_window"
        var method = mode

        var bgFocused = false
        if isBg {
            if let el = targetAX {
                bgFocused = ax.performFocus(el) || ax.isElementFocused(el)
            }
        } else if let node = targetNode, let el = targetAX {
            let focused = ax.performFocus(el)
            if !focused && node.frame.width >= 4 && node.frame.height >= 4 {
                try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
                try input.click(at: node.frame.center, button: .left, count: 1, modifiers: [], restoreCursor: true)
            } else {
                try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
            }
        } else {
            try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
        }

        // In auto mode, try verified AXSetValue atomically first even when clear_first is true.
        var usedAutoSetValue = false
        if mode == "auto", let el = targetAX {
            var settable = DarwinBoolean(false)
            if AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue {
                if ax.performSetValue(el, text: text),
                   let currentVal = ax.readValue(el), currentVal == text {
                    usedAutoSetValue = true
                    method = "ax_set_value"
                }
            }
        }

        if !usedAutoSetValue && clearFirst {
            if isBg {
                guard bgFocused else {
                    throw CUError(.actionFailed, "Background clear_first refused: target element did not accept AX focus.")
                }
                try input.sendKeyComboBackground(pid: scope.descriptor.pid, combo: "cmd+a")
                usleep(12_000)
                try input.sendKeyComboBackground(pid: scope.descriptor.pid, combo: "delete")
                usleep(12_000)
            } else {
                try input.pressKeyCombo("cmd+a")
                usleep(12_000)
                try input.pressKeyCombo("delete")
                usleep(12_000)
            }
        }

        if !usedAutoSetValue {
            switch mode {
            case "set_value":
                guard let el = targetAX else {
                    throw CUError(.invalidParams, "mode='set_value' requires a valid 'ref' (or focused AX element).")
                }
                guard ax.performSetValue(el, text: text) else {
                    throw CUError(.actionFailed, "AXSetValue failed on \(resolvedTarget).")
                }
                method = "ax_set_value"
            case "keys":
                if isBg {
                    try input.typeUnicodeTextBackground(pid: scope.descriptor.pid, text)
                    method = "post_to_pid_keys"
                } else {
                    try input.typeUnicodeText(text)
                    method = "cgevent_keys"
                }
            case "paste":
                try input.pasteTextPreservingClipboard(text)
                method = "paste_clipboard_restored"
            case "auto":
                if isBg {
                    try input.typeUnicodeTextBackground(pid: scope.descriptor.pid, text)
                    method = "post_to_pid_keys"
                } else {
                    let needsPaste = text.count > 48 || text.contains("\n") || !text.unicodeScalars.allSatisfy({ $0.isASCII })
                    if needsPaste {
                        try input.pasteTextPreservingClipboard(text)
                        method = "paste_clipboard_restored"
                    } else {
                        try input.typeUnicodeText(text)
                        method = "cgevent_keys"
                    }
                }
            default:
                throw CUError(.invalidParams, "Invalid type mode '\(mode)'. Expected auto, set_value, keys, or paste.")
            }
        }

        let obsWait = waitViaObserver(since: obsSeq, timeoutMs: 15)
        return try finalizeMutation(
            tool: "cu_type",
            scope: scope,
            beforeSnap: beforeSnap,
            epochBefore: epochBefore,
            method: method,
            resolvedTarget: resolvedTarget,
            startedAt: t0,
            obsWait: obsWait,
            auditExtra: ["char_count": text.count]
        )
    }

    private func handleKey(_ args: [String: Any]) throws -> ToolResponse {
        let clock = ContinuousClock()
        let t0 = clock.now
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()
        input.watchdog.beginExecutionWindow()
        defer { input.watchdog.endExecutionWindow() }

        guard let combo = args["combo"] as? String, !combo.isEmpty else {
            throw CUError(.invalidParams, "cu_key requires 'combo' (e.g. 'cmd+s', 'return', 'escape').")
        }
        let repeatCount = max(1, min(20, (args["repeat"] as? NSNumber)?.intValue ?? 1))
        var beforeSnap = ensureSnapshot(for: scope)
        try verifyExpectedStateHash(args["expected_state_hash"], scope: scope, beforeSnap: &beforeSnap)

        if let destructive = SecurityPolicy.destructiveActionReason(label: nil, keyCombo: combo) {
            if !((args["dry_run"] as? Bool) ?? false) {
                try enforceConfirmGate(
                    tool: "cu_key",
                    args: args,
                    stateBinding: "native:\(scope.descriptor.bundleId):\(beforeSnap.stateHash)",
                    reason: destructive,
                    preview: "cu_key(\(combo) x\(repeatCount))",
                    extraDetails: ["combo": combo]
                )
            }
        }
        let dryRun = (args["dry_run"] as? Bool) ?? false
        if dryRun {
            return ToolResponse(payload: [
                "ok": true,
                "dry_run": true,
                "risk_tier": SecurityPolicy.classifyRiskTier(tool: "cu_key", keyCombo: combo).rawValue,
                "would_execute": "cu_key",
                "combo": combo,
                "repeat": repeatCount
            ])
        }

        let epochBefore = currentEpoch()
        let obsSeq = eventObserver.currentSequence()

        let method: String
        if scopedBackground {
            try input.sendKeyComboBackground(pid: scope.descriptor.pid, combo: combo, repeatCount: repeatCount)
            method = "post_to_pid_key"
        } else {
            try foregroundLock.acquire()
            try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
            try input.pressKeyCombo(combo, repeatCount: repeatCount)
            method = "cgevent_key"
        }

        let obsWait = waitViaObserver(since: obsSeq, timeoutMs: 12)
        return try finalizeMutation(
            tool: "cu_key",
            scope: scope,
            beforeSnap: beforeSnap,
            epochBefore: epochBefore,
            method: method,
            resolvedTarget: "\(combo) x\(repeatCount)",
            startedAt: t0,
            obsWait: obsWait
        )
    }

    private func handleScroll(_ args: [String: Any]) throws -> ToolResponse {
        let clock = ContinuousClock()
        let t0 = clock.now
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()
        input.watchdog.beginExecutionWindow()
        defer { input.watchdog.endExecutionWindow() }

        let dx = Int32((args["dx"] as? NSNumber)?.intValue ?? 0)
        let dy = Int32((args["dy"] as? NSNumber)?.intValue ?? -240)
        let beforeSnap = ensureSnapshot(for: scope)
        let epochBefore = currentEpoch()
        let obsSeq = eventObserver.currentSequence()

        let liveFrame = try verifyWindowGeometryUnchanged(scope: scope, beforeSnap: beforeSnap)
        let effectiveFrame = liveFrame ?? scope.descriptor.frame

        let point: GlobalPoint
        let targetDesc: String
        if let ref = args["ref"] as? String {
            let (node, _) = try resolveRef(ref, in: beforeSnap)
            point = CUSession.translatedPoint(node.frame.center, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
            targetDesc = "\(ref) center"
        } else if args["image_id"] != nil || ((args["relative"] as? Bool) == true) {
            let isRelative = (args["relative"] as? Bool) == true
            let rawPt = try resolvePixelTarget(args: args, prefix: "", scope: scope, windowFrameOverride: effectiveFrame)
            point = isRelative ? rawPt : CUSession.translatedPoint(rawPt, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
            targetDesc = isRelative ? "relative_point" : "image_point"
        } else if let xNum = args["x"] as? NSNumber, let yNum = args["y"] as? NSNumber {
            point = CoordinateSpace.globalPoint(x: xNum.doubleValue, y: yNum.doubleValue)
            targetDesc = "global_point(\(Int(point.x)),\(Int(point.y)))"
        } else {
            point = effectiveFrame.center
            targetDesc = "window_center"
        }

        try validatePointInWindow(point, windowFrame: effectiveFrame)
        let method: String
        if scopedBackground {
            try input.scrollBackground(pid: scope.descriptor.pid, dx: dx, dy: dy, at: point)
            method = "post_to_pid_scroll"
        } else {
            try foregroundLock.acquire()
            try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
            try input.scroll(at: point, dx: dx, dy: dy, restoreCursor: true)
            method = "cgevent_scroll"
        }

        let obsWait = waitViaObserver(since: obsSeq, timeoutMs: 12)
        return try finalizeMutation(
            tool: "cu_scroll",
            scope: scope,
            beforeSnap: beforeSnap,
            epochBefore: epochBefore,
            method: method,
            resolvedTarget: "\(targetDesc) dx=\(dx) dy=\(dy)",
            startedAt: t0,
            obsWait: obsWait
        )
    }

    private func handleDrag(_ args: [String: Any]) throws -> ToolResponse {
        let clock = ContinuousClock()
        let t0 = clock.now
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()
        input.watchdog.beginExecutionWindow()
        defer { input.watchdog.endExecutionWindow() }

        let durationMs = (args["duration_ms"] as? NSNumber)?.intValue ?? 200
        var beforeSnap = ensureSnapshot(for: scope)
        try verifyExpectedStateHash(args["expected_state_hash"], scope: scope, beforeSnap: &beforeSnap)
        let epochBefore = currentEpoch()
        let obsSeq = eventObserver.currentSequence()

        try requireForegroundAccess(for: "cu_drag")
        let liveFrame = try verifyWindowGeometryUnchanged(scope: scope, beforeSnap: beforeSnap)
        let effectiveFrame = liveFrame ?? scope.descriptor.frame
        let isRelative = (args["relative"] as? Bool) == true

        let fromPt: GlobalPoint
        if let ref = args["from_ref"] as? String {
            let rawPt = try resolveRef(ref, in: beforeSnap).node.frame.center
            fromPt = CUSession.translatedPoint(rawPt, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
        } else {
            let rawPt = try resolvePixelTarget(args: args, prefix: "from_", scope: scope, windowFrameOverride: effectiveFrame)
            fromPt = isRelative ? rawPt : CUSession.translatedPoint(rawPt, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
        }

        let toPt: GlobalPoint
        if let ref = args["to_ref"] as? String {
            let rawPt = try resolveRef(ref, in: beforeSnap).node.frame.center
            toPt = CUSession.translatedPoint(rawPt, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
        } else {
            let rawPt = try resolvePixelTarget(args: args, prefix: "to_", scope: scope, windowFrameOverride: effectiveFrame)
            toPt = isRelative ? rawPt : CUSession.translatedPoint(rawPt, snapshotWindowFrame: beforeSnap.windowFrame, liveWindowFrame: liveFrame)
        }

        try validatePointInWindow(fromPt, windowFrame: effectiveFrame)
        try validatePointInWindow(toPt, windowFrame: effectiveFrame)

        try input.ensureFocusedForHID(pid: scope.descriptor.pid, axWindow: scope.axWindow)
        try CUSession.validatePointUnoccluded(point: fromPt, expectedWindowId: scope.descriptor.windowId, topmostWindowProvider: liveTopmostWindowProvider())
        try input.drag(from: fromPt, to: toPt, durationMs: durationMs, restoreCursor: true)

        let obsWait = waitViaObserver(since: obsSeq, timeoutMs: 15)
        return try finalizeMutation(
            tool: "cu_drag",
            scope: scope,
            beforeSnap: beforeSnap,
            epochBefore: epochBefore,
            method: "cgevent_drag",
            resolvedTarget: "(\(Int(fromPt.x)),\(Int(fromPt.y)))->(\(Int(toPt.x)),\(Int(toPt.y)))",
            startedAt: t0,
            obsWait: obsWait
        )
    }

    private func handleWait(_ args: [String: Any]) async throws -> ToolResponse {
        let scope = try requireActiveScope()
        let textMatch = (args["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let refExists = args["ref_exists"] as? String
        let refGone = args["ref_gone"] as? String
        let titleContains = (args["window_title_contains"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let idleMs = (args["idle_ms"] as? NSNumber)?.intValue
        let timeoutMs = max(50, min(30_000, (args["timeout_ms"] as? NSNumber)?.intValue ?? 5000))
        let pollMs = max(25, min(1000, (args["poll_ms"] as? NSNumber)?.intValue ?? 50))

        guard textMatch != nil || refExists != nil || refGone != nil || titleContains != nil || idleMs != nil else {
            throw CUError(.invalidParams, "cu_wait requires at least one predicate: text, ref_exists, ref_gone, window_title_contains, or idle_ms.")
        }

        let initialWaitSnap = lastSnapshot
        let refExistsIdentity = refExists.flatMap { AXEngine.resolveRefIdentity($0, in: initialWaitSnap) }
        let refGoneIdentity = refGone.flatMap { AXEngine.resolveRefIdentity($0, in: initialWaitSnap) }

        let start = Date()
        let deadline = start.addingTimeInterval(Double(timeoutMs) / 1000.0)
        var lastIdleDiffSnap: AXSnapshot?
        var idleSince: Date?

        let isBrowser = AXEngine.isBrowserOrElectron(scope.descriptor.bundleId)
        while true {
            try checkCancelled()
            try input.watchdog.checkForUserTakeover()
            let seqBefore = eventObserver.currentSequence()
            let newEpoch = bumpEpoch()
            let snap = ax.captureSnapshot(
                windowId: scope.descriptor.windowId,
                pid: scope.descriptor.pid,
                axWindow: scope.axWindow,
                epoch: newEpoch,
                maxNodes: 200,
                webOnly: scopedWebOnly,
                isBrowser: isBrowser
            )
            lastSnapshot = snap

            var satisfied = true
            var matchedDetail: String?

            if let t = textMatch, !t.isEmpty {
                if AXEngine.snapshotContainsText(t, in: snap) {
                    matchedDetail = snap.nodes.first(where: {
                        $0.title.localizedCaseInsensitiveContains(t) ||
                        $0.descriptionText.localizedCaseInsensitiveContains(t) ||
                        (!$0.isSecret && $0.valueText.localizedCaseInsensitiveContains(t))
                    })?.compactLine ?? t
                } else {
                    satisfied = false
                }
            }

            if satisfied, let r = refExists, !r.isEmpty {
                if !AXEngine.snapshotContainsIdentity(refExistsIdentity, refFallback: r, in: snap) {
                    satisfied = false
                }
            }

            if satisfied, let r = refGone, !r.isEmpty {
                if AXEngine.snapshotContainsIdentity(refGoneIdentity, refFallback: r, in: snap) {
                    satisfied = false
                }
            }

            if satisfied, let tc = titleContains, !tc.isEmpty {
                if !snap.windowTitle.lowercased().contains(tc.lowercased()) {
                    satisfied = false
                }
            }

            if satisfied, let reqIdle = idleMs {
                if let prev = lastIdleDiffSnap {
                    let changes = AXEngine.diff(before: prev, after: snap, cap: 5)
                    if changes.isEmpty {
                        if let since = idleSince {
                            if Date().timeIntervalSince(since) * 1000.0 >= Double(reqIdle) {
                                matchedDetail = "idle>=\(reqIdle)ms"
                            } else {
                                satisfied = false
                            }
                        } else {
                            idleSince = Date()
                            satisfied = false
                        }
                    } else {
                        idleSince = nil
                        satisfied = false
                    }
                } else {
                    satisfied = false
                }
                lastIdleDiffSnap = snap
            }

            let elapsedMs = Int(Date().timeIntervalSince(start) * 1000.0)
            if satisfied {
                audit.record(tool: "cu_wait", windowId: scope.descriptor.windowId, bundleId: scope.descriptor.bundleId, ok: true, method: "wait", targetSummary: "elapsed=\(elapsedMs)ms")
                return ToolResponse(payload: [
                    "ok": true,
                    "satisfied": true,
                    "elapsed_ms": elapsedMs,
                    "epoch": newEpoch,
                    "window_title": snap.windowTitle,
                    "matched": matchedDetail as Any
                ])
            }

            if Date() >= deadline {
                return ToolResponse(payload: [
                    "ok": true,
                    "satisfied": false,
                    "elapsed_ms": elapsedMs,
                    "epoch": newEpoch,
                    "window_title": snap.windowTitle
                ])
            }

            if eventObserver.isRunning {
                _ = eventObserver.waitForNotification(since: seqBefore, timeoutMs: pollMs)
            } else {
                try? await Task.sleep(nanoseconds: UInt64(pollMs) * 1_000_000)
            }
        }
    }

    private static let finalSystemActions: Set<String> = [
        "log_out", "restart", "shut_down", "sleep_now", "erase"
    ]

    private static let knownSystemActions: Set<String> = [
        "volume_get", "volume_up", "volume_down", "volume_set", "mute_toggle",
        "dark_mode_get", "dark_mode_toggle", "dark_mode_set",
        "play_pause", "next_track", "previous_track",
        "log_out", "restart", "shut_down", "sleep_now", "erase"
    ]

    public static func runOsascriptSimple(_ script: String, timeoutSec: TimeInterval = 4.0) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let doneSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in doneSem.signal() }

        var outData = Data()
        var errData = Data()
        let drainGroup = DispatchGroup()
        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            drainGroup.leave()
        }
        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            drainGroup.leave()
        }

        try proc.run()
        let waitRes = doneSem.wait(timeout: .now() + timeoutSec)
        if waitRes == .timedOut {
            proc.terminate()
            if doneSem.wait(timeout: .now() + 0.2) == .timedOut && proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                _ = doneSem.wait(timeout: .now() + 0.2)
            }
            _ = drainGroup.wait(timeout: .now() + 0.5)
            throw CUError(
                .actionFailed,
                "cu_system osascript timed out after \(timeoutSec)s (a macOS Automation prompt may be waiting or System Events is unresponsive)."
            )
        }
        drainGroup.wait()
        guard proc.terminationStatus == 0 else {
            let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "osascript error"
            throw CUError(.actionFailed, "cu_system command failed: \(errMsg)")
        }
        return String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func postMediaKey(keyType: Int32) throws {
        // NX_KEYTYPE_PLAY = 16, NX_KEYTYPE_NEXT = 17, NX_KEYTYPE_PREVIOUS = 18
        for isDown in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: isDown ? 0x0a00 : 0x0b00)
            let data1 = Int((keyType << 16) | (isDown ? 0x0a00 : 0x0b00))
            guard let nsEvent = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            ), let cgEvent = nsEvent.cgEvent else {
                throw CUError(.actionFailed, "Failed to allocate macOS media key event.")
            }
            cgEvent.setIntegerValueField(.eventSourceUserData, value: input.watchdog.sessionSyntheticTag)
            input.watchdog.markSyntheticEvent()
            cgEvent.post(tap: .cghidEventTap)
            if isDown { usleep(10_000) }
        }
    }

    private static func parseVolumeValue(_ raw: Any?) throws -> Int {
        if let str = raw as? String, let v = Int(str.trimmingCharacters(in: .whitespacesAndNewlines)), (0...100).contains(v) {
            return v
        }
        if let num = raw as? NSNumber,
           CFGetTypeID(num) != CFBooleanGetTypeID(),
           floor(num.doubleValue) == num.doubleValue {
            let v = num.intValue
            if (0...100).contains(v) {
                return v
            }
        }
        throw CUError(.invalidParams, "volume_set requires 'value' integer (or numeric string) in 0..100.")
    }

    private static func parseDarkModeValue(_ raw: Any?) throws -> Bool {
        if let b = raw as? Bool { return b }
        if let str = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if str == "on" || str == "true" { return true }
            if str == "off" || str == "false" { return false }
        }
        throw CUError(.invalidParams, "dark_mode_set requires value 'on' or 'off'.")
    }

    private func handleSystem(_ args: [String: Any]) throws -> ToolResponse {
        try checkKillLatch(for: "cu_system")
        guard let action = (args["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !action.isEmpty else {
            throw CUError(.invalidParams, "cu_system requires 'action'.")
        }
        let dryRun = (args["dry_run"] as? Bool) ?? false

        guard CUSession.knownSystemActions.contains(action) else {
            throw CUError(.invalidParams, "Unsupported cu_system action '\(action)'.")
        }

        if CUSession.finalSystemActions.contains(action) {
            if dryRun {
                return ToolResponse(payload: [
                    "ok": true,
                    "dry_run": true,
                    "action": action,
                    "risk_tier": SecurityPolicy.ActionRiskTier.final.rawValue,
                    "would_block": true,
                    "block_code": CUErrorCode.confirmRequired.rawValue
                ])
            }
            if let rawToken = (args["confirm_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawToken.isEmpty {
                _ = try approvalStore.consumeIfValid(
                    token: rawToken,
                    tool: "cu_system",
                    args: args,
                    stateBinding: "system:\(action)"
                )
                throw CUError(
                    .confirmRequired,
                    "System action '\(action)' is classified as final-tier (irreversible or ends your session) and must be performed manually by the human.",
                    details: ["action": action, "risk_tier": SecurityPolicy.ActionRiskTier.final.rawValue, "manual_only": true]
                )
            }
            let rec = try approvalStore.issuePending(
                tool: "cu_system",
                args: args,
                stateBinding: "system:\(action)",
                reason: "System action '\(action)' is final-tier.",
                preview: "cu_system(\(action))"
            )
            throw CUError(
                .confirmRequired,
                "System action '\(action)' is classified as final-tier (irreversible or ends your session) and requires explicit human approval.",
                details: [
                    "action": action,
                    "risk_tier": SecurityPolicy.ActionRiskTier.final.rawValue,
                    "approval_id": rec.approvalId,
                    "approval_expires_at": rec.expiresAt,
                    "approval_command": "agy-cu --cli approve \(rec.approvalId)"
                ]
            )
        }

        var validatedVolume: Int?
        var validatedDarkMode: Bool?
        if action == "volume_set" {
            validatedVolume = try CUSession.parseVolumeValue(args["value"])
        } else if action == "dark_mode_set" {
            validatedDarkMode = try CUSession.parseDarkModeValue(args["value"])
        }

        let isLook = (action == "volume_get" || action == "dark_mode_get")
        let tier: SecurityPolicy.ActionRiskTier = isLook ? .look : .change

        if dryRun {
            return ToolResponse(payload: [
                "ok": true,
                "dry_run": true,
                "action": action,
                "risk_tier": tier.rawValue
            ])
        }

        var resultText = ""
        switch action {
        case "volume_get":
            resultText = try CUSession.runOsascriptSimple("output volume of (get volume settings)")
        case "volume_up":
            resultText = try CUSession.runOsascriptSimple("set v to (output volume of (get volume settings)) + 10\nif v > 100 then set v to 100\nset volume output volume v\nreturn v")
        case "volume_down":
            resultText = try CUSession.runOsascriptSimple("set v to (output volume of (get volume settings)) - 10\nif v < 0 then set v to 0\nset volume output volume v\nreturn v")
        case "volume_set":
            let v = validatedVolume!
            resultText = try CUSession.runOsascriptSimple("set volume output volume \(v)\nreturn \(v)")
        case "mute_toggle":
            resultText = try CUSession.runOsascriptSimple("set m to output muted of (get volume settings)\nset volume output muted (not m)\nreturn (not m)")
        case "dark_mode_get":
            resultText = try CUSession.runOsascriptSimple("tell application \"System Events\" to tell appearance preferences to return dark mode")
        case "dark_mode_toggle":
            resultText = try CUSession.runOsascriptSimple("tell application \"System Events\" to tell appearance preferences\nset dark mode to not dark mode\nreturn dark mode\nend tell")
        case "dark_mode_set":
            let b = validatedDarkMode! ? "true" : "false"
            resultText = try CUSession.runOsascriptSimple("tell application \"System Events\" to tell appearance preferences\nset dark mode to \(b)\nreturn dark mode\nend tell")
        case "play_pause":
            try postMediaKey(keyType: 16)
            resultText = "media_play_pause_sent"
        case "next_track":
            try postMediaKey(keyType: 17)
            resultText = "media_next_sent"
        case "previous_track":
            try postMediaKey(keyType: 18)
            resultText = "media_previous_sent"
        default:
            throw CUError(.invalidParams, "Unsupported cu_system action '\(action)'.")
        }

        audit.record(tool: "cu_system", windowId: nil, bundleId: "com.apple.system", ok: true, method: action, targetSummary: tier.rawValue)
        return ToolResponse(payload: [
            "ok": true,
            "action": action,
            "risk_tier": tier.rawValue,
            "value": resultText
        ])
    }

    private func handleScript(_ args: [String: Any]) throws -> ToolResponse {
        guard let code = args["code"] as? String else {
            throw CUError(.invalidParams, "cu_script requires 'code' string.")
        }
        let timeoutMs = (args["timeout_ms"] as? NSNumber)?.intValue ?? 15_000
        let maxCalls = (args["max_calls"] as? NSNumber)?.intValue ?? 64
        let resetBefore = (args["reset"] as? Bool) ?? false

        var result = try scriptEngine.execute(
            code: code,
            timeoutMs: timeoutMs,
            maxCalls: maxCalls,
            resetBefore: resetBefore
        )
        if let retStr = result["result"] as? String {
            let tr = OutputGuard.truncateIfNeeded(retStr, label: "script-result")
            if tr.truncated {
                result["result"] = tr.text
                result["truncated"] = true
                result["total_bytes"] = tr.totalBytes
                if let fp = tr.fullPath { result["full_output_path"] = fp }
            }
        }
        audit.record(
            tool: "cu_script",
            windowId: scopedWindowId,
            bundleId: scopedBundleId,
            ok: true,
            method: "jsc",
            targetSummary: "calls=\(result["calls_executed"] ?? 0)"
        )
        return ToolResponse(payload: result)
    }

    private func handleRelease(_ args: [String: Any]) async throws -> ToolResponse {
        input.releaseAllHeldInputs()
        scriptEngine.reset()
        let reason = (args["reason"] as? String) ?? "session_complete"
        let closeChrome = (args["close_chrome"] as? Bool) ?? true
        let closeAppsParam = args["close_apps"] as? Bool

        let (wid, bid, wasHardKilled, pathsToDelete) = stateLock.withLock {
            (scopedWindowId, scopedBundleId, sessionReleasedByHardKill || input.watchdog.isHardKilled, sessionCapturePaths)
        }
        let deletedCount = pathsToDelete.count
        StoragePaths.deleteFiles(pathsToDelete)

        var closedTabIds: [Int] = []
        var skippedTabs: [[String: Any]] = []
        var closedApps: [[String: Any]] = []
        var closedWindowIds: [Int] = []
        var skippedApps: [[String: Any]] = []

        if wasHardKilled {
            for t in ownedResources.allOwnedChromeTabs() {
                skippedTabs.append(["tab_id": t.tabId, "url": t.lastAgentURL, "reason": "session_hard_killed"])
            }
            for a in ownedResources.allOwnedApps() {
                skippedApps.append(["bundle_id": a.bundleId, "pid": Int(a.pid), "reason": "session_hard_killed"])
            }
        } else {
            if closeChrome {
                let allTabs = ownedResources.allOwnedChromeTabs()
                let toClose = allTabs.filter { $0.ephemeral && $0.pinnedReason == nil }
                for t in allTabs where !t.ephemeral || t.pinnedReason != nil {
                    skippedTabs.append([
                        "tab_id": t.tabId,
                        "url": t.lastAgentURL,
                        "reason": t.pinnedReason ?? "keep_open"
                    ])
                }
                if !toClose.isEmpty {
                    let batch = toClose.map {
                        (
                            tabId: $0.tabId,
                            expectedHost: ChromeBridge.expectedHostForClose(initialURL: $0.initialURL, lastAgentURL: $0.lastAgentURL),
                            checkUserViewing: CUSession.shouldCheckUserViewing(openedInForeground: $0.openedInForeground, implicitCleanup: false)
                        )
                    }
                    let batchResults = chromeCleanupLock.withLock {
                        try? chromeBridge.closeOwnedTabsBatch(batch, timeoutSec: 2.5)
                    }
                    if let results = batchResults {
                        for res in results {
                            switch res.status {
                            case "CLOSED", "ALREADY_CLOSED":
                                ownedResources.removeChromeTab(tabId: res.tabId)
                                journal.recordTabClosed(tabId: res.tabId)
                                closedTabIds.append(res.tabId)
                            case "SKIPPED_USER_VIEWING":
                                ownedResources.pinChromeTab(tabId: res.tabId, reason: "user_viewing")
                                journal.recordTabPinned(tabId: res.tabId, reason: "user_viewing")
                                skippedTabs.append(["tab_id": res.tabId, "url": res.url, "reason": "user_viewing"])
                            case "SKIPPED_USER_NAVIGATED":
                                ownedResources.pinChromeTab(tabId: res.tabId, reason: "user_navigated")
                                journal.recordTabPinned(tabId: res.tabId, reason: "user_navigated")
                                skippedTabs.append(["tab_id": res.tabId, "url": res.url, "reason": "user_navigated"])
                            default:
                                ownedResources.pinChromeTab(tabId: res.tabId, reason: "close_blocked")
                                journal.recordTabPinned(tabId: res.tabId, reason: "close_blocked")
                                skippedTabs.append(["tab_id": res.tabId, "url": res.url, "reason": "close_blocked"])
                            }
                        }
                    } else {
                        for t in toClose {
                            skippedTabs.append(["tab_id": t.tabId, "url": t.lastAgentURL, "reason": "chrome_unavailable"])
                        }
                    }
                }
            } else {
                for t in ownedResources.allOwnedChromeTabs() {
                    skippedTabs.append(["tab_id": t.tabId, "url": t.lastAgentURL, "reason": "close_chrome_false"])
                }
            }

            if closeAppsParam != false {
                let ephemeralOnly = (closeAppsParam == nil)
                let candidates = ownedResources.unpinnedApps(ephemeralOnly: ephemeralOnly)
                for rec in candidates {
                    do {
                        let res = try await closeAppSafely(
                            bundleId: rec.bundleId,
                            pid: rec.pid,
                            windowId: nil,
                            scopeMode: "auto",
                            allowUnowned: false
                        )
                        if (res["closed_app"] as? Bool) == true {
                            closedApps.append(["bundle_id": rec.bundleId, "pid": Int(rec.pid)])
                        }
                        if let wids = res["closed_window_ids"] as? [Int] {
                            closedWindowIds.append(contentsOf: wids)
                        }
                        if (res["closed_app"] as? Bool) != true && ((res["closed_window_ids"] as? [Int])?.isEmpty ?? true) {
                            skippedApps.append([
                                "bundle_id": rec.bundleId,
                                "pid": Int(rec.pid),
                                "reason": (res["reason"] as? String) ?? "kept_open"
                            ])
                        }
                    } catch let err as CUError {
                        skippedApps.append([
                            "bundle_id": rec.bundleId,
                            "pid": Int(rec.pid),
                            "reason": err.code.rawValue.lowercased(),
                            "message": err.message
                        ])
                    }
                }
            }
        }

        clearScope(markHardKilled: false)
        audit.record(tool: "cu_release", windowId: wid, bundleId: bid, ok: true, method: "release", targetSummary: reason)
        return ToolResponse(payload: [
            "ok": true,
            "released": true,
            "reason": reason,
            "deleted_captures": deletedCount,
            "closed_tab_ids": closedTabIds,
            "skipped_tabs": skippedTabs,
            "closed_apps": closedApps,
            "closed_window_ids": closedWindowIds,
            "skipped_apps": skippedApps
        ])
    }

    // MARK: - Internal Invariants & Helpers

    private func checkKillLatch(for actionName: String) throws {
        if sessionReleasedByHardKill || input.watchdog.isHardKilled {
            ownedResources.pinAll(reason: "SESSION_RELEASED")
            clearScope(markHardKilled: true)
            throw CUError(
                .sessionReleased,
                "Session was released by double-Escape hard kill (\(actionName) blocked). Call cu_release or cu_scope to start a new session."
            )
        }
        try input.watchdog.checkForUserTakeover()
    }

    /// Deterministic ownership check for `cu_apps(close)` before closing windows or terminating an app.
    public static func verifyAppCloseOwnership(
        record: OwnedAppRecord?,
        windowId: CGWindowID?,
        scopeMode: String,
        allowUnowned: Bool,
        liveWindowIds: Set<CGWindowID>,
        resolvedLabel: String
    ) throws -> (targetWinIds: [CGWindowID], unownedWinIds: Set<CGWindowID>, shouldCloseWindowOnly: Bool) {
        let ownedIds = record?.ownedWindowIds ?? []
        let unownedWinIds = liveWindowIds.subtracting(ownedIds)

        if !allowUnowned {
            guard let rec = record else {
                throw CUError(
                    .outOfScope,
                    "App/window '\(resolvedLabel)' was not opened by this session. Pass allow_unowned: true to close it explicitly."
                )
            }
            if let wid = windowId {
                guard rec.ownedWindowIds.contains(wid) && !rec.preExistingWindowIds.contains(wid) else {
                    throw CUError(
                        .outOfScope,
                        "Window \(wid) of '\(resolvedLabel)' was not opened by this session. Pass allow_unowned: true to close it explicitly."
                    )
                }
            } else if scopeMode == "app" && (rec.wasAlreadyRunning || !unownedWinIds.isEmpty) {
                throw CUError(
                    .outOfScope,
                    "App '\(resolvedLabel)' was already running before this session or has user-opened windows. Use scope:'window' or pass allow_unowned: true to quit the whole app."
                )
            }
        }

        let targetWinIds: [CGWindowID] = {
            if let wid = windowId { return [wid] }
            if let rec = record { return Array(rec.ownedWindowIds).filter { liveWindowIds.contains($0) }.sorted() }
            return Array(liveWindowIds).sorted()
        }()

        let shouldCloseWindowOnly: Bool = {
            if scopeMode == "window" || windowId != nil { return true }
            if scopeMode == "app" { return false }
            if let rec = record {
                return rec.wasAlreadyRunning || !unownedWinIds.isEmpty
            }
            return false
        }()

        return (targetWinIds, unownedWinIds, shouldCloseWindowOnly)
    }

    private func closeAppSafely(
        bundleId: String?,
        pid: pid_t?,
        windowId: CGWindowID?,
        scopeMode: String,
        allowUnowned: Bool
    ) async throws -> [String: Any] {
        var record: OwnedAppRecord? = nil
        if let wid = windowId {
            record = ownedResources.ownedApp(containingWindowId: wid)
        }
        if record == nil, let pid {
            record = ownedResources.ownedApp(pid: pid)
        }
        if record == nil, let bid = bundleId, !bid.isEmpty {
            record = ownedResources.ownedApp(bundleId: bid)
        }

        var resolvedLookupPid = pid
        if resolvedLookupPid == nil, record == nil, let wid = windowId, allowUnowned {
            resolvedLookupPid = ax.listWindows(policy: policy, filterPid: nil).first(where: { $0.windowId == wid })?.pid
        }

        let targetApp: NSRunningApplication? = {
            if let pid = resolvedLookupPid {
                return NSRunningApplication(processIdentifier: pid)
            }
            if let rec = record {
                return NSRunningApplication(processIdentifier: rec.pid)
            }
            if let bid = bundleId, !bid.isEmpty {
                return NSRunningApplication.runningApplications(withBundleIdentifier: bid).first(where: { !$0.isTerminated })
            }
            return nil
        }()

        let resolvedBundleId = targetApp?.bundleIdentifier ?? record?.bundleId ?? bundleId ?? ""
        let resolvedName = targetApp?.localizedName ?? record?.appName ?? resolvedBundleId
        let resolvedPid = targetApp?.processIdentifier ?? record?.pid ?? resolvedLookupPid ?? 0
        let resolvedLabel = resolvedBundleId.isEmpty ? "pid=\(resolvedPid)" : resolvedBundleId
        let exePath = resolvedPid > 0 ? SecurityPolicy.executablePath(for: resolvedPid) : nil

        if !resolvedBundleId.isEmpty || exePath != nil {
            if case .failure(let err) = policy.authorizeApp(
                pid: resolvedPid,
                bundleId: resolvedBundleId,
                appName: resolvedName,
                executablePath: exePath,
                checkAncestry: resolvedPid > 0
            ) {
                throw err
            }
        }

        let preCheck = try Self.verifyAppCloseOwnership(
            record: record,
            windowId: windowId,
            scopeMode: scopeMode,
            allowUnowned: allowUnowned,
            liveWindowIds: record?.ownedWindowIds ?? [],
            resolvedLabel: resolvedLabel
        )
        _ = preCheck

        guard let app = targetApp, !app.isTerminated else {
            if let rec = record {
                ownedResources.removeApp(pid: rec.pid)
            }
            return [
                "ok": true,
                "action": "close",
                "bundle_id": resolvedBundleId,
                "closed_app": false,
                "closed_window_ids": [] as [Int],
                "reason": "already_terminated"
            ]
        }

        if let rec = record, let recDate = rec.launchDate, let curDate = app.launchDate, abs(recDate.timeIntervalSince(curDate)) > 1.0 {
            ownedResources.removeApp(pid: rec.pid)
            throw CUError(.outOfScope, "Tracked PID \(app.processIdentifier) was recycled by another process; refusing to terminate.")
        }

        let allLiveWinIds = ax.allWindowIds(forPid: app.processIdentifier)
        let axWins = ax.axWindowsById(forPid: app.processIdentifier)
        let plan = try Self.verifyAppCloseOwnership(
            record: record,
            windowId: windowId,
            scopeMode: scopeMode,
            allowUnowned: allowUnowned,
            liveWindowIds: allLiveWinIds,
            resolvedLabel: resolvedLabel
        )
        let targetWinIds = plan.targetWinIds
        let unownedWinIds = plan.unownedWinIds
        let shouldCloseWindowOnly = plan.shouldCloseWindowOnly

        // Unsaved work / open sheet guard across all target windows
        for wid in targetWinIds {
            if let winEl = axWins[wid] {
                if ax.isWindowDocumentEdited(winEl) || ax.findOpenSheet(in: winEl) != nil {
                    ownedResources.pinAll(reason: "unsaved_changes")
                    throw CUError(
                        .confirmRequired,
                        "Window \(wid) of '\(resolvedName)' has unsaved changes or an open sheet; refusing to close.",
                        details: ["window_id": Int(wid), "bundle_id": resolvedBundleId]
                    )
                }
            }
        }

        if shouldCloseWindowOnly {
            var closedWids: [Int] = []
            for wid in targetWinIds {
                guard let winEl = axWins[wid] else { continue }
                if ax.closeWindowGracefully(winEl) {
                    // Poll briefly (up to 300ms) for a newly popped Save confirmation sheet
                    let sheetDeadline = Date().addingTimeInterval(0.30)
                    var poppedSheet = false
                    while Date() < sheetDeadline {
                        if ax.findOpenSheet(in: winEl) != nil {
                            poppedSheet = true
                            break
                        }
                        if !ax.allWindowIds(forPid: app.processIdentifier).contains(wid) {
                            break
                        }
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                    if poppedSheet {
                        ownedResources.pinAll(reason: "unsaved_changes")
                        throw CUError(.needsHuman, "Closing window \(wid) of '\(resolvedName)' opened a Save/confirmation sheet; paused for human.")
                    }
                    closedWids.append(Int(wid))
                    ownedResources.removeOwnedWindow(pid: app.processIdentifier, windowId: wid)
                    if scopedWindowId == wid {
                        clearScope(markHardKilled: false)
                    }
                }
            }
            return [
                "ok": true,
                "action": "close",
                "bundle_id": resolvedBundleId,
                "pid": Int(app.processIdentifier),
                "closed_app": false,
                "closed_window_ids": closedWids,
                "reason": !unownedWinIds.isEmpty ? "kept_app_user_windows" : (record?.wasAlreadyRunning == true ? "kept_preexisting_app" : "window_closed")
            ]
        }

        // App-level graceful termination: check ALL live windows for dirty state first!
        for (wid, winEl) in axWins {
            if ax.isWindowDocumentEdited(winEl) || ax.findOpenSheet(in: winEl) != nil {
                ownedResources.pinAll(reason: "unsaved_changes")
                throw CUError(
                    .confirmRequired,
                    "Window \(wid) of '\(resolvedName)' has unsaved changes or an open sheet; refusing to quit.",
                    details: ["window_id": Int(wid), "bundle_id": resolvedBundleId]
                )
            }
        }
        if record != nil && !unownedWinIds.isEmpty && scopeMode == "auto" {
            return [
                "ok": true,
                "action": "close",
                "bundle_id": resolvedBundleId,
                "pid": Int(app.processIdentifier),
                "closed_app": false,
                "closed_window_ids": [] as [Int],
                "reason": "user_opened_window"
            ]
        }

        _ = app.terminate()
        let termDeadline = Date().addingTimeInterval(1.0)
        while Date() < termDeadline {
            if app.isTerminated {
                ownedResources.removeApp(pid: app.processIdentifier)
                if scopedPid == app.processIdentifier {
                    clearScope(markHardKilled: false)
                }
                return [
                    "ok": true,
                    "action": "close",
                    "bundle_id": resolvedBundleId,
                    "pid": Int(app.processIdentifier),
                    "closed_app": true,
                    "closed_window_ids": targetWinIds.map { Int($0) },
                    "reason": "terminated"
                ]
            }
            for (_, winEl) in ax.axWindowsById(forPid: app.processIdentifier) {
                if ax.findOpenSheet(in: winEl) != nil {
                    ownedResources.pinAll(reason: "unsaved_changes")
                    throw CUError(.needsHuman, "Quitting '\(resolvedName)' opened a Save/confirmation sheet; paused for human.")
                }
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        throw CUError(.needsHuman, "'\(resolvedName)' did not terminate within 1.0s (it may have unsaved state or a confirmation dialog).")
    }

    private func currentEpoch() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return epoch
    }

    @discardableResult
    private func bumpEpoch() -> Int {
        stateLock.lock()
        epoch += 1
        let val = epoch
        stateLock.unlock()
        return val
    }

    private func trackAndEnableEnhancedUI(pid: pid_t) {
        let appEl = AXUIElementCreateApplication(pid)
        stateLock.lock()
        let needsRead = (originalAXFlagsByPid[pid] == nil)
        stateLock.unlock()
        if needsRead {
            let enh = ax.boolAttribute(pid, attr: "AXEnhancedUserInterface")
            let man = ax.boolAttribute(pid, attr: "AXManualAccessibility")
            stateLock.lock()
            if originalAXFlagsByPid[pid] == nil {
                originalAXFlagsByPid[pid] = (enhanced: enh, manual: man)
            }
            stateLock.unlock()
        }
        AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    private func restoreEnhancedUI(excludingPid: pid_t? = nil) {
        stateLock.lock()
        let toRestore = originalAXFlagsByPid.filter { $0.key != excludingPid }
        if let excludingPid {
            originalAXFlagsByPid = originalAXFlagsByPid.filter { $0.key == excludingPid }
        } else {
            originalAXFlagsByPid.removeAll()
        }
        stateLock.unlock()

        for (pid, orig) in toRestore {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, orig.enhanced ? kCFBooleanTrue : kCFBooleanFalse)
            AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, orig.manual ? kCFBooleanTrue : kCFBooleanFalse)
        }
    }

    private func requireForegroundAccess(for actionName: String) throws {
        if scopedBackground {
            throw CUError(
                .invalidParams,
                "\(actionName) requires foreground focus and is blocked in background: true mode. Re-scope with background: false, or use AX/cu_chrome background actions."
            )
        }
        try foregroundLock.acquire()
    }

    private func clearScope(markHardKilled: Bool = false) {
        input.releaseAllHeldInputs()
        foregroundLock.release()
        if let wid = scopedWindowId, let lt = leaseTable {
            lt.releaseWindow(wid, clientId: clientId)
        }
        capture.stopWarmStream()
        eventObserver.stop()
        stateLock.lock()
        scopedWindowId = nil
        scopedPid = nil
        scopedBundleId = nil
        scopedAppName = nil
        scopedAXWindow = nil
        scopedBackground = false
        scopedWebOnly = false
        lastSnapshot = nil
        lastSnapshotId = nil
        lastSnapshotTime = 0
        lastSnapshotObserverSeq = 0
        lastSnapshotOptionsKey = ""
        lastSnapshotBounds = nil
        retainedSnapshots.clear()
        imageTransforms.removeAll()
        sessionCapturePaths.removeAll()
        watchdogTripped = false
        sessionReleasedByHardKill = markHardKilled
        stateLock.unlock()
        restoreEnhancedUI()
        input.watchdog.reset(preserveHardKill: markHardKilled)
    }

    private func requireActiveScope() throws -> (descriptor: WindowDescriptor, axWindow: AXUIElement) {
        if sessionReleasedByHardKill || input.watchdog.isHardKilled {
            ownedResources.pinAll(reason: "SESSION_RELEASED")
            clearScope(markHardKilled: true)
            throw CUError(.sessionReleased, "Session was released by double-Escape hard kill. Call cu_release or cu_scope to start a new session.")
        }
        if watchdogTripped {
            throw CUError(.userTookOver, "Session paused after human takeover. Call cu_scope to resume.")
        }
        guard let wid = scopedWindowId, let pid = scopedPid, let axWin = scopedAXWindow else {
            throw CUError(.outOfScope, "No window is currently scoped. Call cu_apps(action:'list') then cu_scope first.")
        }
        do {
            let desc = try ax.refreshWindowDescriptor(windowId: wid, pid: pid, axWindow: axWin, policy: policy)
            input.watchdog.updateScopedFrame(desc.frame)
            if let sensitive = SecurityPolicy.sensitiveWindowReason(title: desc.title, url: lastSnapshot?.urlHint) {
                throw CUError(.needsHuman, sensitive, details: ["window_id": Int(desc.windowId)])
            }
            return (desc, axWin)
        } catch let err as CUError where err.code == .outOfScope {
            clearScope()
            throw err
        }
    }

    private func ensureSnapshot(for scope: (descriptor: WindowDescriptor, axWindow: AXUIElement), includeMenus: Bool = false) -> AXSnapshot {
        if let snap = lastSnapshot, snap.windowId == scope.descriptor.windowId {
            let hasMenus = !includeMenus || snap.nodes.contains(where: { $0.pathTag.hasPrefix("menu") || $0.role == "AXMenuBarItem" || $0.role == "AXMenuItem" })
            if hasMenus {
                return snap
            }
        }
        let newEpoch = bumpEpoch()
        let isBrowser = AXEngine.isBrowserOrElectron(scope.descriptor.bundleId)
        let snap = ax.captureSnapshot(
            windowId: scope.descriptor.windowId,
            pid: scope.descriptor.pid,
            axWindow: scope.axWindow,
            epoch: newEpoch,
            maxNodes: 200,
            webOnly: scopedWebOnly,
            isBrowser: isBrowser,
            includeMenus: includeMenus
        )
        lastSnapshot = snap
        return snap
    }

    private func resolveRef(_ ref: String, in snap: AXSnapshot) throws -> (node: AXNodeInfo, el: AXUIElement) {
        guard let el = snap.elementsByRef[ref], let node = snap.nodes.first(where: { $0.ref == ref }) else {
            throw CUError(.staleRef, "Unknown or stale ref '\(ref)' at epoch \(snap.epoch). Run cu_observe(mode:'ax') to refresh refs.")
        }
        guard ax.isElementAlive(el) else {
            throw CUError(.staleRef, "Target element '\(ref)' from epoch \(snap.epoch) is no longer live. Run cu_observe(mode:'ax') to refresh refs.")
        }
        return (node, el)
    }

    /// Public deterministic check used by tests and pointer input paths to detect live resizes or Stage Manager scaling.
    public static func validateWindowGeometry(
        expectedFrame: GlobalRect,
        liveAXFrame: GlobalRect?,
        liveServerFrame: GlobalRect?,
        sizeTolerance: Double = 4.0,
        serverTolerance: Double = 6.0
    ) throws {
        if let axF = liveAXFrame, expectedFrame.width > 0, expectedFrame.height > 0 {
            if abs(axF.width - expectedFrame.width) > sizeTolerance ||
                abs(axF.height - expectedFrame.height) > sizeTolerance {
                throw CUError(
                    .windowChanged,
                    "Window size changed from \(Int(expectedFrame.width))x\(Int(expectedFrame.height)) to \(Int(axF.width))x\(Int(axF.height)). Observe fresh state before pointer input."
                )
            }
        }
        if let axF = liveAXFrame, let srvF = liveServerFrame, axF.width > 0, axF.height > 0, srvF.width > 0, srvF.height > 0 {
            if abs(axF.width - srvF.width) > serverTolerance ||
                abs(axF.height - srvF.height) > serverTolerance {
                throw CUError(
                    .windowChanged,
                    "Window AX frame (\(Int(axF.width))x\(Int(axF.height))) disagrees with WindowServer bounds (\(Int(srvF.width))x\(Int(srvF.height))) (e.g. Stage Manager transform). Observe fresh state or use semantic AX actions."
                )
            }
        }
    }

    /// Translate a snapshot-space point by any pure window-origin shift between `snapshotWindowFrame` and `liveWindowFrame`.
    public static func translatedPoint(
        _ point: GlobalPoint,
        snapshotWindowFrame: GlobalRect,
        liveWindowFrame: GlobalRect?
    ) -> GlobalPoint {
        guard let live = liveWindowFrame,
              snapshotWindowFrame.width > 0, snapshotWindowFrame.height > 0,
              live.width > 0, live.height > 0 else {
            return point
        }
        return GlobalPoint(
            x: point.x + (live.x - snapshotWindowFrame.x),
            y: point.y + (live.y - snapshotWindowFrame.y)
        )
    }

    @discardableResult
    private func verifyWindowGeometryUnchanged(
        scope: (descriptor: WindowDescriptor, axWindow: AXUIElement),
        beforeSnap: AXSnapshot
    ) throws -> GlobalRect? {
        let liveAX = ax.copyFrame(scope.axWindow)
        let liveSrv = ax.liveWindowServerBounds(scope.descriptor.windowId)
        try CUSession.validateWindowGeometry(
            expectedFrame: beforeSnap.windowFrame,
            liveAXFrame: liveAX,
            liveServerFrame: liveSrv
        )
        return liveAX
    }

    /// Map normalized 0..999 thousandths of window bounds to a GlobalPoint without requiring a screenshot image_id.
    public static func resolveRelativePoint(
        rx: Double,
        ry: Double,
        windowFrame: GlobalRect
    ) throws -> GlobalPoint {
        guard windowFrame.width > 0, windowFrame.height > 0 else {
            throw CUError(.outOfBounds, "Scoped window has zero bounds; cannot resolve relative coordinates.")
        }
        guard rx >= 0, rx <= 999, ry >= 0, ry <= 999 else {
            throw CUError(.outOfBounds, "Relative coordinates must be in 0..999 thousandths (got x=\(rx), y=\(ry)).")
        }
        return GlobalPoint(
            x: windowFrame.x + (rx / 1000.0) * windowFrame.width,
            y: windowFrame.y + (ry / 1000.0) * windowFrame.height
        )
    }

    private func resolvePixelTarget(
        args: [String: Any],
        prefix: String,
        scope: (descriptor: WindowDescriptor, axWindow: AXUIElement),
        windowFrameOverride: GlobalRect? = nil
    ) throws -> GlobalPoint {
        let effectiveFrame = windowFrameOverride ?? scope.descriptor.frame
        if ((args["relative"] as? Bool) == true),
           let xNum = args["\(prefix)x"] as? NSNumber,
           let yNum = args["\(prefix)y"] as? NSNumber {
            return try CUSession.resolveRelativePoint(
                rx: xNum.doubleValue,
                ry: yNum.doubleValue,
                windowFrame: effectiveFrame
            )
        }
        guard let imageId = args["\(prefix)image_id"] as? String,
              let xNum = args["\(prefix)x"] as? NSNumber,
              let yNum = args["\(prefix)y"] as? NSNumber else {
            throw CUError(.invalidParams, "Provide either '\(prefix)ref', ('\(prefix)x', '\(prefix)y', relative:true), or ('\(prefix)image_id', '\(prefix)x', '\(prefix)y').")
        }
        guard let transform = imageTransforms[imageId] else {
            throw CUError(.staleImage, "Unknown or expired image_id '\(imageId)'. Run cu_observe(mode:'image') first.")
        }
        let imgPt = CoordinateSpace.imagePoint(x: xNum.doubleValue, y: yNum.doubleValue)
        return try transform.toGlobal(
            imgPt,
            currentWindowId: scope.descriptor.windowId,
            currentWindowFrame: scope.descriptor.frame,
            currentEpoch: currentEpoch()
        )
    }

    private func validatePointInWindow(_ pt: GlobalPoint, windowFrame: GlobalRect) throws {
        guard windowFrame.contains(pt, tolerance: 1.5) else {
            throw CUError(
                .outOfBounds,
                "Target point (\(Int(pt.x)), \(Int(pt.y))) lies outside scoped window frame \(windowFrame.toArray())."
            )
        }
        guard DisplayGeometry.isPointOnAnyDisplay(pt) else {
            throw CUError(
                .outOfBounds,
                "Target point (\(Int(pt.x)), \(Int(pt.y))) is outside active display bounds."
            )
        }
    }

    private func parseStrictInt(_ raw: Any?) throws -> Int? {
        guard let raw else { return nil }
        guard let num = raw as? NSNumber else {
            throw CUError(.invalidParams, "Expected integer parameter.")
        }
        if CFGetTypeID(num) == CFBooleanGetTypeID() {
            throw CUError(.invalidParams, "Boolean is not valid where integer was expected.")
        }
        return num.intValue
    }

    private func resolveChromeProcess() -> (pid: pid_t, appName: String)? {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").first(where: { !$0.isTerminated }) {
            return (app.processIdentifier, app.localizedName ?? "Google Chrome")
        }
        if let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] {
            for entry in list {
                let owner = (entry[kCGWindowOwnerName as String] as? String) ?? ""
                guard owner == "Google Chrome",
                      let pidNum = entry[kCGWindowOwnerPID as String] as? NSNumber else { continue }
                let pid = pid_t(pidNum.int32Value)
                let app = NSRunningApplication(processIdentifier: pid)
                if app == nil || (app?.bundleIdentifier == "com.google.Chrome" && app?.isTerminated == false) {
                    return (pid, app?.localizedName ?? "Google Chrome")
                }
            }
        }
        return nil
    }

    private func handleChrome(_ args: [String: Any]) throws -> ToolResponse {
        try checkKillLatch(for: "cu_chrome")
        input.watchdog.armKillOnly()

        let action = ((args["action"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wIdx = try parseStrictInt(args["window_index"])
        let tIdx = try parseStrictInt(args["tab_index"])
        let explicitTabId = try parseStrictInt(args["tab_id"])
        let chromeWinIdParam = try parseStrictInt(args["chrome_window_id"])
        let expectedUrlContains = args["expected_url_contains"] as? String
        if let wIdx, wIdx < 1 {
            throw CUError(.invalidParams, "cu_chrome window_index must be >= 1 (got \(wIdx)).")
        }
        if let tIdx, tIdx < 1 {
            throw CUError(.invalidParams, "cu_chrome tab_index must be >= 1 (got \(tIdx)).")
        }
        if let explicitTabId, explicitTabId < 1 {
            throw CUError(.invalidParams, "cu_chrome tab_id must be >= 1 (got \(explicitTabId)).")
        }
        if let chromeWinIdParam, chromeWinIdParam < 1 {
            throw CUError(.invalidParams, "cu_chrome chrome_window_id must be >= 1 (got \(chromeWinIdParam)).")
        }

        // Allow Chrome actions carrying tab_id (or tabs/close_tab/close_window) even while scoped to another app so agents don't call cu_release mid-job.
        let carriesExplicitTarget = explicitTabId != nil || chromeWinIdParam != nil || action == "tabs" || action == "close_tab" || action == "close_window"
        if !carriesExplicitTarget, let activeBundle = scopedBundleId, activeBundle.lowercased() != "com.google.chrome" {
            throw CUError(.outOfScope, "Session is scoped to '\(activeBundle)'. Pass tab_id explicitly or release scope before targeting default Chrome tabs.")
        }

        // Default to most recent owned tab for mutating/inspecting actions if no tab_id/window_index/tab_index was passed, avoiding user active-tab hijacks.
        let tabTargetedActions: Set<String> = ["navigate", "dom_snapshot", "extract_page", "eval", "upload_file"]
        let tabId: Int? = {
            if let explicitTabId { return explicitTabId }
            if wIdx == nil && tIdx == nil && tabTargetedActions.contains(action) {
                return ownedResources.mostRecentOwnedTabId()
            }
            return nil
        }()

        let bg: Bool = {
            if let b = args["background"] as? Bool { return b }
            if action == "new_tab" || action == "new_window" { return true }
            if action == "focus_tab" { return scopedBackground }
            return false
        }()
        let isForegroundChrome = (action == "focus_tab" || action == "new_tab" || action == "new_window") && !bg
        let hadForegroundScope = (scopedWindowId != nil && !scopedBackground)
        if isForegroundChrome {
            try requireForegroundAccess(for: "cu_chrome(\(action), background: false)")
        }
        defer {
            if isForegroundChrome && !hadForegroundScope && scopedWindowId == nil {
                foregroundLock.release()
            }
        }

        let chromeProc = resolveChromeProcess()
        var modalSheetTitle: String? = nil
        if let proc = chromeProc {
            let exePath = SecurityPolicy.executablePath(for: proc.pid)
            if case .failure(let err) = policy.authorizeApp(
                pid: proc.pid,
                bundleId: "com.google.Chrome",
                appName: proc.appName,
                executablePath: exePath,
                checkAncestry: true
            ) {
                throw err
            }
            modalSheetTitle = ChromeBridge.detectOpenModalSheet(chromePid: proc.pid)
            if action != "tabs", let sheetTitle = modalSheetTitle {
                throw CUError(
                    .modalSheetOpen,
                    "Google Chrome has an open macOS modal sheet ('\(sheetTitle)') which blocks Apple Events. Wait or ask the human if this dialog belongs to them, or call cu_file_pick(path) / cu_observe(web_only: false) first.",
                    details: ["sheet_title": sheetTitle]
                )
            }
        } else if action == "tabs" {
            // Allow read-only CDP discovery even if NSRunningApplication did not register Chrome cleanly.
            let cdpOut = try chromeBridge.tabs()
            audit.record(tool: "cu_chrome", windowId: scopedWindowId, bundleId: "com.google.Chrome", ok: true, method: action, targetSummary: action)
            return ToolResponse(payload: cdpOut)
        } else {
            throw CUError(.outOfScope, "Google Chrome is not running. Start Chrome (or launch via cu_apps) before using cu_chrome.")
        }

        if isForegroundChrome {
            input.watchdog.beginExecutionWindow()
        }
        defer {
            if isForegroundChrome {
                input.watchdog.endExecutionWindow()
            }
        }

        let keepOpenParam = args["keep_open"] as? Bool
        let ephemeral = (args["ephemeral"] as? Bool) ?? (keepOpenParam.map { !$0 } ?? true)
        let closeAfter = (args["close_after"] as? Bool) ?? false
        let allowUnowned = (args["allow_unowned"] as? Bool) ?? false
        let forceClose = (args["force"] as? Bool) ?? false

        let inFlightTid: Int? = (tabTargetedActions.contains(action) ? tabId : nil)
        if let inFlightTid {
            ownedResources.beginChromeTabWork(tabId: inFlightTid)
        } else if let explicitTabId, (action == "focus_tab" || action == "close_tab"), ownedResources.isChromeTabOwned(explicitTabId) {
            ownedResources.touchChromeTab(tabId: explicitTabId)
        }
        defer {
            if let inFlightTid {
                ownedResources.endChromeTabWork(tabId: inFlightTid)
            }
        }

        let expectedDomHash = args["expected_dom_hash"] as? String
        let expectSpec = try ChromeBridge.ChromeExpectSpec.parse(args["expect"])

        var out: [String: Any]
        switch action {
        case "tabs":
            out = try chromeBridge.tabs()
            if let proc = chromeProc,
               var winItems = out["windows"] as? [[String: Any]] {
                let cgWins = ax.listWindows(policy: policy, filterPid: proc.pid).map { ($0.windowId, $0.frame) }
                let chromeWins: [(chromeWindowId: Int, bounds: GlobalRect?)] = winItems.compactMap { entry in
                    guard let cwId = entry["chrome_window_id"] as? Int else { return nil }
                    var rect: GlobalRect?
                    if let arr = entry["bounds"] as? [Any], arr.count == 4 {
                        let nums = arr.compactMap { ($0 as? NSNumber)?.doubleValue }
                        if nums.count == 4 {
                            rect = GlobalRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
                        }
                    }
                    return (cwId, rect)
                }
                let mapping = ChromeBridge.matchChromeWindowsToCGWindows(chromeWindows: chromeWins, cgWindows: cgWins)
                if !mapping.isEmpty {
                    for i in winItems.indices {
                        if let cwId = winItems[i]["chrome_window_id"] as? Int, let cgId = mapping[cwId] {
                            winItems[i]["cg_window_id"] = Int(cgId)
                        }
                    }
                    out["windows"] = winItems
                    if var tabItems = out["tabs"] as? [[String: Any]] {
                        for i in tabItems.indices {
                            if let cwId = tabItems[i]["chrome_window_id"] as? Int, let cgId = mapping[cwId] {
                                tabItems[i]["cg_window_id"] = Int(cgId)
                            }
                        }
                        out["tabs"] = tabItems
                    }
                }
            }
            if let sheetTitle = modalSheetTitle {
                out["modal_sheet_open"] = sheetTitle
            }
        case "focus_tab":
            let urlContains = args["url_contains"] as? String
            out = try chromeBridge.focusTab(windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, urlContains: urlContains, background: bg)
            if let tid = out["tab_id"] as? Int, ownedResources.isChromeTabOwned(tid) {
                ownedResources.touchChromeTab(tabId: tid, url: out["url"] as? String, markForeground: !bg)
            }
        case "new_tab":
            guard let url = args["url"] as? String else {
                throw CUError(.invalidParams, "cu_chrome(action:'new_tab') requires url.")
            }
            let waitReady = (args["wait_ready"] as? Bool) ?? false
            let timeoutMs = try parseStrictInt(args["timeout_ms"]) ?? 8000
            let prefWin = (wIdx == nil && bg) ? ownedResources.preferredOwnedChromeWindowId() : nil
            out = try chromeBridge.newTab(url: url, windowIndex: wIdx, background: bg, waitReady: waitReady, timeoutMs: timeoutMs, preferredWindowId: prefWin)
            if let tid = out["tab_id"] as? Int {
                ownedResources.recordChromeTab(
                    tabId: tid,
                    chromeWindowId: out["chrome_window_id"] as? Int,
                    createdWindow: (out["created_window"] as? Bool) ?? false,
                    initialURL: (out["url"] as? String) ?? url,
                    ephemeral: ephemeral,
                    openedInForeground: !bg
                )
                if let entry = ownedResources.ownedChromeTab(tid) {
                    journal.recordTabOpened(entry)
                }
            }
            out["owned"] = true
            out["ephemeral"] = ephemeral
        case "new_window":
            guard let url = args["url"] as? String else {
                throw CUError(.invalidParams, "cu_chrome(action:'new_window') requires url.")
            }
            let waitReady = (args["wait_ready"] as? Bool) ?? false
            let timeoutMs = try parseStrictInt(args["timeout_ms"]) ?? 8000
            let preCgIds = chromeProc.map { ax.allWindowIds(forPid: $0.pid, minDimension: 50) } ?? Set<CGWindowID>()
            out = try chromeBridge.newWindow(url: url, background: bg, waitReady: waitReady, timeoutMs: timeoutMs)
            if let proc = chromeProc {
                var newIds = ax.allWindowIds(forPid: proc.pid, minDimension: 50).subtracting(preCgIds)
                var attempts = 0
                while newIds.isEmpty && attempts < 6 {
                    Thread.sleep(forTimeInterval: 0.05)
                    newIds = ax.allWindowIds(forPid: proc.pid, minDimension: 50).subtracting(preCgIds)
                    attempts += 1
                }
                if !newIds.isEmpty {
                    let visibleMatch = ax.listWindows(policy: policy, filterPid: proc.pid)
                        .first(where: { newIds.contains($0.windowId) })?.windowId
                    if let cgId = visibleMatch ?? newIds.sorted().first {
                        out["cg_window_id"] = Int(cgId)
                    }
                }
            }
            if let tid = out["tab_id"] as? Int {
                ownedResources.recordChromeTab(
                    tabId: tid,
                    chromeWindowId: out["chrome_window_id"] as? Int,
                    createdWindow: true,
                    initialURL: (out["url"] as? String) ?? url,
                    ephemeral: ephemeral,
                    openedInForeground: !bg
                )
                if let entry = ownedResources.ownedChromeTab(tid) {
                    journal.recordTabOpened(entry)
                }
            }
            out["owned"] = true
            out["ephemeral"] = ephemeral
        case "navigate":
            guard let url = args["url"] as? String else {
                throw CUError(.invalidParams, "cu_chrome(action:'navigate') requires url.")
            }
            let waitReady = (args["wait_ready"] as? Bool) ?? false
            let timeoutMs = try parseStrictInt(args["timeout_ms"]) ?? 8000
            out = try chromeBridge.navigate(url: url, windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, expectedUrlContains: expectedUrlContains, waitReady: waitReady, timeoutMs: timeoutMs)
            if let tid = out["tab_id"] as? Int, let finalURL = out["url"] as? String {
                ownedResources.updateChromeTabURL(tabId: tid, url: finalURL)
                journal.recordTabUpdated(tabId: tid, url: finalURL)
            }
        case "dom_snapshot":
            let maxEls = try parseStrictInt(args["max_elements"]) ?? 120
            out = try chromeBridge.domSnapshot(maxElements: maxEls, windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, expectedUrlContains: expectedUrlContains)
            if let tid = out["tab_id"] as? Int, let finalURL = out["url"] as? String {
                ownedResources.updateChromeTabURL(tabId: tid, url: finalURL)
                journal.recordTabUpdated(tabId: tid, url: finalURL)
            }
        case "extract_page":
            out = try chromeBridge.extractPage(windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, expectedUrlContains: expectedUrlContains)
            if let tid = out["tab_id"] as? Int, let finalURL = out["url"] as? String {
                ownedResources.updateChromeTabURL(tabId: tid, url: finalURL)
                journal.recordTabUpdated(tabId: tid, url: finalURL)
            }
        case "eval":
            guard let js = args["js"] as? String else {
                throw CUError(.invalidParams, "cu_chrome(action:'eval') requires js.")
            }
            out = try chromeBridge.evalJS(js, windowIndex: wIdx, tabIndex: tIdx, tabId: tabId, expectedUrlContains: expectedUrlContains, expectedDomHash: expectedDomHash)
            if let tid = out["tab_id"] as? Int, let finalURL = out["url"] as? String {
                ownedResources.updateChromeTabURL(tabId: tid, url: finalURL)
                journal.recordTabUpdated(tabId: tid, url: finalURL)
            }
        case "upload_file":
            guard let path = args["path"] as? String else {
                throw CUError(.invalidParams, "cu_chrome(action:'upload_file') requires path.")
            }
            let selector = args["selector"] as? String
            let triggerSelector = args["trigger_selector"] as? String
            let dropSelector = args["drop_selector"] as? String
            out = try chromeBridge.uploadFile(
                path: path,
                selector: selector,
                triggerSelector: triggerSelector,
                dropSelector: dropSelector,
                windowIndex: wIdx,
                tabIndex: tIdx,
                tabId: tabId,
                expectedUrlContains: expectedUrlContains,
                expectedDomHash: expectedDomHash
            )
            if let tid = out["tab_id"] as? Int, let finalURL = out["url"] as? String {
                ownedResources.updateChromeTabURL(tabId: tid, url: finalURL)
                journal.recordTabUpdated(tabId: tid, url: finalURL)
            }
        case "close_tab":
            let targetTid: Int
            if let explicitTabId {
                targetTid = explicitTabId
            } else if wIdx != nil || tIdx != nil {
                targetTid = try chromeBridge.resolveTabId(windowIndex: wIdx, tabIndex: tIdx)
            } else if let recentTid = ownedResources.mostRecentOwnedTabId() {
                targetTid = recentTid
            } else {
                throw CUError(.invalidParams, "cu_chrome(action:'close_tab') requires tab_id (or window_index/tab_index).")
            }
            let ownedEntry = ownedResources.ownedChromeTab(targetTid)
            if ownedEntry == nil && !allowUnowned {
                throw CUError(.outOfScope, "Chrome tab \(targetTid) was not opened by this session. Pass allow_unowned: true to close it explicitly.")
            }
            let expectedHost = ownedEntry.map { ChromeBridge.expectedHostForClose(initialURL: $0.initialURL, lastAgentURL: $0.lastAgentURL) }
            let closeRes = try chromeBridge.closeTab(
                tabId: targetTid,
                expectedHost: expectedHost,
                checkUserViewing: CUSession.shouldCheckUserViewing(
                    openedInForeground: ownedEntry?.openedInForeground ?? false,
                    implicitCleanup: false,
                    force: forceClose
                ),
                skipHostCheck: forceClose || allowUnowned
            )
            let isClosed = (closeRes.status == "CLOSED" || closeRes.status == "ALREADY_CLOSED")
            if isClosed {
                ownedResources.removeChromeTab(tabId: targetTid)
                journal.recordTabClosed(tabId: targetTid)
            } else if closeRes.status == "SKIPPED_USER_VIEWING" || closeRes.status == "SKIPPED_USER_NAVIGATED" {
                ownedResources.pinChromeTab(tabId: targetTid, reason: closeRes.status.lowercased())
                journal.recordTabPinned(tabId: targetTid, reason: closeRes.status.lowercased())
            }
            out = [
                "ok": isClosed,
                "action": "close_tab",
                "tab_id": targetTid,
                "closed": isClosed,
                "reason": closeRes.status.lowercased(),
                "url": closeRes.url
            ]
        case "close_window":
            guard let targetWinId = chromeWinIdParam else {
                throw CUError(.invalidParams, "cu_chrome(action:'close_window') requires chrome_window_id.")
            }
            let ownedInWin = ownedResources.ownedTabs(inWindowId: targetWinId)
            if ownedInWin.isEmpty && !allowUnowned {
                throw CUError(.outOfScope, "Chrome window \(targetWinId) has no session-owned tabs. Pass allow_unowned: true to close it explicitly.")
            }
            let ownedSet = Set(ownedInWin.map(\.tabId))
            let hostByTabId: [Int: String] = Dictionary(uniqueKeysWithValues: ownedInWin.map {
                ($0.tabId, ChromeBridge.expectedHostForClose(initialURL: $0.initialURL, lastAgentURL: $0.lastAgentURL))
            })
            out = try chromeBridge.closeWindow(
                chromeWindowId: targetWinId,
                ownedTabIds: ownedSet,
                expectedHostByTabId: hostByTabId,
                allowUnowned: allowUnowned,
                force: forceClose
            )
            if let closedIds = out["closed_tab_ids"] as? [Int] {
                for tid in closedIds {
                    ownedResources.removeChromeTab(tabId: tid)
                }
            }
            if let skipped = out["skipped_tabs"] as? [[String: Any]] {
                for item in skipped {
                    if let tid = item["tab_id"] as? Int,
                       let rsn = item["reason"] as? String {
                        ownedResources.pinChromeTab(tabId: tid, reason: rsn)
                        journal.recordTabPinned(tabId: tid, reason: rsn)
                    }
                }
            }
        case "console_errors":
            let urlContains = args["url_contains"] as? String
            out = chromeBridge.consoleErrors(urlContains: urlContains, windowIndex: wIdx, tabIndex: tIdx, tabId: tabId)
        case "network_errors":
            let urlContains = args["url_contains"] as? String
            out = chromeBridge.networkErrors(urlContains: urlContains, windowIndex: wIdx, tabIndex: tIdx, tabId: tabId)
        default:
            throw CUError(.invalidParams, "Unsupported cu_chrome action '\(action)'. Expected tabs|focus_tab|new_tab|new_window|navigate|dom_snapshot|extract_page|eval|upload_file|close_tab|close_window|console_errors|network_errors.")
        }

        if let expectSpec, ["navigate", "eval", "upload_file"].contains(action) {
            do {
                let evidence = try chromeBridge.verifyExpect(
                    expectSpec,
                    windowIndex: wIdx,
                    tabIndex: tIdx,
                    tabId: (out["tab_id"] as? Int) ?? tabId,
                    expectedUrlContains: expectedUrlContains
                )
                out["expect_verified"] = true
                out["expect_evidence"] = evidence
            } catch let predErr as CUError {
                var enriched = predErr.details
                enriched["action_result"] = out
                enriched["dispatch_status"] = DispatchStatus.dispatched.rawValue
                throw CUError(predErr.code, predErr.message, details: enriched)
            }
        }

        // Guard oversized Chrome outputs via spill-to-file truncation + untrusted taint envelope.
        if action == "extract_page" || action == "dom_snapshot" || action == "eval" {
            if action == "extract_page" || action == "dom_snapshot" {
                OutputGuard.attachTaintMetadata(&out, source: "chrome_\(action)")
            }
            for key in ["text", "raw", "result"] {
                if let s = out[key] as? String {
                    let tr = OutputGuard.truncateIfNeeded(s, label: "chrome-\(action)-\(key)")
                    if tr.truncated {
                        out[key] = tr.text
                        out["truncated"] = true
                        out["total_bytes"] = tr.totalBytes
                        if let fp = tr.fullPath { out["full_output_path"] = fp }
                    }
                }
            }
        }

        if closeAfter && tabTargetedActions.contains(action),
           let targetTid = (out["tab_id"] as? Int) ?? tabId,
           let ownedEntry = ownedResources.ownedChromeTab(targetTid),
           ownedEntry.ephemeral,
           ownedEntry.pinnedReason == nil {
            let expectedHost = ChromeBridge.expectedHostForClose(initialURL: ownedEntry.initialURL, lastAgentURL: ownedEntry.lastAgentURL)
            if let closeRes = try? chromeBridge.closeTab(
                tabId: targetTid,
                expectedHost: expectedHost,
                checkUserViewing: CUSession.shouldCheckUserViewing(
                    openedInForeground: ownedEntry.openedInForeground,
                    implicitCleanup: false
                ),
                skipHostCheck: false
            ) {
                let isClosed = (closeRes.status == "CLOSED" || closeRes.status == "ALREADY_CLOSED")
                if isClosed {
                    ownedResources.removeChromeTab(tabId: targetTid)
                } else if closeRes.status == "SKIPPED_USER_VIEWING" || closeRes.status == "SKIPPED_USER_NAVIGATED" {
                    ownedResources.pinChromeTab(tabId: targetTid, reason: closeRes.status.lowercased())
                    journal.recordTabPinned(tabId: targetTid, reason: closeRes.status.lowercased())
                }
                out["auto_closed"] = isClosed
                if !isClosed {
                    out["auto_close_reason"] = closeRes.status.lowercased()
                }
            } else {
                out["auto_closed"] = false
                out["auto_close_reason"] = "close_failed"
            }
        }

        let openOwnedCount = ownedResources.ephemeralUnpinnedChromeTabCount()
        if openOwnedCount > 0 {
            out["open_owned_tabs"] = openOwnedCount
        }

        if isForegroundChrome {
            try input.watchdog.checkForUserTakeover()
        }

        audit.record(
            tool: "cu_chrome",
            windowId: scopedWindowId,
            bundleId: "com.google.Chrome",
            ok: true,
            method: action,
            targetSummary: action
        )
        return ToolResponse(payload: out)
    }

    private func handleFilePick(_ args: [String: Any]) throws -> ToolResponse {
        let clock = ContinuousClock()
        let t0 = clock.now
        let scope = try requireActiveScope()
        try input.watchdog.checkForUserTakeover()
        try requireForegroundAccess(for: "cu_file_pick")

        guard let rawPath = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty else {
            throw CUError(.invalidParams, "cu_file_pick requires non-empty 'path'.")
        }
        let expandedPath = URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath).standardizedFileURL.path
        if let sensitive = SecurityPolicy.isSensitiveFilePath(expandedPath) {
            throw CUError(.needsHuman, sensitive, details: ["path": expandedPath])
        }
        guard FileManager.default.fileExists(atPath: expandedPath) else {
            throw CUError(.invalidParams, "File does not exist at path '\(expandedPath)'.")
        }

        let confirmOpen = (args["confirm_open"] as? Bool) ?? true
        let timeoutMs = max(1000, min(15_000, (args["timeout_ms"] as? NSNumber)?.intValue ?? 6000))

        input.watchdog.beginExecutionWindow()
        defer { input.watchdog.endExecutionWindow() }

        guard let (sheetEl, rawSheetFrame) = ax.findOpenSheet(in: scope.axWindow) else {
            throw CUError(.outOfScope, "No open macOS file picker sheet (AXSheet) found in scoped window. Click the upload/file button first.")
        }

        let beforeSnap = ax.captureSnapshot(
            windowId: scope.descriptor.windowId,
            pid: scope.descriptor.pid,
            axWindow: scope.axWindow,
            epoch: bumpEpoch(),
            maxNodes: 250,
            webOnly: false,
            rootElement: sheetEl
        )
        lastSnapshot = beforeSnap
        let sheetFrame = (rawSheetFrame.width > 0 && rawSheetFrame.height > 0) ? rawSheetFrame : scope.descriptor.frame

        // Focus host window and click inside the sheet's file list (avoiding toolbar Back/Forward buttons) so NSOpenPanel owns cmd+shift+g.
        input.focusAppAndWindow(pid: scope.descriptor.pid, axWindow: scope.axWindow)
        _ = ax.performRaise(sheetEl)
        let listNode = beforeSnap.nodes.first { $0.role == "AXOutline" || $0.role == "AXBrowser" || $0.role == "AXScrollArea" }
        let focusPt = listNode?.frame.center ?? CoordinateSpace.globalPoint(
            x: sheetFrame.x + sheetFrame.width * 0.5,
            y: sheetFrame.y + sheetFrame.height * 0.45
        )
        if scope.descriptor.frame.contains(focusPt, tolerance: 1.5) {
            try input.click(at: focusPt, button: .left, count: 1, modifiers: [], restoreCursor: true)
        }
        usleep(120_000)

        var goFieldEl: AXUIElement?
        var goSnap: AXSnapshot?
        for attempt in 0..<2 {
            if attempt == 1 {
                // Escape any search field that might have stolen focus before retrying Go-to-Folder.
                try? input.pressKeyCombo("escape")
                usleep(120_000)
            }
            try input.pressKeyCombo("cmd+shift+g")
            usleep(250_000)

            let goDeadline = Date().addingTimeInterval(2.0)
            while Date() < goDeadline {
                guard let (curSheetEl, _) = ax.findOpenSheet(in: scope.axWindow) else { break }
                let snap = ax.captureSnapshot(
                    windowId: scope.descriptor.windowId,
                    pid: scope.descriptor.pid,
                    axWindow: scope.axWindow,
                    epoch: bumpEpoch(),
                    maxNodes: 300,
                    webOnly: false,
                    rootElement: curSheetEl
                )
                goSnap = snap
                let candidates = snap.nodes.filter { node in
                    let inSheet = sheetFrame.contains(node.frame.center, tolerance: 32.0)
                    guard inSheet && !node.isSecret else { return false }
                    let isInput = (node.role == "AXComboBox" || node.role == "AXTextField")
                    let desc = "\(node.title) \(node.descriptionText) \(node.valueText)".lowercased()
                    return isInput && !desc.contains("search")
                }
                if let hit = candidates.first(where: { $0.focused && ($0.role == "AXComboBox" || $0.frame.y < sheetFrame.y + 180) })
                    ?? candidates.first(where: { $0.role == "AXComboBox" })
                    ?? candidates.first(where: { $0.focused })
                    ?? candidates.first {
                    goFieldEl = snap.elementsByRef[hit.ref]
                    break
                }
                usleep(120_000)
            }
            if goFieldEl != nil { break }
        }

        guard let fieldEl = goFieldEl else {
            throw CUError(.actionFailed, "Opened NSOpenPanel sheet, but cmd+shift+g Go-to-Folder input field did not appear; refusing to type path blindly.")
        }

        _ = ax.performFocus(fieldEl)
        try input.pressKeyCombo("cmd+a")
        usleep(20_000)
        try input.typeUnicodeText(expandedPath)
        usleep(220_000)
        try input.pressKeyCombo("return")
        usleep(250_000)

        var clickedOpen = false
        var sheetClosed = false
        let openDeadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < openDeadline {
            guard let (curSheetEl, curSheetFrame) = ax.findOpenSheet(in: scope.axWindow) else {
                sheetClosed = true
                break
            }
            let activeFrame = (curSheetFrame.width > 0 && curSheetFrame.height > 0) ? curSheetFrame : sheetFrame
            let snap = ax.captureSnapshot(
                windowId: scope.descriptor.windowId,
                pid: scope.descriptor.pid,
                axWindow: scope.axWindow,
                epoch: bumpEpoch(),
                maxNodes: 300,
                webOnly: false,
                rootElement: curSheetEl
            )
            lastSnapshot = snap
            if confirmOpen && !clickedOpen {
                let btn = snap.nodes.first { node in
                    guard node.role == "AXButton" && node.enabled else { return false }
                    guard activeFrame.contains(node.frame.center, tolerance: 8.0) else { return false }
                    let lbl = node.bestLabel.lowercased()
                    return lbl == "open" || lbl == "choose" || lbl == "upload" || lbl == "select"
                }
                if let btn, let el = snap.elementsByRef[btn.ref] {
                    if !ax.performPress(el) {
                        try input.click(at: btn.frame.center, button: .left, count: 1, modifiers: [], restoreCursor: true)
                    }
                    clickedOpen = true
                }
            } else if !confirmOpen {
                break
            }
            usleep(120_000)
        }

        if confirmOpen && !sheetClosed {
            let closeDeadline = Date().addingTimeInterval(2.5)
            while Date() < closeDeadline {
                if ax.findOpenSheet(in: scope.axWindow) == nil {
                    sheetClosed = true
                    break
                }
                usleep(120_000)
            }
        }

        if confirmOpen && !sheetClosed {
            throw CUError(.actionFailed, "Selected '\(expandedPath)' via Go to Folder, but NSOpenPanel sheet did not close before timeout.")
        }

        let totalDur = t0.duration(to: clock.now)
        let totalMs = Double(totalDur.components.seconds) * 1000.0 + Double(totalDur.components.attoseconds) / 1e15
        audit.record(
            tool: "cu_file_pick",
            windowId: scope.descriptor.windowId,
            bundleId: scope.descriptor.bundleId,
            ok: true,
            method: goSnap != nil && goFieldEl != nil ? "nsopenpanel_ax_goto" : "nsopenpanel_goto_keys",
            targetSummary: URL(fileURLWithPath: expandedPath).lastPathComponent
        )
        return ToolResponse(payload: [
            "ok": true,
            "path": expandedPath,
            "sheet_closed": sheetClosed,
            "confirm_open": confirmOpen,
            "method": goFieldEl != nil ? "nsopenpanel_ax_goto" : "nsopenpanel_goto_keys",
            "elapsed_ms": (totalMs * 1000.0).rounded() / 1000.0
        ])
    }

    private func waitViaObserver(since seq: UInt64, timeoutMs: Int) -> (fired: Bool, notification: String?, elapsedMs: Double) {
        if eventObserver.isRunning {
            return eventObserver.waitForNotification(since: seq, timeoutMs: timeoutMs)
        }
        usleep(useconds_t(timeoutMs * 1000))
        return (false, nil, Double(timeoutMs))
    }

    private func finalizeMutation(
        tool: String,
        scope: (descriptor: WindowDescriptor, axWindow: AXUIElement),
        beforeSnap: AXSnapshot,
        epochBefore: Int,
        method: String,
        resolvedTarget: String,
        startedAt: ContinuousClock.Instant,
        obsWait: (fired: Bool, notification: String?, elapsedMs: Double),
        auditExtra: [String: Any] = [:]
    ) throws -> ToolResponse {
        try input.watchdog.checkForUserTakeover()

        if !scopedBackground, let front = ax.frontmostAppInfo() {
            let exe = SecurityPolicy.executablePath(for: front.pid)
            if let denied = policy.deniedReason(
                pid: front.pid,
                bundleId: front.bundleId,
                appName: front.appName,
                executablePath: exe,
                checkAncestry: true
            ) {
                clearScope()
                throw CUError(
                    .focusEscapedToDeniedApp,
                    "Post-action focus escaped into denied app '\(front.appName)' (\(front.bundleId)): \(denied). Session released.",
                    details: ["frontmost_bundle_id": front.bundleId, "frontmost_pid": Int(front.pid)]
                )
            }
        }

        let clock = ContinuousClock()
        let axT0 = clock.now
        let epochAfter = bumpEpoch()
        let afterSnap = ax.captureSnapshot(
            windowId: scope.descriptor.windowId,
            pid: scope.descriptor.pid,
            axWindow: scope.axWindow,
            epoch: epochAfter,
            maxNodes: 200,
            webOnly: scopedWebOnly,
            isBrowser: AXEngine.isBrowserOrElectron(scope.descriptor.bundleId)
        )
        let axDur = axT0.duration(to: clock.now)
        let axMs = Double(axDur.components.seconds) * 1000.0 + Double(axDur.components.attoseconds) / 1e15
        lastSnapshot = afterSnap

        let totalDur = startedAt.duration(to: clock.now)
        let totalMs = Double(totalDur.components.seconds) * 1000.0 + Double(totalDur.components.attoseconds) / 1e15

        let changes = AXEngine.diff(before: beforeSnap, after: afterSnap, cap: 25)
        audit.record(
            tool: tool,
            windowId: scope.descriptor.windowId,
            bundleId: scope.descriptor.bundleId,
            ok: true,
            method: method,
            targetSummary: resolvedTarget,
            extra: auditExtra
        )

        return ToolResponse(payload: [
            "ok": true,
            "method": method,
            "resolved_target": resolvedTarget,
            "epoch_before": epochBefore,
            "epoch_after": epochAfter,
            "focus_ref": afterSnap.focusRef as Any,
            "changed": changes,
            "timing": [
                "total_ms": (totalMs * 1000.0).rounded() / 1000.0,
                "ax_ms": (axMs * 1000.0).rounded() / 1000.0,
                "observer_wait_ms": (obsWait.elapsedMs * 1000.0).rounded() / 1000.0,
                "observer_fired": obsWait.fired
            ]
        ])
    }
}
