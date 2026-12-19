import CoreGraphics
import Foundation

/// Provenance record for a Chrome tab opened by the current `CUSession`.
public struct OwnedChromeTab: Sendable {
    public let tabId: Int
    public let chromeWindowId: Int?
    public let createdWindow: Bool
    public let initialURL: String
    public var lastAgentURL: String
    public var ephemeral: Bool
    public var openedInForeground: Bool
    public var pinnedReason: String?
    public let createdAt: Date
    public var lastTouchedAt: Date

    public init(
        tabId: Int,
        chromeWindowId: Int?,
        createdWindow: Bool,
        initialURL: String,
        lastAgentURL: String? = nil,
        ephemeral: Bool = true,
        openedInForeground: Bool = false,
        pinnedReason: String? = nil,
        createdAt: Date = Date(),
        lastTouchedAt: Date? = nil
    ) {
        self.tabId = tabId
        self.chromeWindowId = chromeWindowId
        self.createdWindow = createdWindow
        self.initialURL = initialURL
        self.lastAgentURL = lastAgentURL ?? initialURL
        self.ephemeral = ephemeral
        self.openedInForeground = openedInForeground
        self.pinnedReason = pinnedReason
        self.createdAt = createdAt
        self.lastTouchedAt = lastTouchedAt ?? createdAt
    }

    public func toDict() -> [String: Any] {
        var dict: [String: Any] = [
            "tab_id": tabId,
            "created_window": createdWindow,
            "initial_url": initialURL,
            "last_agent_url": lastAgentURL,
            "ephemeral": ephemeral,
            "opened_in_foreground": openedInForeground
        ]
        if let chromeWindowId { dict["chrome_window_id"] = chromeWindowId }
        if let pinnedReason { dict["pinned_reason"] = pinnedReason }
        return dict
    }
}

/// Provenance record for an application launched or opened during the current `CUSession`.
public struct OwnedAppRecord: Sendable {
    public let pid: pid_t
    public let bundleId: String
    public let appName: String
    public let launchDate: Date?
    public let wasAlreadyRunning: Bool
    public let preExistingWindowIds: Set<CGWindowID>
    public var ownedWindowIds: Set<CGWindowID>
    public var ephemeral: Bool
    public var pinnedReason: String?

    public init(
        pid: pid_t,
        bundleId: String,
        appName: String,
        launchDate: Date?,
        wasAlreadyRunning: Bool,
        preExistingWindowIds: Set<CGWindowID>,
        ownedWindowIds: Set<CGWindowID>,
        ephemeral: Bool = false,
        pinnedReason: String? = nil
    ) {
        self.pid = pid
        self.bundleId = bundleId
        self.appName = appName
        self.launchDate = launchDate
        self.wasAlreadyRunning = wasAlreadyRunning
        self.preExistingWindowIds = preExistingWindowIds
        self.ownedWindowIds = ownedWindowIds
        self.ephemeral = ephemeral
        self.pinnedReason = pinnedReason
    }

    public func toDict() -> [String: Any] {
        var dict: [String: Any] = [
            "pid": Int(pid),
            "bundle_id": bundleId,
            "app_name": appName,
            "was_already_running": wasAlreadyRunning,
            "owned_window_ids": ownedWindowIds.map { Int($0) }.sorted(),
            "ephemeral": ephemeral
        ]
        if let pinnedReason { dict["pinned_reason"] = pinnedReason }
        return dict
    }
}

/// Thread-safe provenance ledger tracking only Chrome tabs/windows and native apps/windows
/// created by this `CUSession`. Never wiped by `clearScope()`.
public final class OwnedResources: @unchecked Sendable {
    private let lock = NSLock()
    private var chromeTabs: [Int: OwnedChromeTab] = [:]
    private var chromeTabOrder: [Int] = []
    private var inFlightChromeTabIds: [Int: Int] = [:]
    private var appsByPid: [pid_t: OwnedAppRecord] = [:]

    public init() {}

    // MARK: - Chrome Tabs & Windows

