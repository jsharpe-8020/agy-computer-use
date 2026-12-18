import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

private func agyEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let worker = Unmanaged<TapWorker>.fromOpaque(userInfo).takeUnretainedValue()
    worker.handleEvent(type: type, event: event)
    return Unmanaged.passUnretained(event)
}

/// Dedicated CFRunLoop worker owning a single listen-only CGEventTap instance.
/// Separated from `EventTapWatchdog` so `EventTapWatchdog.deinit` always stops it cleanly.
private final class TapWorker: @unchecked Sendable {
    let generation: UInt64
    private let lock = NSLock()
    private let onEvent: (UInt64, CGEventType, CGEvent) -> Void
    private var runLoop: CFRunLoop?
    private var eventTap: CFMachPort?
    private var startSuccess = false
    private var cancelRequested = false
    private let readySem = DispatchSemaphore(value: 0)
    private let stoppedSem = DispatchSemaphore(value: 0)

    init(generation: UInt64, onEvent: @escaping (UInt64, CGEventType, CGEvent) -> Void) {
        self.generation = generation
        self.onEvent = onEvent
    }

    func start() -> Bool {
        let t = Thread {
            let mask: CGEventMask =
                (1 << CGEventType.mouseMoved.rawValue) |
                (1 << CGEventType.leftMouseDown.rawValue) |
                (1 << CGEventType.rightMouseDown.rawValue) |
                (1 << CGEventType.otherMouseDown.rawValue) |
                (1 << CGEventType.leftMouseDragged.rawValue) |
                (1 << CGEventType.rightMouseDragged.rawValue) |
                (1 << CGEventType.scrollWheel.rawValue) |
                (1 << CGEventType.keyDown.rawValue) |
                (1 << CGEventType.flagsChanged.rawValue)

            let userInfo = Unmanaged.passUnretained(self).toOpaque()
            let tap = CGEvent.tapCreate(
                tap: .cghidEventTap,
                place: .headInsertEventTap,
                options: .listenOnly,
                eventsOfInterest: mask,
                callback: agyEventTapCallback,
                userInfo: userInfo
            ) ?? CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .listenOnly,
                eventsOfInterest: mask,
                callback: agyEventTapCallback,
                userInfo: userInfo
            )

            guard let machPort = tap,
                  let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, machPort, 0) else {
                self.readySem.signal()
                self.stoppedSem.signal()
                return
            }

            let rl = CFRunLoopGetCurrent()
            CFRunLoopAddSource(rl, source, .commonModes)

            self.lock.lock()
            let cancelled = self.cancelRequested
            if !cancelled {
                self.eventTap = machPort
                self.runLoop = rl
                self.startSuccess = true
            }
            self.lock.unlock()

            if !cancelled {
                CGEvent.tapEnable(tap: machPort, enable: true)
            }
            self.readySem.signal()

            if !cancelled {
                while true {
                    self.lock.lock()
                    let shouldStop = self.cancelRequested
                    self.lock.unlock()
                    if shouldStop { break }
                    _ = CFRunLoopRunInMode(.defaultMode, 0.15, true)
                }
            }

            CGEvent.tapEnable(tap: machPort, enable: false)
            CFRunLoopRemoveSource(rl, source, .commonModes)
            CFMachPortInvalidate(machPort)

            self.lock.lock()
            self.eventTap = nil
            self.runLoop = nil
            self.startSuccess = false
            self.lock.unlock()

            self.stoppedSem.signal()
        }
        t.name = "agy-cu.event-tap-\(generation)"
        t.qualityOfService = .userInteractive
        t.start()

        _ = readySem.wait(timeout: .now() + .seconds(1))
        lock.lock()
        let ok = startSuccess && !cancelRequested
        lock.unlock()
        if !ok {
            stop()
        }
        return ok
    }

    func stop() {
        lock.lock()
        cancelRequested = true
        let rl = runLoop
        lock.unlock()

        if let rl {
            CFRunLoopStop(rl)
            _ = stoppedSem.wait(timeout: .now() + .milliseconds(500))
        }
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return eventTap != nil && runLoop != nil && !cancelRequested
    }

    func handleEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let port = eventTap
            let cancelled = cancelRequested
            lock.unlock()
            if let port, !cancelled {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return
        }
        onEvent(generation, type, event)
    }
}

