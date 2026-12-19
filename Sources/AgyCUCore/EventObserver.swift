import ApplicationServices
import Foundation

private func agyAXObserverCallback(
    observer: AXObserver,
    element: AXUIElement,
    notification: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let worker = Unmanaged<ObserverWorker>.fromOpaque(refcon).takeUnretainedValue()
    worker.handleCallback(notification: notification as String)
}

/// Internal worker owned by `EventObserver` so `EventObserver.deinit` is never retain-cycled
/// and always stops the background CFRunLoop deterministically.
private final class ObserverWorker: @unchecked Sendable {
    let generation: UInt64
    private let pid: pid_t
    private let axWindow: AXUIElement
    private let condition: NSCondition
    private let onNotify: (UInt64, String) -> Void

    private var runLoop: CFRunLoop?
    private var observer: AXObserver?
    private var startSuccess: Bool = false
    private let readySem = DispatchSemaphore(value: 0)
    private let stoppedSem = DispatchSemaphore(value: 0)
    private var cancelRequested = false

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

    init(
        generation: UInt64,
        pid: pid_t,
        axWindow: AXUIElement,
        condition: NSCondition,
        onNotify: @escaping (UInt64, String) -> Void
    ) {
        self.generation = generation
        self.pid = pid
        self.axWindow = axWindow
        self.condition = condition
        self.onNotify = onNotify
    }

    func start() -> Bool {
        let t = Thread {
            var obs: AXObserver?
            let err = AXObserverCreate(self.pid, agyAXObserverCallback, &obs)
            guard err == .success, let observer = obs else {
                self.readySem.signal()
                self.stoppedSem.signal()
                return
            }

            let refcon = Unmanaged.passUnretained(self).toOpaque()
            let appEl = AXUIElementCreateApplication(self.pid)
            for notif in ObserverWorker.observedNotifications {
                AXObserverAddNotification(observer, self.axWindow, notif as CFString, refcon)
                AXObserverAddNotification(observer, appEl, notif as CFString, refcon)
            }

            let rl = CFRunLoopGetCurrent()
            let source = AXObserverGetRunLoopSource(observer)
            CFRunLoopAddSource(rl, source, .defaultMode)

            self.condition.lock()
            let cancelled = self.cancelRequested
            if !cancelled {
                self.observer = observer
                self.runLoop = rl
                self.startSuccess = true
            }
            self.condition.unlock()

            self.readySem.signal()

            if !cancelled {
                while true {
                    self.condition.lock()
                    let shouldStop = self.cancelRequested
                    self.condition.unlock()
                    if shouldStop { break }
                    _ = CFRunLoopRunInMode(.defaultMode, 0.15, true)
                }
            }

            CFRunLoopRemoveSource(rl, source, .defaultMode)
            for notif in ObserverWorker.observedNotifications {
                AXObserverRemoveNotification(observer, self.axWindow, notif as CFString)
                AXObserverRemoveNotification(observer, appEl, notif as CFString)
            }

            self.condition.lock()
            self.observer = nil
            self.runLoop = nil
            self.startSuccess = false
            self.condition.unlock()

            self.stoppedSem.signal()
        }
        t.name = "agy-cu.ax-observer-\(generation)"
        t.qualityOfService = .userInteractive
        t.start()

        _ = readySem.wait(timeout: .now() + .seconds(1))
        condition.lock()
        let ok = startSuccess && !cancelRequested
        condition.unlock()
        if !ok {
            stop()
        }
        return ok
    }

    func stop() {
        condition.lock()
        cancelRequested = true
        let rl = runLoop
        condition.unlock()

        if let rl {
            CFRunLoopStop(rl)
            _ = stoppedSem.wait(timeout: .now() + .milliseconds(500))
        }
    }

    var isActive: Bool {
        condition.lock()
        defer { condition.unlock() }
        return observer != nil && runLoop != nil && !cancelRequested
    }

    func handleCallback(notification: String) {
        onNotify(generation, notification)
    }
}

/// Event-driven AXObserver running on a dedicated CFRunLoop thread to replace blind `usleep` waits.
public final class EventObserver: @unchecked Sendable {
    private let condition = NSCondition()
    private var seq: UInt64 = 0
    private var notificationCountValue: UInt64 = 0
    private var generation: UInt64 = 0
    private var lastNotification: String?
    private var worker: ObserverWorker?
    private var onGeometryChanged: (() -> Void)?

    public init() {}

    deinit {
        stop()
    }

    /// Start observing `pid` and `axWindow` on a dedicated CFRunLoop thread.
    @discardableResult
    public func start(pid: pid_t, axWindow: AXUIElement, onGeometryChanged: @escaping () -> Void) -> Bool {
        stop()

        condition.lock()
        generation &+= 1
        let gen = generation
        self.onGeometryChanged = onGeometryChanged
        self.notificationCountValue = 0
        condition.unlock()

        let newWorker = ObserverWorker(
            generation: gen,
            pid: pid,
            axWindow: axWindow,
            condition: condition
        ) { [weak self] cbGen, notification in
            self?.handleWorkerNotification(generation: cbGen, notification: notification)
        }

        condition.lock()
        self.worker = newWorker
        condition.unlock()

        let ok = newWorker.start()
        if !ok {
            condition.lock()
            if self.generation == gen {
                self.worker = nil
            }
            condition.unlock()
        }
        return ok
    }

    public func stop() {
        condition.lock()
        generation &+= 1
        let oldWorker = worker
        worker = nil
        onGeometryChanged = nil
        condition.unlock()

        oldWorker?.stop()
    }

    public var isRunning: Bool {
        condition.lock()
        let w = worker
        condition.unlock()
        return w?.isActive ?? false
    }

    public func currentSequence() -> UInt64 {
        condition.lock()
        defer { condition.unlock() }
        return seq
    }

    public func notificationCount() -> UInt64 {
        condition.lock()
        defer { condition.unlock() }
        return notificationCountValue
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

    private func handleWorkerNotification(generation cbGen: UInt64, notification: String) {
        var geomCallback: (() -> Void)?
        condition.lock()
        guard cbGen == self.generation else {
            condition.unlock()
            return
        }
        seq &+= 1
        notificationCountValue &+= 1
        lastNotification = notification
        if notification == (kAXMovedNotification as String) ||
           notification == (kAXResizedNotification as String) {
            geomCallback = onGeometryChanged
        }
        condition.broadcast()
        condition.unlock()

        geomCallback?()
    }
}