    public func recordChromeTab(
        tabId: Int,
        chromeWindowId: Int?,
        createdWindow: Bool,
        initialURL: String,
        ephemeral: Bool = true,
        openedInForeground: Bool = false
    ) {
        guard tabId > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if chromeTabs[tabId] == nil {
            chromeTabOrder.append(tabId)
        }
        chromeTabs[tabId] = OwnedChromeTab(
            tabId: tabId,
            chromeWindowId: chromeWindowId,
            createdWindow: createdWindow,
            initialURL: initialURL,
            lastAgentURL: initialURL,
            ephemeral: ephemeral,
            openedInForeground: openedInForeground
        )
    }

    public func updateChromeTabURL(tabId: Int, url: String) {
        guard tabId > 0, !url.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var rec = chromeTabs[tabId] else { return }
        rec.lastAgentURL = url
        rec.lastTouchedAt = Date()
        chromeTabs[tabId] = rec
    }

    public func touchChromeTab(tabId: Int, url: String? = nil, markForeground: Bool = false) {
        guard tabId > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var rec = chromeTabs[tabId] else { return }
        if let url, !url.isEmpty {
            rec.lastAgentURL = url
        }
        if markForeground {
            rec.openedInForeground = true
        }
        rec.lastTouchedAt = Date()
        chromeTabs[tabId] = rec
    }

    public func removeChromeTab(tabId: Int) {
        lock.lock()
        defer { lock.unlock() }
        chromeTabs.removeValue(forKey: tabId)
        chromeTabOrder.removeAll { $0 == tabId }
    }

    public func isChromeTabOwned(_ tabId: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return chromeTabs[tabId] != nil
    }

    public func ownedChromeTab(_ tabId: Int) -> OwnedChromeTab? {
        lock.lock()
        defer { lock.unlock() }
        return chromeTabs[tabId]
    }

    public func allOwnedChromeTabs() -> [OwnedChromeTab] {
        lock.lock()
        defer { lock.unlock() }
        return chromeTabOrder.compactMap { chromeTabs[$0] }
    }

    public func ephemeralUnpinnedChromeTabs() -> [OwnedChromeTab] {
        lock.lock()
        defer { lock.unlock() }
        return chromeTabOrder.compactMap { id in
            guard let t = chromeTabs[id], t.ephemeral, t.pinnedReason == nil else { return nil }
            return t
        }
    }

    public func ephemeralUnpinnedChromeTabCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return chromeTabOrder.reduce(0) { count, id in
            guard let t = chromeTabs[id], t.ephemeral, t.pinnedReason == nil else { return count }
            return count + 1
        }
    }

    public func beginChromeTabWork(tabId: Int) {
        guard tabId > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        inFlightChromeTabIds[tabId, default: 0] += 1
        if var rec = chromeTabs[tabId] {
            rec.lastTouchedAt = Date()
            chromeTabs[tabId] = rec
        }
    }

    public func endChromeTabWork(tabId: Int) {
        guard tabId > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if let count = inFlightChromeTabIds[tabId] {
            if count <= 1 {
                inFlightChromeTabIds.removeValue(forKey: tabId)
            } else {
                inFlightChromeTabIds[tabId] = count - 1
            }
        }
        if var rec = chromeTabs[tabId] {
            rec.lastTouchedAt = Date()
            chromeTabs[tabId] = rec
        }
    }

    public func idleEphemeralUnpinnedChromeTabs(olderThan seconds: TimeInterval, now: Date = Date()) -> [OwnedChromeTab] {
        lock.lock()
        defer { lock.unlock() }
        return chromeTabOrder.compactMap { id in
            guard let t = chromeTabs[id],
                  t.ephemeral,
                  t.pinnedReason == nil,
                  (inFlightChromeTabIds[id] ?? 0) == 0,
                  now.timeIntervalSince(t.lastTouchedAt) >= seconds else { return nil }
            return t
        }
    }

    /// Prefer the window ID of the most recently created owned Chrome window (so background tabs don't flash user windows).
    public func preferredOwnedChromeWindowId() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        for id in chromeTabOrder.reversed() {
            if let t = chromeTabs[id], t.createdWindow, let wid = t.chromeWindowId {
                return wid
            }
        }
        return nil
    }

    public func mostRecentOwnedTabId() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return chromeTabOrder.last(where: { chromeTabs[$0] != nil })
    }

    public func ownedTabs(inWindowId chromeWindowId: Int) -> [OwnedChromeTab] {
        lock.lock()
        defer { lock.unlock() }
        return chromeTabOrder.compactMap { id in
            guard let t = chromeTabs[id], t.chromeWindowId == chromeWindowId else { return nil }
            return t
        }
    }

    // MARK: - Native Apps & Windows

    public func recordAppLaunch(
        pid: pid_t,
        bundleId: String,
        appName: String,
        launchDate: Date?,
        wasAlreadyRunning: Bool,
        preExistingWindowIds: Set<CGWindowID>,
        ownedWindowIds: Set<CGWindowID>,
        ephemeral: Bool = false
    ) {
        guard pid > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if var existing = appsByPid[pid], existing.launchDate == launchDate {
            existing.ownedWindowIds.formUnion(ownedWindowIds.subtracting(existing.preExistingWindowIds))
            if ephemeral {
                existing.ephemeral = true
            }
            appsByPid[pid] = existing
            return
        }
        appsByPid[pid] = OwnedAppRecord(
            pid: pid,
            bundleId: bundleId,
            appName: appName,
            launchDate: launchDate,
            wasAlreadyRunning: wasAlreadyRunning,
            preExistingWindowIds: preExistingWindowIds,
            ownedWindowIds: ownedWindowIds.subtracting(preExistingWindowIds),
            ephemeral: ephemeral
        )
    }

    public func addOwnedWindow(pid: pid_t, windowId: CGWindowID) {
        lock.lock()
        defer { lock.unlock() }
        guard var rec = appsByPid[pid] else { return }
        if !rec.preExistingWindowIds.contains(windowId) {
            rec.ownedWindowIds.insert(windowId)
            appsByPid[pid] = rec
        }
    }

    public func removeApp(pid: pid_t) {
        lock.lock()
        defer { lock.unlock() }
        appsByPid.removeValue(forKey: pid)
    }

    public func removeOwnedWindow(pid: pid_t, windowId: CGWindowID) {
        lock.lock()
        defer { lock.unlock() }
        guard var rec = appsByPid[pid] else { return }
        rec.ownedWindowIds.remove(windowId)
        if rec.ownedWindowIds.isEmpty && rec.wasAlreadyRunning {
            appsByPid.removeValue(forKey: pid)
        } else {
            appsByPid[pid] = rec
        }
    }

    public func ownedApp(pid: pid_t) -> OwnedAppRecord? {
        lock.lock()
        defer { lock.unlock() }
        return appsByPid[pid]
    }

    public func ownedApp(bundleId: String) -> OwnedAppRecord? {
        let lower = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return appsByPid.values.first { $0.bundleId.lowercased() == lower }
    }

    public func ownedApp(containingWindowId wid: CGWindowID) -> OwnedAppRecord? {
        lock.lock()
        defer { lock.unlock() }
        return appsByPid.values.first { $0.ownedWindowIds.contains(wid) }
    }

    public func allOwnedApps() -> [OwnedAppRecord] {
        lock.lock()
        defer { lock.unlock() }
        return Array(appsByPid.values).sorted { $0.pid < $1.pid }
    }

    public func unpinnedApps(ephemeralOnly: Bool) -> [OwnedAppRecord] {
        lock.lock()
        defer { lock.unlock() }
        return appsByPid.values
            .filter { $0.pinnedReason == nil && (!ephemeralOnly || $0.ephemeral) }
            .sorted { $0.pid < $1.pid }
    }

    // MARK: - Handoff & Hard-Stop Pinning

    public func pinAll(reason: String) {
        lock.lock()
        defer { lock.unlock() }
        for id in chromeTabs.keys {
            if var t = chromeTabs[id], t.pinnedReason == nil {
                t.ephemeral = false
                t.pinnedReason = reason
                chromeTabs[id] = t
            }
        }
        for pid in appsByPid.keys {
            if var a = appsByPid[pid], a.pinnedReason == nil {
                a.ephemeral = false
                a.pinnedReason = reason
                appsByPid[pid] = a
            }
        }
    }

    public func pinChromeTab(tabId: Int, reason: String) {
        lock.lock()
        defer { lock.unlock() }
        guard var t = chromeTabs[tabId] else { return }
        t.ephemeral = false
        if t.pinnedReason == nil {
            t.pinnedReason = reason
        }
        chromeTabs[tabId] = t
    }

    public func chromeTabCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return chromeTabs.count
    }

    public func appCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return appsByPid.count
    }
}
