import ApplicationServices
import Foundation

private func agyAXObserverCallback(
    observer: AXObserver,
    element: AXUIElement,
    notification: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let owner = Unmanaged<EventObserver>.fromOpaque(refcon).takeUnretainedValue()
    owner.handleCallback(notification: notification as String)
}

/// Event-driven AXObserver running on a dedicated CFRunLoop thread to replace blind `usleep` waits.
public final class EventObserver: @unchecked Sendable {
    private let condition = NSCondition()
    private var seq: UInt64 = 0
    private var lastNotification: String?
    private var lastEventTime: ContinuousClock.Instant?

    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var observer: AXObserver?
    private var stoppedSem: DispatchSemaphore?
    private var activePid: pid_t = 0
    private var onGeometryChanged: (() -> Void)?

    private static let observedNotifications: [String] = [
        kAXValueChangedNotification as String,
        kAXTitleChangedNotification as String,
        kAXFocusedUIElementChangedNotification as String,
        kAXUIElementDestroyedNotification as String,
        kAXMovedNotification as String,
        kAXResizedNotification as String,
        kAXLayoutChangedNotification as String,
        kAXWindowCreatedNotification as String
    ]

    public init() {}

    deinit {
        stop()
    }

    /// Start observing `pid` and `axWindow` on a dedicated CFRunLoop thread.
    @discardableResult
    public func start(pid: pid_t, axWindow: AXUIElement, onGeometryChanged: @escaping () -> Void) -> Bool {
        stop()

        let readySem = DispatchSemaphore(value: 0)
        let doneSem = DispatchSemaphore(value: 0)
        var startOK = false

        condition.lock()
        self.activePid = pid
        self.onGeometryChanged = onGeometryChanged
        self.stoppedSem = doneSem
        condition.unlock()

        let t = Thread { [weak self] in
            guard let self else {
                readySem.signal()
                doneSem.signal()
                return
            }

            var obs: AXObserver?
            let err = AXObserverCreate(pid, agyAXObserverCallback, &obs)
            guard err == .success, let observer = obs else {
                readySem.signal()
                doneSem.signal()
                return
            }

            let refcon = Unmanaged.passUnretained(self).toOpaque()
            let appEl = AXUIElementCreateApplication(pid)
            for notif in EventObserver.observedNotifications {
                AXObserverAddNotification(observer, axWindow, notif as CFString, refcon)
                AXObserverAddNotification(observer, appEl, notif as CFString, refcon)
            }

            let rl = CFRunLoopGetCurrent()
            let source = AXObserverGetRunLoopSource(observer)
            CFRunLoopAddSource(rl, source, .defaultMode)

            self.condition.lock()
            self.observer = observer
            self.runLoop = rl
            self.condition.unlock()

            startOK = true
            readySem.signal()

            CFRunLoopRun()

            CFRunLoopRemoveSource(rl, source, .defaultMode)
            for notif in EventObserver.observedNotifications {
                AXObserverRemoveNotification(observer, axWindow, notif as CFString)
                AXObserverRemoveNotification(observer, appEl, notif as CFString)
            }

            self.condition.lock()
            self.observer = nil
            self.runLoop = nil
            self.condition.unlock()

            doneSem.signal()
        }
        t.name = "agy-cu.ax-observer"
        t.qualityOfService = .userInteractive
        self.thread = t
        t.start()

        _ = readySem.wait(timeout: .now() + .seconds(1))
        return startOK
    }

    public func stop() {
        condition.lock()
        let rl = runLoop
        let doneSem = stoppedSem
        onGeometryChanged = nil
        activePid = 0
        runLoop = nil
        stoppedSem = nil
        condition.unlock()

        if let rl {
            CFRunLoopStop(rl)
            _ = doneSem?.wait(timeout: .now() + .milliseconds(500))
        }
        thread = nil
    }

    public var isRunning: Bool {
        condition.lock()
        defer { condition.unlock() }
        return observer != nil && runLoop != nil
    }

    /// Snapshot current notification sequence counter before emitting an OS action.
    public func currentSequence() -> UInt64 {
        condition.lock()
        defer { condition.unlock() }
        return seq
    }

    /// Wait until an AX mutation notification fires after `sinceSeq`, or until `timeoutMs` expires.
    public func waitForNotification(since sinceSeq: UInt64, timeoutMs: Int) -> (fired: Bool, notification: String?, elapsedMs: Double) {
        let clock = ContinuousClock()
        let start = clock.now
        let clampedMs = max(1, min(5000, timeoutMs))
        let deadline = Date().addingTimeInterval(Double(clampedMs) / 1000.0)

        condition.lock()
        while seq == sinceSeq {
            if !condition.wait(until: deadline) {
                break
            }
        }
        let fired = seq > sinceSeq
        let notif = fired ? lastNotification : nil
        condition.unlock()

        let dur = start.duration(to: clock.now)
        let ms = Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15
        return (fired, notif, ms)
    }

    fileprivate func handleCallback(notification: String) {
        var geomCallback: (() -> Void)?
        condition.lock()
        seq &+= 1
        lastNotification = notification
        lastEventTime = ContinuousClock.now
        if notification == (kAXMovedNotification as String) ||
           notification == (kAXResizedNotification as String) {
            geomCallback = onGeometryChanged
        }
        condition.broadcast()
        condition.unlock()

        geomCallback?()
    }
}
