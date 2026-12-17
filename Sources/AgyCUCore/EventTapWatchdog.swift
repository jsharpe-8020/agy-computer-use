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
    let watchdog = Unmanaged<EventTapWatchdog>.fromOpaque(userInfo).takeUnretainedValue()
    watchdog.handleTapEvent(type: type, event: event)
    return Unmanaged.passUnretained(event)
}

/// Hardware-level listen-only CGEventTap watchdog with random per-session tag,
/// sub-millisecond human-takeover detection, and double-Escape hard kill.
public final class EventTapWatchdog: @unchecked Sendable {
    /// Cryptographically random non-zero 64-bit tag kept strictly in server memory (never exposed over MCP).
    public let sessionSyntheticTag: Int64

    private let lock = NSLock()
    private var armed = false
    private var executing = false
    private var userTookOver = false
    private var hardKilled = false
    private var abortReason: String?
    private var abortDetectedAt: ContinuousClock.Instant?
    private var lastSyntheticActivityWallTime: Date = .distantPast
    private var expectedCursorGlobal: GlobalPoint?
    private var recentEscapeTimes: [ContinuousClock.Instant] = []

    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var eventTap: CFMachPort?
    private var stoppedSem: DispatchSemaphore?
    private(set) public var tapActive: Bool = false

    public init() {
        var rnd: UInt64 = 0
        repeat {
            rnd = UInt64.random(in: 1...UInt64.max)
        } while rnd == 0
        self.sessionSyntheticTag = Int64(bitPattern: rnd)
    }

    deinit {
        stopTap()
    }

    /// Start the background listen-only CGEventTap thread (degrades cleanly to HID idle polling if unavailable).
    @discardableResult
    public func startTap() -> Bool {
        stopTap()

        let readySem = DispatchSemaphore(value: 0)
        let doneSem = DispatchSemaphore(value: 0)

        lock.lock()
        self.stoppedSem = doneSem
        lock.unlock()

        let t = Thread { [weak self] in
            guard let self else {
                readySem.signal()
                doneSem.signal()
                return
            }

            let mask: CGEventMask =
                (1 << CGEventType.mouseMoved.rawValue) |
                (1 << CGEventType.leftMouseDown.rawValue) |
                (1 << CGEventType.rightMouseDown.rawValue) |
                (1 << CGEventType.keyDown.rawValue)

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
                self.lock.lock()
                self.tapActive = false
                self.lock.unlock()
                readySem.signal()
                doneSem.signal()
                return
            }

            let rl = CFRunLoopGetCurrent()
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: machPort, enable: true)

            self.lock.lock()
            self.eventTap = machPort
            self.tapRunLoop = rl
            self.tapActive = true
            self.lock.unlock()

            readySem.signal()
            CFRunLoopRun()

            CGEvent.tapEnable(tap: machPort, enable: false)
            CFRunLoopRemoveSource(rl, source, .commonModes)
            CFMachPortInvalidate(machPort)

            self.lock.lock()
            self.eventTap = nil
            self.tapRunLoop = nil
            self.tapActive = false
            self.lock.unlock()

