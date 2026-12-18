import AppKit
import ApplicationServices
import CoreGraphics
import CryptoKit
import Foundation

@_silgen_name("_AXUIElementGetWindow")
private func agy_AXUIElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Metadata describing a visible application window on screen.
public struct WindowDescriptor: Sendable {
    public let windowId: CGWindowID
    public let pid: pid_t
    public let bundleId: String
    public let appName: String
    public let title: String
    public let frame: GlobalRect
    public let isFrontmost: Bool
    public let allowed: Bool
    public let deniedReason: String?

    public func toDict() -> [String: Any] {
        var dict: [String: Any] = [
            "window_id": Int(windowId),
            "pid": Int(pid),
            "bundle_id": bundleId,
            "app_name": appName,
            "title": title,
            "frame": frame.toArray(),
            "is_frontmost": isFrontmost,
            "allowed": allowed
        ]
        if let reason = deniedReason {
            dict["denied_reason"] = reason
        }
        return dict
    }
}

/// Compact semantic representation of one Accessibility element inside a window.
public struct AXNodeInfo: Sendable {
    public let ref: String
    public let fingerprint: String
    public let pathTag: String
    public let role: String
    public let subrole: String?
    public let title: String
    public let descriptionText: String
    public let valueText: String
    public let enabled: Bool
    public let focused: Bool
    public let isSecret: Bool
    public let frame: GlobalRect
    public let actions: [String]

    public init(
        ref: String,
        fingerprint: String,
        pathTag: String = "",
        role: String,
        subrole: String?,
        title: String,
        descriptionText: String,
        valueText: String,
        enabled: Bool,
        focused: Bool,
        isSecret: Bool,
        frame: GlobalRect,
        actions: [String]
    ) {
        self.ref = ref
        self.fingerprint = fingerprint
        self.pathTag = pathTag
        self.role = role
        self.subrole = subrole
        self.title = title
        self.descriptionText = descriptionText
        self.valueText = valueText
        self.enabled = enabled
        self.focused = focused
        self.isSecret = isSecret
        self.frame = frame
        self.actions = actions
    }

    public var bestLabel: String {
        if !title.isEmpty { return title }
        if !descriptionText.isEmpty { return descriptionText }
        if !valueText.isEmpty && !isSecret { return valueText }
        return ""
    }

    public var compactLine: String {
        let shortRole = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
        var parts: [String] = [ref, shortRole]
        let label = bestLabel
        if !label.isEmpty {
            let clipped = label.count > 64 ? String(label.prefix(61)) + "..." : label
            parts.append("\"\(clipped.replacingOccurrences(of: "\"", with: "\\\""))\"")
        }
        if !valueText.isEmpty && valueText != label {
            let val = isSecret ? "<REDACTED>" : (valueText.count > 48 ? String(valueText.prefix(45)) + "..." : valueText)
            parts.append("val=\"\(val.replacingOccurrences(of: "\"", with: "\\\""))\"")
        }
        parts.append("[\(Int(frame.x.rounded())),\(Int(frame.y.rounded())),\(Int(frame.width.rounded())),\(Int(frame.height.rounded()))]")
        if !actions.isEmpty {
            let shortActions = actions
                .filter { !$0.contains("Target:0x0") && !$0.contains("\n") }
                .map { $0.hasPrefix("AX") ? String($0.dropFirst(2)) : $0 }
            if !shortActions.isEmpty {
                parts.append("act=\(shortActions.joined(separator: ","))")
            }
        }
        if !enabled { parts.append("disabled") }
        if focused { parts.append("focused") }
        if isSecret { parts.append("SECRET") }
        return parts.joined(separator: " ")
    }

    public func toDict() -> [String: Any] {
        [
            "ref": ref,
            "role": role,
            "subrole": subrole ?? "",
            "path": pathTag,
            "title": title,
            "description": descriptionText,
            "value": isSecret ? "<REDACTED>" : valueText,
            "enabled": enabled,
            "focused": focused,
            "is_secret": isSecret,
            "frame": frame.toArray(),
            "actions": actions
        ]
    }
}

/// Result of deterministic semantic element lookup (role + label + optional path hint).
public enum SemanticMatchResult {
    case matched(AXNodeInfo, AXUIElement?)
    case ambiguous([AXNodeInfo])
    case notFound
}

/// Captured Accessibility snapshot for one window at a specific epoch.
public final class AXSnapshot {
    public let epoch: Int
    public let windowId: CGWindowID
    public let pid: pid_t
    public let windowFrame: GlobalRect
    public let windowTitle: String
    public let urlHint: String?
    public let nodes: [AXNodeInfo]
    public let elementsByRef: [String: AXUIElement]
    public let focusRef: String?
    public let secretRects: [GlobalRect]
    public let secretCount: Int
    public let truncated: Bool
    public let visitedCount: Int
    public let webRootFound: Bool
    public let isFiltered: Bool
    public let stateHash: String

