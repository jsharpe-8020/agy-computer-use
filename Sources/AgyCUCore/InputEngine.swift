import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

public enum MouseButtonType: String, Sendable {
    case left
    case right
    case middle
}

/// Multi-type NSPasteboard snapshot & deterministic restore guard.
public enum ClipboardGuard {
    public struct Snapshot {
        public let items: [[String: Data]]
    }

    public static func capture(pasteboard: NSPasteboard = .general) -> Snapshot {
        guard let pbItems = pasteboard.pasteboardItems else {
            return Snapshot(items: [])
        }
        var saved: [[String: Data]] = []
        for item in pbItems {
            var dict: [String: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type.rawValue] = data
                }
            }
            if !dict.isEmpty {
                saved.append(dict)
            }
        }
        return Snapshot(items: saved)
    }

    public static func restore(_ snapshot: Snapshot, pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        guard !snapshot.items.isEmpty else { return }
        let newItems: [NSPasteboardItem] = snapshot.items.map { dict in
            let item = NSPasteboardItem()
            for (rawType, data) in dict {
                item.setData(data, forType: NSPasteboard.PasteboardType(rawType))
            }
            return item
        }
        pasteboard.writeObjects(newItems)
    }

    /// Execute `body` with temporary clipboard contents, restoring original multi-type items unless modified externally.
    public static func withTemporaryText<T>(
        _ text: String,
        pasteboard: NSPasteboard = .general,
        body: () throws -> T
    ) rethrows -> T {
        let snapshot = capture(pasteboard: pasteboard)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let writtenChangeCount = pasteboard.changeCount
        defer {
            if pasteboard.changeCount == writtenChangeCount {
                restore(snapshot, pasteboard: pasteboard)
            }
        }
        return try body()
    }
}

/// Complete macOS virtual keycode + modifier parser.
public enum KeyMap {
    public struct KeyStroke {
        public let keyCode: CGKeyCode
        public let flags: CGEventFlags
    }