/// Hardware-level listen-only CGEventTap watchdog with random per-session tag,
/// sub-millisecond human-takeover detection, and double-Escape hard kill.
public final class EventTapWatchdog: @unchecked Sendable {
    /// Cryptographically random non-zero 64-bit tag kept strictly in server memory (never exposed over MCP).
    public let sessionSyntheticTag: Int64

    private let lock = NSLock()
    private var armed = false
    private var coexistMode = false
    private var killOnlyMode = false
    private var scopedWindowId: CGWindowID?
    private var scopedWindowFrame: GlobalRect?
    private var scopedWindowPid: pid_t?
    private var cachedFrontmostPid: pid_t = -1
    private var lastLiveFrontmostCheck: ContinuousClock.Instant?
    private var executionDepth: Int = 0
    private var userTookOver = false
    private var hardKilled = false
    private var abortReason: String?
    private var abortDetectedAt: ContinuousClock.Instant?
    private var lastSyntheticActivityWallTime: Date = .distantPast
    private var expectedCursorGlobal: GlobalPoint?
    private var recentEscapeTimes: [ContinuousClock.Instant] = []

    private var generation: UInt64 = 0
    private var worker: TapWorker?
    private var workspaceObserver: NSObjectProtocol?

    /// Optional hook returning the topmost layer-0 CGWindowID at a global point (used to ignore occluded clicks in coexist mode).
    public var topmostWindowAtPointProvider: ((GlobalPoint) -> CGWindowID?)?
    /// Live frontmost PID resolver (bypasses frozen NSWorkspace notifications when CLI blocks on readLine).
    public var frontmostPidProvider: (() -> pid_t)?

    public var tapActive: Bool {
        lock.lock()
        let w = worker
        lock.unlock()
        return w?.isActive ?? false
    }