    public init(
        epoch: Int,
        windowId: CGWindowID,
        pid: pid_t,
        windowFrame: GlobalRect,
        windowTitle: String,
        urlHint: String?,
        nodes: [AXNodeInfo],
        elementsByRef: [String: AXUIElement],
        focusRef: String?,
        secretRects: [GlobalRect],
        secretCount: Int,
        truncated: Bool,
        visitedCount: Int,
        webRootFound: Bool = false,
        isFiltered: Bool = false
    ) {
        self.epoch = epoch
        self.windowId = windowId
        self.pid = pid
        self.windowFrame = windowFrame
        self.windowTitle = windowTitle
        self.urlHint = urlHint
        self.nodes = nodes
        self.elementsByRef = elementsByRef
        self.focusRef = focusRef
        self.secretRects = secretRects
        self.secretCount = secretCount
        self.truncated = truncated
        self.visitedCount = visitedCount
        self.webRootFound = webRootFound
        self.isFiltered = isFiltered
        self.stateHash = AXSnapshot.computeStateHash(windowTitle: windowTitle, nodes: nodes)
    }

    /// Compute a deterministic SHA-256 hash over window structure (roles, labels, paths, enabled state)
    /// to guard plan-cache replay without conflating live editable field values.
    public static func computeStateHash(windowTitle: String, nodes: [AXNodeInfo]) -> String {
        var lines: [String] = ["TITLE|\(windowTitle)"]
        lines.reserveCapacity(nodes.count + 1)
        for n in nodes {
            lines.append("\(n.role)|\(n.title)|\(n.descriptionText)|\(n.pathTag)|\(n.enabled ? 1 : 0)")
        }
        let joined = lines.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(joined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Pure AX semantic tree engine, window enumerator, ref table builder, semantic resolver, and snapshot differ.
public final class AXEngine {
    public static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXSecureTextField", "AXTextArea",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox",
        "AXSlider", "AXMenuItem", "AXMenuButton", "AXTab", "AXLink",
        "AXDisclosureTriangle", "AXIncrementor", "AXSwitch", "AXSegmentedControl",
        "AXToolbar", "AXSearchField", "AXCell"
    ]

    public static let displayRoles: Set<String> = [
        "AXStaticText", "AXHeading", "AXImage", "AXProgressIndicator"
    ]

    public init() {}

    public func isTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    public func isElementAlive(_ el: AXUIElement) -> Bool {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &value) == .success
    }

    /// Query live active application via WindowServer z-order FIRST (never caches/freezes in CLI),
    /// falling back to `NSWorkspace.runningApplications` only if WindowServer returns no layer-0 window.
    public static func liveFrontmostApp() -> NSRunningApplication? {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        if let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] {
            for w in list {
                if (w[kCGWindowLayer as String] as? Int ?? -1) == 0,
                   let pid = w[kCGWindowOwnerPID as String] as? Int, pid > 0,
                   let app = NSRunningApplication(processIdentifier: pid_t(pid)) {
                    return app
                }
            }
        }
        if let active = NSWorkspace.shared.runningApplications.first(where: { $0.isActive }) {
            return active
        }
        return NSWorkspace.shared.frontmostApplication
    }

    public func frontmostAppInfo() -> (pid: pid_t, bundleId: String, appName: String)? {
        guard let front = AXEngine.liveFrontmostApp() else { return nil }
        return (
            front.processIdentifier,
            front.bundleIdentifier ?? "",
            front.localizedName ?? ""
        )
    }

    /// Enumerate visible on-screen windows with policy status (optionally filtered to a single PID).
    public func listWindows(policy: SecurityPolicy, filterPid: pid_t? = nil) -> [WindowDescriptor] {
        let frontPid = AXEngine.liveFrontmostApp()?.processIdentifier ?? -1

        let cgOpts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let rawList = (CGWindowListCopyWindowInfo(cgOpts, kCGNullWindowID) as? [[String: Any]]) ?? []
        var cgByWid: [CGWindowID: (layer: Int, ownerPid: pid_t, ownerName: String, title: String, bounds: GlobalRect)] = [:]
        var orderedWids: [CGWindowID] = []

        for entry in rawList {
            let layer = entry[kCGWindowLayer as String] as? Int ?? -1
            guard layer == 0 else { continue }
            guard let widNum = entry[kCGWindowNumber as String] as? UInt32 else { continue }
            let wid = CGWindowID(widNum)
            let ownerPid = pid_t(entry[kCGWindowOwnerPID as String] as? Int ?? 0)
            if let filterPid, ownerPid != filterPid { continue }
            let ownerName = entry[kCGWindowOwnerName as String] as? String ?? ""
            let title = entry[kCGWindowName as String] as? String ?? ""
            var rect = GlobalRect(x: 0, y: 0, width: 0, height: 0)
            if let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
               let cgRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) {
                rect = GlobalRect(x: Double(cgRect.origin.x), y: Double(cgRect.origin.y), width: Double(cgRect.size.width), height: Double(cgRect.size.height))
            }
            guard rect.width >= 20, rect.height >= 20 else { continue }
            cgByWid[wid] = (layer, ownerPid, ownerName, title, rect)
            orderedWids.append(wid)
        }