    private static let keyCodes: [String: CGKeyCode] = [
        "a": CGKeyCode(kVK_ANSI_A), "b": CGKeyCode(kVK_ANSI_B), "c": CGKeyCode(kVK_ANSI_C),
        "d": CGKeyCode(kVK_ANSI_D), "e": CGKeyCode(kVK_ANSI_E), "f": CGKeyCode(kVK_ANSI_F),
        "g": CGKeyCode(kVK_ANSI_G), "h": CGKeyCode(kVK_ANSI_H), "i": CGKeyCode(kVK_ANSI_I),
        "j": CGKeyCode(kVK_ANSI_J), "k": CGKeyCode(kVK_ANSI_K), "l": CGKeyCode(kVK_ANSI_L),
        "m": CGKeyCode(kVK_ANSI_M), "n": CGKeyCode(kVK_ANSI_N), "o": CGKeyCode(kVK_ANSI_O),
        "p": CGKeyCode(kVK_ANSI_P), "q": CGKeyCode(kVK_ANSI_Q), "r": CGKeyCode(kVK_ANSI_R),
        "s": CGKeyCode(kVK_ANSI_S), "t": CGKeyCode(kVK_ANSI_T), "u": CGKeyCode(kVK_ANSI_U),
        "v": CGKeyCode(kVK_ANSI_V), "w": CGKeyCode(kVK_ANSI_W), "x": CGKeyCode(kVK_ANSI_X),
        "y": CGKeyCode(kVK_ANSI_Y), "z": CGKeyCode(kVK_ANSI_Z),
        "0": CGKeyCode(kVK_ANSI_0), "1": CGKeyCode(kVK_ANSI_1), "2": CGKeyCode(kVK_ANSI_2),
        "3": CGKeyCode(kVK_ANSI_3), "4": CGKeyCode(kVK_ANSI_4), "5": CGKeyCode(kVK_ANSI_5),
        "6": CGKeyCode(kVK_ANSI_6), "7": CGKeyCode(kVK_ANSI_7), "8": CGKeyCode(kVK_ANSI_8),
        "9": CGKeyCode(kVK_ANSI_9),
        "-": CGKeyCode(kVK_ANSI_Minus), "minus": CGKeyCode(kVK_ANSI_Minus),
        "=": CGKeyCode(kVK_ANSI_Equal), "equal": CGKeyCode(kVK_ANSI_Equal),
        "[": CGKeyCode(kVK_ANSI_LeftBracket), "]": CGKeyCode(kVK_ANSI_RightBracket),
        "\\": CGKeyCode(kVK_ANSI_Backslash), ";": CGKeyCode(kVK_ANSI_Semicolon),
        "'": CGKeyCode(kVK_ANSI_Quote), ",": CGKeyCode(kVK_ANSI_Comma),
        ".": CGKeyCode(kVK_ANSI_Period), "/": CGKeyCode(kVK_ANSI_Slash),
        "`": CGKeyCode(kVK_ANSI_Grave),
        "return": CGKeyCode(kVK_Return), "enter": CGKeyCode(kVK_Return),
        "tab": CGKeyCode(kVK_Tab), "space": CGKeyCode(kVK_Space),
        "delete": CGKeyCode(kVK_Delete), "backspace": CGKeyCode(kVK_Delete),
        "forwarddelete": CGKeyCode(kVK_ForwardDelete),
        "escape": CGKeyCode(kVK_Escape), "esc": CGKeyCode(kVK_Escape),
        "left": CGKeyCode(kVK_LeftArrow), "right": CGKeyCode(kVK_RightArrow),
        "up": CGKeyCode(kVK_UpArrow), "down": CGKeyCode(kVK_DownArrow),
        "home": CGKeyCode(kVK_Home), "end": CGKeyCode(kVK_End),
        "pageup": CGKeyCode(kVK_PageUp), "pagedown": CGKeyCode(kVK_PageDown),
        "f1": CGKeyCode(kVK_F1), "f2": CGKeyCode(kVK_F2), "f3": CGKeyCode(kVK_F3),
        "f4": CGKeyCode(kVK_F4), "f5": CGKeyCode(kVK_F5), "f6": CGKeyCode(kVK_F6),
        "f7": CGKeyCode(kVK_F7), "f8": CGKeyCode(kVK_F8), "f9": CGKeyCode(kVK_F9),
        "f10": CGKeyCode(kVK_F10), "f11": CGKeyCode(kVK_F11), "f12": CGKeyCode(kVK_F12)
    ]

    public static func parseModifiers(_ mods: [String]) throws -> CGEventFlags {
        var flags: CGEventFlags = []
        for raw in mods {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt", "option", "alt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            case "":
                continue
            default:
                throw CUError(.invalidParams, "Unknown modifier key '\(raw)'. Expected cmd, shift, opt, or ctrl.")
            }
        }
        return flags
    }

    public static func parseCombo(_ combo: String) throws -> KeyStroke {
        let tokens = combo
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else {
            throw CUError(.invalidParams, "Key combo cannot be empty.")
        }

        var flags: CGEventFlags = []
        var keyToken: String?

        for tok in tokens {
            switch tok {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt", "option", "alt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            default:
                if keyToken != nil {
                    throw CUError(.invalidParams, "Key combo '\(combo)' has multiple non-modifier keys.")
                }
                keyToken = tok
            }
        }

        guard let finalKey = keyToken, let code = keyCodes[finalKey] else {
            throw CUError(.invalidParams, "Unsupported key in combo '\(combo)'.")
        }
        return KeyStroke(keyCode: code, flags: flags)
    }
}

/// Synthetic input engine using per-session randomly tagged CGEvents, focus activation, and clipboard preservation.
public final class InputEngine {
    private let source: CGEventSource?
    public let watchdog: EventTapWatchdog

    public init(watchdog: EventTapWatchdog = EventTapWatchdog()) {
        self.source = CGEventSource(stateID: .hidSystemState)
        self.watchdog = watchdog
    }

    public func currentCursorGlobal() -> GlobalPoint {
        if let loc = CGEvent(source: nil)?.location {
            return GlobalPoint(x: Double(loc.x), y: Double(loc.y))
        }
        return DisplayGeometry.appKitToGlobal(
            NSEvent.mouseLocation,
            primaryScreenHeight: DisplayGeometry.primaryScreenHeight()
        )
    }