    public var isExecuting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return executionDepth > 0
    }

    public init() {
        var rnd: UInt64 = 0
        repeat {
            rnd = UInt64.random(in: 1...UInt64.max)
        } while rnd == 0
        self.sessionSyntheticTag = Int64(bitPattern: rnd)
        self.cachedFrontmostPid = AXEngine.liveFrontmostApp()?.processIdentifier ?? NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        self.workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.updateFrontmostPid(app.processIdentifier)
        }
    }

    deinit {
        if let obs = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        stopTap()
    }

    public func updateFrontmostPid(_ pid: pid_t) {
        lock.lock()
        cachedFrontmostPid = pid
        lock.unlock()
    }

    /// Start the background listen-only CGEventTap thread (degrades cleanly to HID idle polling if unavailable).
    @discardableResult
    public func startTap() -> Bool {
        stopTap()

        lock.lock()
        generation &+= 1
        let gen = generation
        lock.unlock()

        let w = TapWorker(generation: gen) { [weak self] cbGen, type, event in
            self?.handleTapEvent(generation: cbGen, type: type, event: event)
        }

        lock.lock()
        self.worker = w
        lock.unlock()

        let ok = w.start()
        if !ok {
            lock.lock()
            if self.generation == gen {
                self.worker = nil
            }
            lock.unlock()
        }
        return ok
    }

    public func stopTap() {
        lock.lock()
        generation &+= 1
        let old = worker
        worker = nil
        lock.unlock()

        old?.stop()
    }

    public func arm(
        coexist: Bool = false,
        scopedWindowId: CGWindowID? = nil,
        scopedPid: pid_t? = nil,
        scopedFrame: GlobalRect? = nil
    ) {
        let curFront = frontmostPidProvider?() ?? AXEngine.liveFrontmostApp()?.processIdentifier ?? NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        lock.lock()
        armed = true
        coexistMode = coexist
        killOnlyMode = false
        self.scopedWindowId = scopedWindowId
        scopedWindowPid = scopedPid
        scopedWindowFrame = scopedFrame
        cachedFrontmostPid = curFront
        lastLiveFrontmostCheck = ContinuousClock.now
        executionDepth = 0
        userTookOver = false
        hardKilled = false
        abortReason = nil
        abortDetectedAt = nil
        recentEscapeTimes.removeAll()
        lastSyntheticActivityWallTime = Date()
        expectedCursorGlobal = nil
        lock.unlock()
    }

    /// Arm watchdog solely for double-Escape (`Esc-Esc`) hard kill during unscoped `cu_chrome` / `cu_apps` jobs.
    public func armKillOnly() {
        lock.lock()
        if armed && !killOnlyMode {
            lock.unlock()
            return
        }
        armed = true
        coexistMode = true
        killOnlyMode = true
        scopedWindowId = nil
        scopedWindowPid = nil
        scopedWindowFrame = nil
        executionDepth = 0
        userTookOver = false
        abortReason = nil
        abortDetectedAt = nil
        lock.unlock()
    }

    public func updateScopedFrame(_ frame: GlobalRect?) {
        lock.lock()
        scopedWindowFrame = frame
        lock.unlock()
    }

    public func reset(preserveHardKill: Bool = false) {
        lock.lock()
        armed = preserveHardKill && hardKilled
        coexistMode = false
        killOnlyMode = preserveHardKill && hardKilled
        scopedWindowId = nil
        scopedWindowPid = nil
        scopedWindowFrame = nil
        executionDepth = 0
        if !preserveHardKill {
            userTookOver = false
            hardKilled = false
            abortReason = nil
            abortDetectedAt = nil
        }
        recentEscapeTimes.removeAll()
        expectedCursorGlobal = nil
        lock.unlock()
    }

    public static func liveCursorGlobal() -> GlobalPoint {
        if let loc = CGEvent(source: nil)?.location {
            return GlobalPoint(x: Double(loc.x), y: Double(loc.y))
        }
        return DisplayGeometry.appKitToGlobal(
            NSEvent.mouseLocation,
            primaryScreenHeight: DisplayGeometry.primaryScreenHeight()
        )
    }

    public func beginExecutionWindow() {
        let cur = EventTapWatchdog.liveCursorGlobal()
        lock.lock()
        executionDepth += 1
        if expectedCursorGlobal == nil {
            expectedCursorGlobal = cur
        }
        lock.unlock()
    }

    public func endExecutionWindow() {
        lock.lock()
        executionDepth = max(0, executionDepth - 1)
        if executionDepth == 0 {
            expectedCursorGlobal = nil
        }
        lock.unlock()
    }

    public func markSyntheticEvent(cursor: GlobalPoint? = nil) {
        lock.lock()
        lastSyntheticActivityWallTime = Date()
        if let cursor {
            expectedCursorGlobal = cursor
        }
        lock.unlock()
    }

    public var isHardKilled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return hardKilled
    }

    public var lastAbortInstant: ContinuousClock.Instant? {
        lock.lock()
        defer { lock.unlock() }
        return abortDetectedAt
    }

    /// Inject an untagged event directly for unit-testing tap logic without posting HID events.
    public func injectSyntheticTestCallback(
        isTagged: Bool,
        isEscapeKeyDown: Bool,
        isAutorepeat: Bool = false,
        isMouseClick: Bool,
        isScrollOrDrag: Bool = false,
        isKeyDown: Bool = false,
        mouseGlobal: GlobalPoint? = nil,
        frontmostPidOverride: pid_t? = nil,
        topmostWindowIdOverride: CGWindowID? = nil
    ) {
        let now = ContinuousClock.now
        processIncomingEvent(
            isTagged: isTagged,
            isEscapeKeyDown: isEscapeKeyDown && !isAutorepeat,
            isKeyboardAction: isKeyDown,
            isPointerAction: (isMouseClick || isScrollOrDrag),
            isMouseMoved: mouseGlobal != nil && !isMouseClick && !isEscapeKeyDown && !isScrollOrDrag && !isKeyDown,
            locationGlobal: mouseGlobal,
            frontmostPidOverride: frontmostPidOverride,
            topmostWindowIdOverride: topmostWindowIdOverride,
            now: now
        )
    }

    private func handleTapEvent(generation cbGen: UInt64, type: CGEventType, event: CGEvent) {
        lock.lock()
        let activeGen = self.generation
        lock.unlock()
        guard cbGen == activeGen else { return }

        let tag = event.getIntegerValueField(.eventSourceUserData)
        let isTagged = (tag == sessionSyntheticTag)
        let isKeyDown = (type == .keyDown)
        let keyCode = isKeyDown ? Int(event.getIntegerValueField(.keyboardEventKeycode)) : -1
        let isAutorepeat = isKeyDown && (event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        let isEscape = isKeyDown && (keyCode == Int(kVK_Escape)) && !isAutorepeat
        let isKeyboardAction = (isKeyDown && keyCode != Int(kVK_Escape)) || (type == .flagsChanged)
        let isPointerAction =
            type == .leftMouseDown ||
            type == .rightMouseDown ||
            type == .otherMouseDown ||
            type == .leftMouseDragged ||
            type == .rightMouseDragged ||
            type == .scrollWheel
        let isMouseMoved = (type == .mouseMoved)
        let loc = event.location
        let globalLoc = GlobalPoint(x: Double(loc.x), y: Double(loc.y))

        processIncomingEvent(
            isTagged: isTagged,
            isEscapeKeyDown: isEscape,
            isKeyboardAction: isKeyboardAction,
            isPointerAction: isPointerAction,
            isMouseMoved: isMouseMoved,
            locationGlobal: globalLoc,
            frontmostPidOverride: nil,
            now: ContinuousClock.now
        )
    }

    private static func defaultTopmostWindowAtPoint(_ pt: GlobalPoint) -> CGWindowID? {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let cgPt = pt.cgPoint
        for entry in list {
            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer == 0 else { continue }
            guard let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.contains(cgPt),
                  let wid = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value else {
                continue
            }
            return CGWindowID(wid)
        }
        return nil
    }

    private func processIncomingEvent(
        isTagged: Bool,
        isEscapeKeyDown: Bool,
        isKeyboardAction: Bool,
        isPointerAction: Bool,
        isMouseMoved: Bool,
        locationGlobal: GlobalPoint?,
        frontmostPidOverride: pid_t?,
        topmostWindowIdOverride: CGWindowID? = nil,
        now: ContinuousClock.Instant
    ) {
        guard !isTagged else { return }

        lock.lock()
        let isArmed = armed
        let isCoexist = coexistMode
        let isKillOnly = killOnlyMode
        let depth = executionDepth
        let sWinId = scopedWindowId
        let sFrame = scopedWindowFrame
        let sPid = scopedWindowPid
        let cachedFront = cachedFrontmostPid
        let lastFrontCheck = lastLiveFrontmostCheck
        let customTopProvider = topmostWindowAtPointProvider
        let customFrontProvider = frontmostPidProvider
        lock.unlock()

        guard isArmed else { return }

        // Resolve occlusion OUTSIDE self.lock only if a coexist pointer event hits inside scopedWindowFrame.
        var pointerHitsUnoccludedScopedWindow = false
        if isCoexist && !isKillOnly && !isEscapeKeyDown && depth > 0 && isPointerAction,
           let loc = locationGlobal, let frame = sFrame,
           loc.x >= frame.x && loc.x <= frame.maxX && loc.y >= frame.y && loc.y <= frame.maxY {
            if let sWinId {
                let topWid = topmostWindowIdOverride
                    ?? customTopProvider?(loc)
                    ?? EventTapWatchdog.defaultTopmostWindowAtPoint(loc)
                pointerHitsUnoccludedScopedWindow = (topWid == nil || topWid == sWinId)
            } else {
                pointerHitsUnoccludedScopedWindow = true
            }
        }

        // Resolve live frontmost PID OUTSIDE self.lock on coexist keyboard events (fixes stale NSWorkspace in stdio CLI mode, Finding #7).
        var resolvedFrontmostPid = frontmostPidOverride ?? cachedFront
        if frontmostPidOverride == nil && isCoexist && !isKillOnly && !isEscapeKeyDown && depth > 0 && isKeyboardAction && sPid != nil {
            let needsRefresh: Bool = {
                if customFrontProvider != nil { return true }
                guard let lastFrontCheck else { return true }
                let d = lastFrontCheck.duration(to: now)
                let ms = Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
                return ms > 50.0
            }()
            if needsRefresh {
                let livePid = customFrontProvider?() ?? AXEngine.liveFrontmostApp()?.processIdentifier ?? cachedFront
                resolvedFrontmostPid = livePid
                lock.lock()
                cachedFrontmostPid = livePid
                lastLiveFrontmostCheck = now
                lock.unlock()
            }
        }

        lock.lock()
        defer { lock.unlock() }
        guard armed else { return }

        // Double-Escape hard kill (ignoring key auto-repeat) works anytime the session is armed, even in coexist/kill-only mode!
        if isEscapeKeyDown {
            recentEscapeTimes.append(now)
            recentEscapeTimes.removeAll { prev in
                let d = prev.duration(to: now)
                return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 > 0.65
            }
            if recentEscapeTimes.count >= 2 {
                hardKilled = true
                userTookOver = true
                abortDetectedAt = now
                abortReason = "Double-Escape hard kill triggered by human. Session released."
            }
            return
        }

        if isKillOnly { return }

        // During active execution, enforce human-takeover invariants.
        guard executionDepth > 0 else { return }

        if coexistMode {
            // Coexistence mode: human is free to type and click in OTHER windows (including foreground windows overlapping the scoped frame).
            if isPointerAction {
                if pointerHitsUnoccludedScopedWindow {
                    userTookOver = true
                    if abortDetectedAt == nil { abortDetectedAt = now }
                    abortReason = "Human clicked or scrolled inside scoped background window."
                }
                return
            }
            if isKeyboardAction, let sPid {
                if resolvedFrontmostPid == sPid {
                    userTookOver = true
                    if abortDetectedAt == nil { abortDetectedAt = now }
                    abortReason = "Human typed while scoped background app was frontmost."
                }
                return
            }
            return
        }

        if isKeyboardAction || isPointerAction {
            userTookOver = true
            if abortDetectedAt == nil { abortDetectedAt = now }
            abortReason = "Untagged human keyboard/mouse/scroll input detected during execution."
            return
        }

        if isMouseMoved, let loc = locationGlobal, let expected = expectedCursorGlobal {
            let dx = loc.x - expected.x
            let dy = loc.y - expected.y
            let dist = sqrt(dx * dx + dy * dy)
            if dist > 25.0 {
                userTookOver = true
                if abortDetectedAt == nil { abortDetectedAt = now }
                abortReason = "Untagged human mouse movement detected (\(Int(dist))pt from expected cursor)."
            }
        }
    }

    /// Check atomic tap flags + fallback HID idle/cursor displacement check.
    public func checkForUserTakeover(
        currentMouseGlobal: GlobalPoint? = nil,
        keyIdleSeconds: TimeInterval? = nil,
        mouseIdleSeconds: TimeInterval? = nil
    ) throws {
        lock.lock()
        let isArmed = armed
        let isCoexist = coexistMode
        let killed = hardKilled
        let tookOver = userTookOver
        let reason = abortReason
        let expected = expectedCursorGlobal
        let lastSynth = lastSyntheticActivityWallTime
        let hasTap = (worker?.isActive ?? false)
        lock.unlock()

        if killed {
            throw CUError(.sessionReleased, reason ?? "Session hard-killed via double-Escape. Call cu_scope to start a new session.")
        }
        guard isArmed else { return }

        if tookOver {
            throw CUError(.userTookOver, reason ?? "Human input detected. Aborting; re-run cu_scope to resume.")
        }

        if !isCoexist, let expected {
            let actual = currentMouseGlobal ?? EventTapWatchdog.liveCursorGlobal()
            let dx = actual.x - expected.x
            let dy = actual.y - expected.y
            let dist = sqrt(dx * dx + dy * dy)
            if dist > 40.0 {
                throw CUError(
                    .userTookOver,
                    "Human mouse movement detected (\(Int(dist))pt away from expected position). Aborting action; re-run cu_scope to resume.",
                    details: ["distance_pt": Int(dist)]
                )
            }
        }

        if !isCoexist && !hasTap {
            let sinceSynth = Date().timeIntervalSince(lastSynth)
            if sinceSynth > 0.35 {
                let kIdle = keyIdleSeconds ?? CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
                let mIdle = mouseIdleSeconds ?? CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDown)
                if kIdle < 0.25 || mIdle < 0.25 {
                    throw CUError(
                        .userTookOver,
                        "Human keyboard/mouse input detected during active session. Aborting; re-run cu_scope to resume."
                    )
                }
            }
        }
    }
}