        var axMetaByWid: [CGWindowID: (title: String, frame: GlobalRect)] = [:]
        if isTrusted() {
            let uniquePids = Set(cgByWid.values.map(\.ownerPid))
            for pid in uniquePids {
                let appEl = AXUIElementCreateApplication(pid)
                if let wins = copyAttribute(appEl, kAXWindowsAttribute) as? [AXUIElement] {
                    for w in wins {
                        var wid: CGWindowID = 0
                        if agy_AXUIElementGetWindow(w, &wid) == .success, wid != 0 {
                            let t = (copyAttribute(w, kAXTitleAttribute) as? String) ?? ""
                            let f = copyFrame(w) ?? GlobalRect(x: 0, y: 0, width: 0, height: 0)
                            axMetaByWid[wid] = (t, f)
                        }
                    }
                }
            }
        }

        var descriptors: [WindowDescriptor] = []
        for wid in orderedWids {
            guard let cg = cgByWid[wid] else { continue }
            let app = NSRunningApplication(processIdentifier: cg.ownerPid)
            let bundleId = app?.bundleIdentifier ?? ""
            let appName = app?.localizedName ?? cg.ownerName
            let exePath = SecurityPolicy.executablePath(for: cg.ownerPid)
            let axTitle = axMetaByWid[wid]?.title ?? ""
            let title = !axTitle.isEmpty ? axTitle : cg.title
            let auth = policy.authorizeApp(
                pid: cg.ownerPid,
                bundleId: bundleId,
                appName: appName,
                executablePath: exePath,
                checkAncestry: true
            )
            let allowed: Bool
            let deniedReason: String?
            switch auth {
            case .success:
                allowed = true
                deniedReason = nil
            case .failure(let err):
                allowed = false
                deniedReason = err.message
            }
            descriptors.append(WindowDescriptor(
                windowId: wid,
                pid: cg.ownerPid,
                bundleId: bundleId,
                appName: appName,
                title: title,
                frame: cg.bounds,
                isFrontmost: cg.ownerPid == frontPid,
                allowed: allowed,
                deniedReason: deniedReason
            ))
        }