    /// Bring target application to front and raise the scoped window when needed for synthetic CGEvent input.
    @discardableResult
    public func focusAppAndWindow(pid: pid_t, axWindow: AXUIElement) -> Bool {
        let alreadyFront = AXEngine.liveFrontmostApp()?.processIdentifier == pid
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        let ok = alreadyFront ? true : app.activate(options: [])
        _ = AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
        if !alreadyFront {
            usleep(25_000)
        }
        return ok
    }

    public func click(
        at point: GlobalPoint,
        button: MouseButtonType = .left,
        count: Int = 1,
        modifiers: CGEventFlags = [],
        restoreCursor: Bool = true
    ) throws {
        try watchdog.checkForUserTakeover()
        let prevCursor = currentCursorGlobal()

        let (downType, upType, cgButton): (CGEventType, CGEventType, CGMouseButton) = {
            switch button {
            case .left: return (.leftMouseDown, .leftMouseUp, .left)
            case .right: return (.rightMouseDown, .rightMouseUp, .right)
            case .middle: return (.otherMouseDown, .otherMouseUp, .center)
            }
        }()

        postMouseMove(to: point)
        usleep(4_000)

        let clicks = max(1, min(3, count))
        for clickIndex in 1...clicks {
            try watchdog.checkForUserTakeover()
            guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point.cgPoint, mouseButton: cgButton),
                  let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point.cgPoint, mouseButton: cgButton) else {
                throw CUError(.actionFailed, "Failed to allocate CGEvent mouse click.")
            }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            down.setIntegerValueField(.eventSourceUserData, value: watchdog.sessionSyntheticTag)
            up.setIntegerValueField(.eventSourceUserData, value: watchdog.sessionSyntheticTag)
            if !modifiers.isEmpty {
                down.flags = modifiers
                up.flags = modifiers
            }
            watchdog.markSyntheticEvent(cursor: point)
            down.post(tap: .cghidEventTap)
            usleep(6_000)
            watchdog.markSyntheticEvent(cursor: point)
            up.post(tap: .cghidEventTap)
            if clickIndex < clicks { usleep(20_000) }
        }

        if restoreCursor {
            usleep(5_000)
            postMouseMove(to: prevCursor)
        }
    }

    public func scroll(at point: GlobalPoint, dx: Int32, dy: Int32, restoreCursor: Bool = true) throws {
        try watchdog.checkForUserTakeover()
        let prevCursor = currentCursorGlobal()
        postMouseMove(to: point)
        usleep(3_000)

        guard let ev = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 2,
            wheel1: dy,
            wheel2: dx,
            wheel3: 0
        ) else {
            throw CUError(.actionFailed, "Failed to allocate CGEvent scroll wheel event.")
        }
        ev.setIntegerValueField(.eventSourceUserData, value: watchdog.sessionSyntheticTag)
        watchdog.markSyntheticEvent(cursor: point)
        ev.post(tap: .cghidEventTap)

        if restoreCursor {
            usleep(4_000)
            postMouseMove(to: prevCursor)
        }
    }

    public func drag(from start: GlobalPoint, to end: GlobalPoint, durationMs: Int = 200, restoreCursor: Bool = false) throws {
        try watchdog.checkForUserTakeover()
        let prevCursor = currentCursorGlobal()
        let clampedMs = max(60, min(3000, durationMs))
        let steps = max(8, clampedMs / 12)
        let stepSleepUs = useconds_t((clampedMs * 1000) / steps)

        postMouseMove(to: start)
        usleep(8_000)

        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: start.cgPoint, mouseButton: .left) else {
            throw CUError(.actionFailed, "Failed to allocate drag mouseDown.")
        }
        down.setIntegerValueField(.eventSourceUserData, value: watchdog.sessionSyntheticTag)
        watchdog.markSyntheticEvent(cursor: start)
        down.post(tap: .cghidEventTap)
        var mouseDownActive = true
        defer {
            if mouseDownActive {
                let endLoc = EventTapWatchdog.liveCursorGlobal().cgPoint
                if let upFallback = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: endLoc, mouseButton: .left) {
                    upFallback.setIntegerValueField(.eventSourceUserData, value: watchdog.sessionSyntheticTag)
                    watchdog.markSyntheticEvent()
                    upFallback.post(tap: .cghidEventTap)
                }
            }
        }
        usleep(8_000)

        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let cur = GlobalPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            )
            try watchdog.checkForUserTakeover()
            guard let dragEv = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: cur.cgPoint, mouseButton: .left) else {
                continue
            }
            dragEv.setIntegerValueField(.eventSourceUserData, value: watchdog.sessionSyntheticTag)
            watchdog.markSyntheticEvent(cursor: cur)
            dragEv.post(tap: .cghidEventTap)
            usleep(stepSleepUs)
        }

        guard let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: end.cgPoint, mouseButton: .left) else {
            throw CUError(.actionFailed, "Failed to allocate drag mouseUp.")
        }
        up.setIntegerValueField(.eventSourceUserData, value: watchdog.sessionSyntheticTag)
        watchdog.markSyntheticEvent(cursor: end)
        up.post(tap: .cghidEventTap)
        mouseDownActive = false

        if restoreCursor {
            usleep(5_000)
            postMouseMove(to: prevCursor)
        }
    }

    /// Zero-cursor background scroll delivered directly to the target PID without moving the human pointer or stealing focus.
    public func scrollBackground(pid: pid_t, dx: Int32, dy: Int32, at point: GlobalPoint? = nil) throws {
        try watchdog.checkForUserTakeover()
        guard let ev = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 2,
            wheel1: dy,
            wheel2: dx,
            wheel3: 0
        ) else {
            throw CUError(.actionFailed, "Failed to allocate background CGEvent scroll event.")
        }
        if let point {
            ev.location = point.cgPoint
        }
        ev.setIntegerValueField(.eventSourceUserData, value: watchdog.sessionSyntheticTag)
        watchdog.markSyntheticEvent()
        ev.postToPid(pid)
    }

    /// Zero-focus key combo delivered directly to the target PID without activating or raising its window.
    public func sendKeyComboBackground(pid: pid_t, combo: String, repeatCount: Int = 1) throws {
        let stroke = try KeyMap.parseCombo(combo)
        let reps = max(1, min(20, repeatCount))
        for _ in 0..<reps {
            try watchdog.checkForUserTakeover()
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: stroke.keyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: stroke.keyCode, keyDown: false) else {
                throw CUError(.actionFailed, "Failed to allocate background keyboard CGEvent.")
            }
            if !stroke.flags.isEmpty {
                down.flags = stroke.flags
                up.flags = stroke.flags
            }
            down.setIntegerValueField(.eventSourceUserData, value: watchdog.sessionSyntheticTag)
            up.setIntegerValueField(.eventSourceUserData, value: watchdog.sessionSyntheticTag)
            watchdog.markSyntheticEvent()
            down.postToPid(pid)
            usleep(4_000)
            watchdog.markSyntheticEvent()
            up.postToPid(pid)
            if reps > 1 { usleep(10_000) }
        }
    }

    public func pressKeyCombo(_ combo: String, repeatCount: Int = 1) throws {
        let stroke = try KeyMap.parseCombo(combo)
        let reps = max(1, min(20, repeatCount))
        for _ in 0..<reps {
            try watchdog.checkForUserTakeover()
            try postKey(keyCode: stroke.keyCode, flags: stroke.flags)
            if reps > 1 { usleep(10_000) }
        }
    }

    public static func validateTypeMode(_ mode: String, background: Bool) throws {
        let normalized = mode.lowercased()
        switch normalized {
        case "auto", "set_value", "keys":
            return
        case "paste":
            if background {
                throw CUError(
                    .invalidParams,
                    "mode='paste' uses the shared system clipboard and foreground Cmd+V; use mode='auto' or mode='keys' in background: true mode, or scope with background: false."
                )
            }
        default:
            throw CUError(.invalidParams, "Invalid type mode '\(mode)'. Expected auto, set_value, keys, or paste.")
        }
    }

    public func typeUnicodeText(_ text: String) throws {
        try postUnicodeText(text, backgroundPid: nil)
    }

    /// Process-targeted Unicode text input for Background Coexistence Mode without stealing focus or touching the clipboard.
    public func typeUnicodeTextBackground(pid: pid_t, _ text: String) throws {
        try postUnicodeText(text, backgroundPid: pid)
    }

    /// Split UTF-16 buffer into chunks without ever separating a UTF-16 surrogate pair across chunk boundaries.
    public static func utf16Chunks(for units: [UniChar], maxUnits: Int = 16) -> [[UniChar]] {
        let bound = max(2, maxUnits)
        var chunks: [[UniChar]] = []
        var idx = 0
        while idx < units.count {
            var end = min(units.count, idx + bound)
            if end < units.count && end > idx + 1 && UTF16.isLeadSurrogate(units[end - 1]) {
                end -= 1
            }
            chunks.append(Array(units[idx..<end]))
            idx = end
        }
        return chunks
    }

    private func postUnicodeText(_ text: String, backgroundPid: pid_t?) throws {
        var buffer: [UniChar] = []

        func sendSpecialKey(_ combo: String, keyCode: CGKeyCode) throws {
            if let pid = backgroundPid {
                try sendKeyComboBackground(pid: pid, combo: combo)
            } else {
                try postKey(keyCode: keyCode, flags: [])
            }
        }

        func flushBuffer() throws {
            guard !buffer.isEmpty else { return }
            for var slice in InputEngine.utf16Chunks(for: buffer, maxUnits: 16) {
                try watchdog.checkForUserTakeover()
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                    throw CUError(.actionFailed, "Failed to allocate Unicode CGEvent.")
                }
                down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                down.setIntegerValueField(.eventSourceUserData, value: watchdog.sessionSyntheticTag)
                up.setIntegerValueField(.eventSourceUserData, value: watchdog.sessionSyntheticTag)
                watchdog.markSyntheticEvent()
                if let pid = backgroundPid {
                    down.postToPid(pid)
                    up.postToPid(pid)
                } else {
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                }
                usleep(4_000)
            }
            buffer.removeAll(keepingCapacity: true)
        }

        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        for scalar in normalized.unicodeScalars {
            if scalar == "\n" || scalar == "\r" {
                try flushBuffer()
                try sendSpecialKey("return", keyCode: CGKeyCode(kVK_Return))
            } else if scalar == "\t" {
                try flushBuffer()
                try sendSpecialKey("tab", keyCode: CGKeyCode(kVK_Tab))
            } else {
                for unit in String(scalar).utf16 {
                    buffer.append(unit)
                }
            }
        }
        try flushBuffer()
    }

    public func pasteTextPreservingClipboard(_ text: String) throws {
        try watchdog.checkForUserTakeover()
        try ClipboardGuard.withTemporaryText(text) {
            try postKey(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
            usleep(120_000)
        }
    }

    private func postMouseMove(to point: GlobalPoint) {
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point.cgPoint, mouseButton: .left) {
            move.setIntegerValueField(.eventSourceUserData, value: watchdog.sessionSyntheticTag)
            watchdog.markSyntheticEvent(cursor: point)
            move.post(tap: .cghidEventTap)
        }
    }

    private func postKey(keyCode: CGKeyCode, flags: CGEventFlags) throws {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            throw CUError(.actionFailed, "Failed to allocate keyboard CGEvent.")
        }
        if !flags.isEmpty {
            down.flags = flags
            up.flags = flags
        }
        down.setIntegerValueField(.eventSourceUserData, value: watchdog.sessionSyntheticTag)
        up.setIntegerValueField(.eventSourceUserData, value: watchdog.sessionSyntheticTag)
        watchdog.markSyntheticEvent()
        down.post(tap: .cghidEventTap)
        usleep(4_000)
        watchdog.markSyntheticEvent()
        up.post(tap: .cghidEventTap)
    }
}