            doneSem.signal()
        }
        t.name = "agy-cu.event-tap"
        t.qualityOfService = .userInteractive
        self.tapThread = t
        t.start()

        _ = readySem.wait(timeout: .now() + .seconds(1))
        lock.lock()
        let active = tapActive
        lock.unlock()
        return active
    }

    public func stopTap() {
        lock.lock()
        let rl = tapRunLoop
        let doneSem = stoppedSem
        tapRunLoop = nil
        stoppedSem = nil
        lock.unlock()

        if let rl {
            CFRunLoopStop(rl)
            _ = doneSem?.wait(timeout: .now() + .milliseconds(500))
        }
        tapThread = nil
    }

    public func arm() {
        lock.lock()
        armed = true
        executing = false
        userTookOver = false
        hardKilled = false
        abortReason = nil
        abortDetectedAt = nil
        recentEscapeTimes.removeAll()
        lastSyntheticActivityWallTime = Date()
        expectedCursorGlobal = nil
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        armed = false
        executing = false
        userTookOver = false
        hardKilled = false
        abortReason = nil
        abortDetectedAt = nil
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
        executing = true
        expectedCursorGlobal = cur
        lock.unlock()
    }

    public func endExecutionWindow() {
        lock.lock()
        executing = false
        expectedCursorGlobal = nil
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
    public func injectSyntheticTestCallback(isTagged: Bool, isEscapeKeyDown: Bool, isMouseClick: Bool, mouseGlobal: GlobalPoint? = nil) {
        let now = ContinuousClock.now
        processIncomingEvent(
            isTagged: isTagged,
            isEscapeKeyDown: isEscapeKeyDown,
            isKeyDown: isEscapeKeyDown,
            isMouseButtonDown: isMouseClick,
            isMouseMoved: mouseGlobal != nil && !isMouseClick && !isEscapeKeyDown,
            locationGlobal: mouseGlobal,
            now: now
        )
    }

    fileprivate func handleTapEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let port = eventTap
            lock.unlock()
            if let port {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return
        }

        let tag = event.getIntegerValueField(.eventSourceUserData)
        let isTagged = (tag == sessionSyntheticTag)
        let isKeyDown = (type == .keyDown)
        let keyCode = isKeyDown ? Int(event.getIntegerValueField(.keyboardEventKeycode)) : -1
        let isEscape = isKeyDown && (keyCode == Int(kVK_Escape))
        let isMouseDown = (type == .leftMouseDown || type == .rightMouseDown)
        let isMouseMoved = (type == .mouseMoved)
        let loc = event.location
        let globalLoc = GlobalPoint(x: Double(loc.x), y: Double(loc.y))

        processIncomingEvent(
            isTagged: isTagged,
            isEscapeKeyDown: isEscape,
            isKeyDown: isKeyDown,
            isMouseButtonDown: isMouseDown,
            isMouseMoved: isMouseMoved,
            locationGlobal: globalLoc,
            now: ContinuousClock.now
        )
    }

    private func processIncomingEvent(
        isTagged: Bool,
        isEscapeKeyDown: Bool,
        isKeyDown: Bool,
        isMouseButtonDown: Bool,
        isMouseMoved: Bool,
        locationGlobal: GlobalPoint?,
        now: ContinuousClock.Instant
    ) {
        guard !isTagged else { return }

        lock.lock()
        defer { lock.unlock() }
        guard armed else { return }

        // Double-Escape hard kill works anytime the session is armed!
        // Single Escape records timestamp without prematurely tripping USER_TOOK_OVER before Escape #2 arrives.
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

        // During active execution, any untagged key, click, or significant cursor jump (>25pt) aborts immediately.
        guard executing else { return }

        if isKeyDown || isMouseButtonDown {
            userTookOver = true
            if abortDetectedAt == nil { abortDetectedAt = now }
            abortReason = isKeyDown
                ? "Untagged human keyboard input detected during execution."
                : "Untagged human mouse click detected during execution."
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
        let killed = hardKilled
        let tookOver = userTookOver
        let reason = abortReason
        let expected = expectedCursorGlobal
        let lastSynth = lastSyntheticActivityWallTime
        let hasTap = tapActive
        lock.unlock()

        if killed {
            throw CUError(.sessionReleased, reason ?? "Session hard-killed via double-Escape. Call cu_scope to start a new session.")
        }
        guard isArmed else { return }

        if tookOver {
            throw CUError(.userTookOver, reason ?? "Human input detected. Aborting; re-run cu_scope to resume.")
        }

        // Cursor displacement check (always active if we positioned the cursor or entered execution window)
        if let expected {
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

        // Fallback HID idle check when CGEventTap is unavailable
        if !hasTap {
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