        return descriptors
    }

    /// Resolve a specific window by `windowId` or `bundleId` and enforce policy.
    public func resolveWindow(
        windowId: CGWindowID?,
        bundleId: String?,
        policy: SecurityPolicy
    ) throws -> (descriptor: WindowDescriptor, axWindow: AXUIElement) {
        guard isTrusted() else {
            throw CUError(
                .needsPermission,
                "Accessibility permission (AXIsProcessTrusted) is required. Enable Accessibility for your terminal host in System Settings -> Privacy & Security -> Accessibility."
            )
        }

        let windows = listWindows(policy: policy)
        let targetDesc: WindowDescriptor?
        if let wid = windowId {
            targetDesc = windows.first(where: { $0.windowId == wid })
        } else if let bid = bundleId?.lowercased(), !bid.isEmpty {
            targetDesc = windows.first(where: { $0.bundleId.lowercased() == bid && $0.isFrontmost })
                ?? windows.first(where: { $0.bundleId.lowercased() == bid })
        } else {
            throw CUError(.invalidParams, "Provide either window_id or bundle_id to scope.")
        }

        guard let desc = targetDesc else {
            throw CUError(.outOfScope, "No visible on-screen window matched \(windowId.map { "window_id=\($0)" } ?? "bundle_id=\(bundleId ?? "")").")
        }

        if !desc.allowed {
            throw CUError(.deniedApp, desc.deniedReason ?? "Target application is denied.", details: [
                "bundle_id": desc.bundleId,
                "app_name": desc.appName,
                "window_id": Int(desc.windowId)
            ])
        }

        let appEl = AXUIElementCreateApplication(desc.pid)
        guard let axWins = copyAttribute(appEl, kAXWindowsAttribute) as? [AXUIElement] else {
            throw CUError(.actionFailed, "Failed to read AX windows for \(desc.appName) (pid \(desc.pid)).")
        }

        var hadAnyResolvedId = false
        for w in axWins {
            var wid: CGWindowID = 0
            if agy_AXUIElementGetWindow(w, &wid) == .success, wid != 0 {
                hadAnyResolvedId = true
                if wid == desc.windowId {
                    return (desc, w)
                }
            }
        }

        if !hadAnyResolvedId, axWins.count == 1, let first = axWins.first {
            return (desc, first)
        }

        throw CUError(.outOfScope, "Could not bind AXUIElement for window_id \(desc.windowId).")
    }

    /// Refresh live geometry/title for an already-scoped window without re-listing everything.
    public func refreshWindowDescriptor(
        windowId: CGWindowID,
        pid: pid_t,
        axWindow: AXUIElement,
        policy: SecurityPolicy
    ) throws -> WindowDescriptor {
        let app = NSRunningApplication(processIdentifier: pid)
        let bundleId = app?.bundleIdentifier ?? ""
        let appName = app?.localizedName ?? ""
        let exePath = SecurityPolicy.executablePath(for: pid)
        if case .failure(let err) = policy.authorizeApp(pid: pid, bundleId: bundleId, appName: appName, executablePath: exePath, checkAncestry: true) {
            throw err
        }

        let title = (copyAttribute(axWindow, kAXTitleAttribute) as? String) ?? ""
        let frame = copyFrame(axWindow) ?? windowBoundsFromWindowServer(windowId)
        guard let resolvedFrame = frame, resolvedFrame.width >= 10, resolvedFrame.height >= 10 else {
            throw CUError(.outOfScope, "Scoped window \(windowId) is no longer visible or was closed.")
        }
        let frontPid = AXEngine.liveFrontmostApp()?.processIdentifier ?? -1
        return WindowDescriptor(
            windowId: windowId,
            pid: pid,
            bundleId: bundleId,
            appName: appName,
            title: title,
            frame: resolvedFrame,
            isFrontmost: pid == frontPid,
            allowed: true,
            deniedReason: nil
        )
    }

    private func windowBoundsFromWindowServer(_ windowId: CGWindowID) -> GlobalRect? {
        let opts: CGWindowListOption = [.optionIncludingWindow]
        guard let list = CGWindowListCopyWindowInfo(opts, windowId) as? [[String: Any]],
              let entry = list.first,
              let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
            return nil
        }
        return GlobalRect(x: Double(rect.origin.x), y: Double(rect.origin.y), width: Double(rect.size.width), height: Double(rect.size.height))
    }

    /// Identify browser or Electron/Chromium host apps that require async AXEnhancedUserInterface hydration.
    public static func isBrowserOrElectron(_ bundleId: String) -> Bool {
        let lower = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        let exactIds: Set<String> = [
            "com.google.chrome",
            "com.google.chrome.canary",
            "com.google.chrome.beta",
            "org.chromium.chromium",
            "com.brave.browser",
            "com.microsoft.edgemac",
            "company.thebrowser.browser",
            "com.vivaldi.vivaldi",
            "com.apple.safari",
            "com.apple.safaritechnologypreview",
            "com.tinyspeck.slackmacgap",
            "com.hnc.discord",
            "notion.id",
            "com.linear",
            "com.figma.desktop",
            "com.microsoft.vscode",
            "com.microsoft.vscodeinsiders"
        ]
        if exactIds.contains(lower) { return true }
        return lower.hasPrefix("com.electron.")
    }

    /// Extract active URL hint early (from AXWebArea AXURL or toolbar address bar) before snapshot traversal can truncate.
    public func extractURLHint(in axWindow: AXUIElement) -> String? {
        if let webArea = findWebArea(in: axWindow, maxNodes: 400, maxDepth: 12) {
            if let urlObj = copyAttribute(webArea, kAXURLAttribute) as? URL {
                return urlObj.absoluteString
            } else if let nsUrl = copyAttribute(webArea, kAXURLAttribute) as? NSURL, let s = nsUrl.absoluteString {
                return s
            } else if let urlStr = copyAttribute(webArea, kAXURLAttribute) as? String, !urlStr.isEmpty {
                return urlStr
            }
        }
        var queue: [(AXUIElement, Int)] = [(axWindow, 0)]
        var head = 0
        while head < queue.count && head < 250 {
            let (el, depth) = queue[head]
            head += 1
            let role = (copyAttribute(el, kAXRoleAttribute) as? String) ?? ""
            if role == "AXTextField" || role == "AXComboBox" {
                let title = cleanString(copyAttribute(el, kAXTitleAttribute)).lowercased()
                let desc = cleanString(copyAttribute(el, kAXDescriptionAttribute)).lowercased()
                if title.contains("address") || desc.contains("address") || desc.contains("url") {
                    let val = stringifyAXValue(copyAttribute(el, kAXValueAttribute))
                    if !val.isEmpty { return val }
                }
            }
            if depth < 8, let children = copyAttribute(el, kAXChildrenAttribute) as? [AXUIElement] {
                for c in children.prefix(60) {
                    queue.append((c, depth + 1))
                }
            }
        }
        return nil
    }

    /// Breadth-first search within an AX window for the first `AXWebArea` container.
    public func findWebArea(in axWindow: AXUIElement, maxNodes: Int = 800, maxDepth: Int = 16) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = [(axWindow, 0)]
        var head = 0
        while head < queue.count && head < maxNodes {
            let (el, depth) = queue[head]
            head += 1
            if let role = copyAttribute(el, kAXRoleAttribute) as? String, role == "AXWebArea" {
                return el
            }
            if depth < maxDepth {
                let children = (copyAttribute(el, kAXChildrenAttribute) as? [AXUIElement])
                    ?? (copyAttribute(el, kAXContentsAttribute) as? [AXUIElement])
                if let children, !children.isEmpty {
                    let limit = min(children.count, 100)
                    for idx in 0..<limit {
                        queue.append((children[idx], depth + 1))
                    }
                }
            }
        }
        return nil
    }

    /// Enable Chromium/Electron accessibility flags and wait briefly for `AXWebArea` hydration.
    @discardableResult
    public func hydrateWebArea(pid: pid_t, axWindow: AXUIElement, timeoutMs: Int = 350) -> Bool {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        if findWebArea(in: axWindow) != nil {
            return true
        }
        let stepSec = 0.04
        let deadline = Date().addingTimeInterval(Double(max(40, timeoutMs)) / 1000.0)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: stepSec)
            if findWebArea(in: axWindow) != nil {
                return true
            }
        }
        return false
    }

    /// Locate an open `AXSheet` on a window directly without getting truncated by deep web DOM trees.
    public func findOpenSheet(in axWindow: AXUIElement) -> (element: AXUIElement, frame: GlobalRect)? {
        if let sheets = copyAttribute(axWindow, "AXSheets") as? [AXUIElement], let first = sheets.first {
            return (first, copyFrame(first) ?? GlobalRect(x: 0, y: 0, width: 0, height: 0))
        }
        if let children = copyAttribute(axWindow, kAXChildrenAttribute) as? [AXUIElement] {
            for child in children {
                if (copyAttribute(child, kAXRoleAttribute) as? String) == kAXSheetRole {
                    return (child, copyFrame(child) ?? GlobalRect(x: 0, y: 0, width: 0, height: 0))
                }
                if let grandchildren = copyAttribute(child, kAXChildrenAttribute) as? [AXUIElement] {
                    for g in grandchildren.prefix(40) where (copyAttribute(g, kAXRoleAttribute) as? String) == kAXSheetRole {
                        return (g, copyFrame(g) ?? GlobalRect(x: 0, y: 0, width: 0, height: 0))
                    }
                }
            }
        }
        return nil
    }

    /// Read bool attribute safely on an AX application element (used to save/restore enhanced-UI flags).
    public func boolAttribute(_ pid: pid_t, attr: String) -> Bool {
        let appEl = AXUIElementCreateApplication(pid)
        guard let obj = copyAttribute(appEl, attr) as? Bool else { return false }
        return obj
    }

    /// Collect ALL layer-0 CGWindowIDs for `pid` across all Spaces/minimized state via `.optionAll` + AX.
    public func allWindowIds(forPid pid: pid_t) -> Set<CGWindowID> {
        var ids = Set<CGWindowID>()
        guard pid > 0 else { return ids }
        if let rawList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for entry in rawList {
                let ownerPid = pid_t(entry[kCGWindowOwnerPID as String] as? Int ?? 0)
                guard ownerPid == pid else { continue }
                let layer = entry[kCGWindowLayer as String] as? Int ?? -1
                guard layer == 0 else { continue }
                if let widNum = entry[kCGWindowNumber as String] as? UInt32, widNum != 0 {
                    ids.insert(CGWindowID(widNum))
                }
            }
        }
        if isTrusted() {
            let appEl = AXUIElementCreateApplication(pid)
            if let wins = copyAttribute(appEl, kAXWindowsAttribute) as? [AXUIElement] {
                for w in wins {
                    var wid: CGWindowID = 0
                    if agy_AXUIElementGetWindow(w, &wid) == .success, wid != 0 {
                        ids.insert(wid)
                    }
                }
            }
        }
        return ids
    }

    public func axWindowsById(forPid pid: pid_t) -> [CGWindowID: AXUIElement] {
        var map: [CGWindowID: AXUIElement] = [:]
        guard pid > 0, isTrusted() else { return map }
        let appEl = AXUIElementCreateApplication(pid)
        guard let wins = copyAttribute(appEl, kAXWindowsAttribute) as? [AXUIElement] else {
            return map
        }
        for w in wins {
            var wid: CGWindowID = 0
            if agy_AXUIElementGetWindow(w, &wid) == .success, wid != 0 {
                map[wid] = w
            }
        }
        return map
    }

    public func isWindowDocumentEdited(_ axWindow: AXUIElement) -> Bool {
        if let edited = copyAttribute(axWindow, kAXEditedAttribute) as? Bool {
            return edited
        }
        return false
    }

    @discardableResult
    public func closeWindowGracefully(_ axWindow: AXUIElement) -> Bool {
        guard let closeAttr = copyAttribute(axWindow, kAXCloseButtonAttribute),
              CFGetTypeID(closeAttr) == AXUIElementGetTypeID() else {
            return false
        }
        let closeBtn = closeAttr as! AXUIElement
        return AXUIElementPerformAction(closeBtn, kAXPressAction as CFString) == .success
    }

    /// Capture a bounded semantic AX snapshot of the target window (or optional `rootElement` such as an `AXSheet`).
    public func captureSnapshot(
        windowId: CGWindowID,
        pid: pid_t,
        axWindow: AXUIElement,
        epoch: Int,
        query: String? = nil,
        maxNodes: Int = 150,
        verbose: Bool = false,
        enableEnhancedUI: Bool = false,
        webOnly: Bool = false,
        isBrowser: Bool = false,
        rootElement: AXUIElement? = nil
    ) -> AXSnapshot {
        let appEl = AXUIElementCreateApplication(pid)
        if enableEnhancedUI || webOnly {
            AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }

        let windowTitle = (copyAttribute(axWindow, kAXTitleAttribute) as? String) ?? ""
        let windowFrame = copyFrame(axWindow) ?? windowBoundsFromWindowServer(windowId) ?? GlobalRect(x: 0, y: 0, width: 0, height: 0)

        var focusedEl: AXUIElement?
        if let f = copyAttribute(appEl, kAXFocusedUIElementAttribute),
           CFGetTypeID(f) == AXUIElementGetTypeID() {
            focusedEl = (f as! AXUIElement)
        }

        var nodes: [AXNodeInfo] = []
        var elementsByRef: [String: AXUIElement] = [:]
        var focusRef: String?
        var secretRects: [GlobalRect] = []
        var secretCount = 0

        // Only search for AXWebArea / browser URL bar on browsers/Electron or explicit webOnly calls (saves ~650 Mach IPCs on native apps).
        let shouldInspectWeb = (rootElement == nil) && (isBrowser || webOnly)
        let foundWebArea = shouldInspectWeb ? findWebArea(in: axWindow, maxNodes: 600, maxDepth: 16) : nil
        var urlHint: String? = nil
        if let webArea = foundWebArea {
            if let urlObj = copyAttribute(webArea, kAXURLAttribute) as? URL {
                urlHint = urlObj.absoluteString
            } else if let nsUrl = copyAttribute(webArea, kAXURLAttribute) as? NSURL, let s = nsUrl.absoluteString {
                urlHint = s
            } else if let urlStr = copyAttribute(webArea, kAXURLAttribute) as? String, !urlStr.isEmpty {
                urlHint = urlStr
            }
        } else if shouldInspectWeb {
            urlHint = extractURLHint(in: axWindow)
        }

        let queryLower = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasQuery = !(queryLower ?? "").isEmpty

        let webRoot = (rootElement == nil && webOnly) ? foundWebArea : nil
        let webRootFound = webRoot != nil
        let maxVisited = webRootFound ? 6000 : (enableEnhancedUI || webOnly ? 5000 : 4000)
        let maxDepth = webRootFound ? 36 : (enableEnhancedUI || webOnly ? 28 : 18)
        var visited = 0
        var truncated = false
        var refCounter = 0

        let batchAttrs: [CFString] = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            kAXTitleAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXPlaceholderValueAttribute as CFString,
            kAXIdentifierAttribute as CFString,
            kAXHelpAttribute as CFString,
            kAXValueAttribute as CFString,
            kAXEnabledAttribute as CFString,
            kAXPositionAttribute as CFString,
            kAXSizeAttribute as CFString
        ]

        var stack: [(AXUIElement, Int, String)]
        if let customRoot = rootElement {
            stack = [(customRoot, 1, "sheet")]
        } else {
            stack = webRoot.map { [($0, 0, "web")] } ?? [(axWindow, 0, "0")]
        }

        while let (el, depth, pathTag) = stack.popLast() {
            visited += 1
            if visited > maxVisited || nodes.count >= maxNodes {
                truncated = true
                break
            }

            let attrs = copyMultipleAttributes(el, batchAttrs)
            let role = (attrs[kAXRoleAttribute] as? String) ?? "AXUnknown"
            let subrole = attrs[kAXSubroleAttribute] as? String
            let title = cleanString(attrs[kAXTitleAttribute])
            let desc = cleanString(attrs[kAXDescriptionAttribute])
            let placeholder = cleanString(attrs[kAXPlaceholderValueAttribute])
            let identifier = cleanString(attrs[kAXIdentifierAttribute])
            let helpText = cleanString(attrs[kAXHelpAttribute])
            let rawValue = stringifyAXValue(attrs[kAXValueAttribute])
            let enabled = (attrs[kAXEnabledAttribute] as? Bool) ?? true
            let elFrame = frameFromAttributes(posVal: attrs[kAXPositionAttribute], sizeVal: attrs[kAXSizeAttribute]) ?? GlobalRect(x: 0, y: 0, width: 0, height: 0)
            let mightBeInteractive = AXEngine.interactiveRoles.contains(role) || (!AXEngine.displayRoles.contains(role) && role != "AXGroup" && role != "AXScrollArea" && role != "AXWindow")
            let actions = (mightBeInteractive || verbose) ? copyActionNames(el) : []

            if urlHint == nil, role == "AXWebArea" {
                if let urlObj = copyAttribute(el, kAXURLAttribute) as? URL {
                    urlHint = urlObj.absoluteString
                } else if let nsUrl = copyAttribute(el, kAXURLAttribute) as? NSURL, let s = nsUrl.absoluteString {
                    urlHint = s
                } else if let urlStr = copyAttribute(el, kAXURLAttribute) as? String, !urlStr.isEmpty {
                    urlHint = urlStr
                }
            }
            if urlHint == nil,
               (role == "AXTextField" || role == "AXComboBox"),
               (title.lowercased().contains("address") || desc.lowercased().contains("address") || desc.lowercased().contains("url")),
               !rawValue.isEmpty {
                urlHint = rawValue
            }

            let isSecret = SecurityPolicy.isSecretElement(
                role: role,
                subrole: subrole,
                title: title,
                description: desc,
                placeholder: placeholder,
                identifier: identifier,
                help: helpText
            )
            if isSecret {
                secretCount += 1
                if elFrame.width >= 2 && elFrame.height >= 2 {
                    secretRects.append(elFrame)
                }
            }

            let isFocused = focusedEl.map { CFEqual($0, el) } ?? false

            let hasLabel = !title.isEmpty || !desc.isEmpty || (!rawValue.isEmpty && !isSecret)
            let isInteractive = AXEngine.interactiveRoles.contains(role) || !actions.isEmpty
            let isDisplay = AXEngine.displayRoles.contains(role) && hasLabel
            let onScreen = elFrame.width >= 2 && elFrame.height >= 2 &&
                (windowFrame.width == 0 || elFrame.intersects(windowFrame))

            let includeByKind = depth > 0 && onScreen && (role == kAXSheetRole || (verbose ? (isInteractive || isDisplay || hasLabel) : (isInteractive || isDisplay)))

            var matchesQuery = true
            if hasQuery, let q = queryLower {
                let haystack = [role, subrole ?? "", title, desc, isSecret ? "" : rawValue, placeholder]
                    .joined(separator: " ")
                    .lowercased()
                matchesQuery = haystack.contains(q)
            }

            if includeByKind && matchesQuery {
                refCounter += 1
                let ref = "e\(refCounter)"
                let fp = "\(role)|\(title)|\(desc)|\(pathTag)"
                let node = AXNodeInfo(
                    ref: ref,
                    fingerprint: fp,
                    pathTag: pathTag,
                    role: role,
                    subrole: subrole,
                    title: title,
                    descriptionText: desc,
                    valueText: isSecret ? "<REDACTED>" : rawValue,
                    enabled: enabled,
                    focused: isFocused,
                    isSecret: isSecret,
                    frame: elFrame,
                    actions: actions
                )
                nodes.append(node)
                elementsByRef[ref] = el
                if isFocused {
                    focusRef = ref
                }
            }

            if depth < maxDepth {
                if let children = copyAttribute(el, kAXChildrenAttribute) as? [AXUIElement], !children.isEmpty {
                    let limit = min(children.count, 120)
                    for idx in stride(from: limit - 1, through: 0, by: -1) {
                        stack.append((children[idx], depth + 1, "\(pathTag).\(idx)"))
                    }
                }
            }
        }

        return AXSnapshot(
            epoch: epoch,
            windowId: windowId,
            pid: pid,
            windowFrame: windowFrame,
            windowTitle: windowTitle,
            urlHint: urlHint,
            nodes: nodes,
            elementsByRef: elementsByRef,
            focusRef: focusRef,
            secretRects: secretRects,
            secretCount: secretCount,
            truncated: truncated,
            visitedCount: visited,
            webRootFound: webRootFound,
            isFiltered: hasQuery
        )
    }

    /// Deterministically resolve an element by role + label + optional contains/path_hint.
    /// Rejects ambiguity (`AMBIGUOUS_TARGET`) instead of clicking blindly.
    public static func resolveSemanticTarget(
        role: String?,
        label: String?,
        contains: String?,
        pathHint: String?,
        in snap: AXSnapshot
    ) -> SemanticMatchResult {
        let normRole = role?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normContains = contains?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normPath = pathHint?.trimmingCharacters(in: .whitespacesAndNewlines)

        let candidates = snap.nodes.filter { node in
            if let r = normRole, !r.isEmpty {
                let nr = node.role.lowercased()
                let nrShort = nr.hasPrefix("ax") ? String(nr.dropFirst(2)) : nr
                let rShort = r.hasPrefix("ax") ? String(r.dropFirst(2)) : r
                if nr != r && nrShort != rShort { return false }
            }
            if let lbl = normLabel, !lbl.isEmpty {
                let matchTitle = node.title.lowercased() == lbl
                let matchDesc = node.descriptionText.lowercased() == lbl
                let matchBest = node.bestLabel.lowercased() == lbl
                if !(matchTitle || matchDesc || matchBest) { return false }
            }
            if let sub = normContains, !sub.isEmpty {
                let hay = "\(node.title) \(node.descriptionText) \(node.isSecret ? "" : node.valueText)".lowercased()
                if !hay.contains(sub) { return false }
            }
            return true
        }

        if candidates.isEmpty {
            return .notFound
        }
        if candidates.count == 1, let only = candidates.first {
            return .matched(only, snap.elementsByRef[only.ref])
        }
        if let ph = normPath, !ph.isEmpty {
            let pathFiltered = candidates.filter { $0.pathTag == ph }
            if pathFiltered.count == 1, let only = pathFiltered.first {
                return .matched(only, snap.elementsByRef[only.ref])
            }
        }
        return .ambiguous(candidates)
    }

    /// Compute a compact deterministic diff between two AX snapshots for post-action verification.
    public static func diff(before: AXSnapshot, after: AXSnapshot, cap: Int = 25) -> [String] {
        var changes: [String] = []
        if before.windowTitle != after.windowTitle {
            changes.append("~ Window title: \"\(before.windowTitle)\" -> \"\(after.windowTitle)\"")
        }

        let beforeByFp = Dictionary(before.nodes.map { ($0.fingerprint, $0) }, uniquingKeysWith: { first, _ in first })
        let afterByFp = Dictionary(after.nodes.map { ($0.fingerprint, $0) }, uniquingKeysWith: { first, _ in first })

        for node in after.nodes {
            if changes.count >= cap { break }
            if let prev = beforeByFp[node.fingerprint] {
                if prev.valueText != node.valueText || prev.enabled != node.enabled || prev.focused != node.focused {
                    changes.append("~ \(node.compactLine) (was val=\"\(prev.isSecret ? "<REDACTED>" : prev.valueText)\")")
                }
            } else {
                changes.append("+ \(node.compactLine)")
            }
        }

        for prev in before.nodes where afterByFp[prev.fingerprint] == nil {
            if changes.count >= cap { break }
            changes.append("- \(prev.compactLine)")
        }

        return changes
    }

    /// Check full untruncated element strings inside a snapshot (ignoring redacted secret values).
    public static func snapshotContainsText(_ text: String, in snap: AXSnapshot) -> Bool {
        let lower = text.lowercased()
        return snap.nodes.contains { node in
            if node.title.lowercased().contains(lower) { return true }
            if node.descriptionText.lowercased().contains(lower) { return true }
            if !node.isSecret && node.valueText.lowercased().contains(lower) { return true }
            if node.compactLine.lowercased().contains(lower) { return true }
            return false
        }
    }

    /// Capture stable element identity (AXUIElement + semantic fingerprint) for `ref_exists`/`ref_gone` checks across snapshots.
    public static func resolveRefIdentity(_ ref: String, in snap: AXSnapshot?) -> (element: AXUIElement?, fingerprint: String)? {
        guard let snap else { return nil }
        let el = snap.elementsByRef[ref]
        if let node = snap.nodes.first(where: { $0.ref == ref }) {
            return (el, node.fingerprint)
        }
        return nil
    }

    /// Check whether a previously bound element still exists in `snap` using CFEqual identity first, then fingerprint fallback.
    public static func snapshotContainsIdentity(_ identity: (element: AXUIElement?, fingerprint: String)?, refFallback: String, in snap: AXSnapshot) -> Bool {
        guard let id = identity else {
            return snap.elementsByRef[refFallback] != nil
        }
        if let targetEl = id.element,
           snap.elementsByRef.values.contains(where: { CFEqual($0, targetEl) }) {
            return true
        }
        return snap.nodes.contains(where: { $0.fingerprint == id.fingerprint })
    }

    // MARK: - Direct Semantic AX Actions

    public func performPress(_ el: AXUIElement) -> Bool {
        AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
    }

    /// Try zero-cursor semantic AX actions (AXPress, AXConfirm, AXPick) before falling back to foreground HID clicks.
    public func performPrimaryAXAction(_ el: AXUIElement, availableActions: [String]) -> String? {
        for (action, methodName) in [(kAXPressAction, "ax_press"), (kAXConfirmAction, "ax_confirm"), (kAXPickAction, "ax_pick")] {
            if availableActions.contains(action), AXUIElementPerformAction(el, action as CFString) == .success {
                return methodName
            }
        }
        return nil
    }

    public func performRaise(_ el: AXUIElement) -> Bool {
        AXUIElementPerformAction(el, kAXRaiseAction as CFString) == .success
    }

    public func performFocus(_ el: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    public func isElementFocused(_ el: AXUIElement) -> Bool {
        (copyAttribute(el, kAXFocusedAttribute) as? Bool) == true
    }

    public func performSetValue(_ el: AXUIElement, text: String) -> Bool {
        AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, text as CFTypeRef) == .success
    }

    public func readValue(_ el: AXUIElement) -> String? {
        let str = stringifyAXValue(copyAttribute(el, kAXValueAttribute))
        return str.isEmpty ? nil : str
    }

    // MARK: - Attribute Helpers

    private func copyAttribute(_ el: AXUIElement, _ attr: String) -> AnyObject? {
        var value: AnyObject?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &value)
        return err == .success ? value : nil
    }

    private func copyMultipleAttributes(_ el: AXUIElement, _ attrs: [CFString]) -> [String: AnyObject] {
        var valuesCF: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(el, attrs as CFArray, [], &valuesCF)
        guard err == .success, let values = valuesCF as? [AnyObject], values.count == attrs.count else {
            var fallback: [String: AnyObject] = [:]
            for a in attrs {
                let key = a as String
                if let v = copyAttribute(el, key) {
                    fallback[key] = v
                }
            }
            return fallback
        }
        var out: [String: AnyObject] = [:]
        out.reserveCapacity(attrs.count)
        let axValueType = AXValueGetTypeID()
        for (idx, attr) in attrs.enumerated() {
            let val = values[idx]
            if CFGetTypeID(val) == axValueType, AXValueGetType(val as! AXValue) == .axError {
                continue
            }
            out[attr as String] = val
        }
        return out
    }

    private func frameFromAttributes(posVal: AnyObject?, sizeVal: AnyObject?) -> GlobalRect? {
        guard let posVal, let sizeVal,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return GlobalRect(x: Double(pt.x), y: Double(pt.y), width: Double(sz.width), height: Double(sz.height))
    }

    public func copyFrame(_ el: AXUIElement) -> GlobalRect? {
        frameFromAttributes(
            posVal: copyAttribute(el, kAXPositionAttribute),
            sizeVal: copyAttribute(el, kAXSizeAttribute)
        )
    }

    private func copyActionNames(_ el: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(el, &names) == .success,
              let arr = names as? [String] else {
            return []
        }
        return arr
    }

    private func cleanString(_ obj: AnyObject?) -> String {
        guard let s = obj as? String else { return "" }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func stringifyAXValue(_ obj: AnyObject?) -> String {
        guard let obj else { return "" }
        if let s = obj as? String { return s }
        if let n = obj as? NSNumber { return n.stringValue }
        return ""
    }
}
