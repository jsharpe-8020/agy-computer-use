import ApplicationServices
import CryptoKit
import Darwin
import Foundation
import JavaScriptCore

/// Safe bridge to Google Chrome tabs, navigation, redacted DOM snapshots, and constrained JS evaluation
/// via Apple Events (`osascript`) with CDP (`http://127.0.0.1:9222/json/list`) fallback for tab discovery.
public final class ChromeBridge {
    private static let blockedURLSchemes = [
        "chrome://",
        "chrome-extension://",
        "chrome-untrusted://",
        "chrome-search://",
        "devtools://",
        "view-source:",
        "edge://",
        "brave://",
        "about:",
        "file://",
        "javascript:",
        "data:",
        "blob:",
        "filesystem:"
    ]

    private static let forbiddenJSTokens = [
        "document.cookie",
        "localstorage",
        "sessionstorage",
        "indexeddb",
        "navigator.credentials",
        "chrome.runtime",
        "chrome.storage",
        "type=password",
        "type=\"password\"",
        "type='password'",
        "fetch(",
        "xmlhttprequest",
        "sendbeacon",
        "new image",
        "websocket",
        "eventsource",
        "eval(",
        "function(",
        "import(",
        "atob(",
        "fromcharcode",
        "reflect.",
        "globalthis[",
        "window[",
        "document[",
        "top[",
        "self[",
        "parent[",
        "frames[",
        "this[",
        "constructor",
        "prototype",
        "getownpropertydescriptor",
        "createelement('script')",
        "createelement(\"script\")",
        "createelement('img')",
        "createelement(\"img\")",
        "{cookie",
        "cookie}"
    ]

    public let osaCache: OSAScriptCache
    public let osaWorker: PersistentOSAWorker
    public let cdpClient: ChromeCDPClient
    private let domSnapshotLock = NSLock()
    private var previousDOMFingerprints: [String: (url: String, counts: [String: Int])] = [:]

    public init(
        osaCache: OSAScriptCache = OSAScriptCache(),
        osaWorker: PersistentOSAWorker = PersistentOSAWorker(),
        cdpClient: ChromeCDPClient = ChromeCDPClient()
    ) {
        self.osaCache = osaCache
        self.osaWorker = osaWorker
        self.cdpClient = cdpClient
    }

    /// Annotate newly surfaced interactive DOM elements with `is_new: true` compared
    /// to the previous snapshot of the same tab + URL using length-prefixed multiset counts.
    public func annotateNewElements(
        tabKey: String,
        url: String,
        elements: [[String: Any]]
    ) -> (elements: [[String: Any]], newCount: Int) {
        func fingerprint(_ el: [String: Any]) -> String {
            let tag = el["tag"] as? String ?? ""
            let role = el["role"] as? String ?? ""
            let label = el["label"] as? String ?? ""
            let href = el["href"] as? String ?? ""
            return "\(tag.utf8.count):\(tag);\(role.utf8.count):\(role);\(label.utf8.count):\(label);\(href.utf8.count):\(href)"
        }
        let fps = elements.map(fingerprint)
        var currentCounts: [String: Int] = [:]
        currentCounts.reserveCapacity(fps.count)
        for fp in fps {
            currentCounts[fp, default: 0] += 1
        }
        domSnapshotLock.lock()
        let prev = previousDOMFingerprints[tabKey]
        if previousDOMFingerprints.count >= 32 {
            previousDOMFingerprints.removeAll()
        }
        previousDOMFingerprints[tabKey] = (url: url, counts: currentCounts)
        domSnapshotLock.unlock()

        guard let prev, prev.url == url else {
            return (elements, 0)
        }
        var remaining = prev.counts
        var newCount = 0
        let tagged = zip(elements, fps).map { el, fp -> [String: Any] in
            if let c = remaining[fp], c > 0 {
                remaining[fp] = c - 1
                return el
            }
            var copy = el
            copy["is_new"] = true
            newCount += 1
            return copy
        }
        return (tagged, newCount)
    }

    // MARK: - Fail-Closed Security Validators

    /// Strict loopback allowlist for outbound CDP HTTP/WebSocket connections.
    /// Accepts ONLY `localhost`, numeric IPv4 `127.0.0.0/8`, numeric IPv6 `::1`,
    /// or numeric IPv4-mapped IPv6 `::ffff:127.0.0.0/8`. Rejects `0.0.0.0`, `::`,
    /// and attacker DNS names like `127.evil.com` or `[::ffff:127.evil.com]`.
    public static func isStrictLoopbackConnectHost(_ rawHost: String) -> Bool {
        var host = rawHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        if host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else { return false }
        if host == "localhost" {
            return true
        }
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 {
            return (UInt32(bigEndian: addr4.s_addr) >> 24) == 127
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            return withUnsafeBytes(of: addr6.__u6_addr.__u6_addr8) { raw -> Bool in
                guard raw.count == 16 else { return false }
                let first10Zero = raw[0..<10].allSatisfy { $0 == 0 }
                if first10Zero && raw[10] == 0 && raw[11] == 0 && raw[12] == 0 && raw[13] == 0 && raw[14] == 0 && raw[15] == 1 {
                    return true
                }
                if first10Zero && raw[10] == 0xff && raw[11] == 0xff && raw[12] == 127 {
                    return true
                }
                return false
            }
        }
        return false
    }

    /// Strict validator for Chrome DevTools target IDs to prevent path traversal in `/json/close/` and `/json/activate/`.
    public static func isValidCDPTargetId(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 128 else { return false }
        return id.unicodeScalars.allSatisfy { s in
            let v = s.value
            return (v >= 0x30 && v <= 0x39) || // 0-9
                (v >= 0x41 && v <= 0x5A) ||    // A-Z
                (v >= 0x61 && v <= 0x7A) ||    // a-z
                v == 0x2D || v == 0x5F         // - _
        }
    }

    /// Match a CDP target URL against a caller substring without letting query/fragment decoys spoof a host/path match.
    public static func cdpURLMatchesNeedle(url: String, needle: String) -> Bool {
        if needle.contains("?") || needle.contains("#") {
            return url.localizedCaseInsensitiveContains(needle)
        }
        let base: String
        if var comps = URLComponents(string: url) {
            comps.query = nil
            comps.fragment = nil
            base = comps.string ?? url
        } else {
            let noFrag = url.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? url
            base = noFrag.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? noFrag
        }
        return base.localizedCaseInsensitiveContains(needle)
    }

    public static func isCDPLoopbackHost(_ rawHost: String) -> Bool {
        var host = rawHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        while host.hasSuffix(".") {
            host.removeLast()
        }
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        if host == "localhost" || host == "0.0.0.0" || host == "::1" || host == "::" {
            return true
        }
        if host.hasPrefix("127.") {
            return true
        }
        if host.hasPrefix("::ffff:") || host.hasPrefix("0:0:0:0:0:ffff:") {
            let suffix = host.components(separatedBy: ":").last ?? ""
            return suffix.hasPrefix("127.") || suffix == "0.0.0.0" || suffix.hasPrefix("7f")
        }
        return false
    }

    private static func unescapeJSSequences(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        let scalars = Array(input.unicodeScalars)
        var i = 0
        while i < scalars.count {
            if scalars[i] == "\\", i + 1 < scalars.count {
                let next = scalars[i + 1]
                if next == "u", i + 2 < scalars.count {
                    if scalars[i + 2] == "{" {
                        var j = i + 3
                        var hex = ""
                        while j < scalars.count && scalars[j] != "}" && hex.count <= 6 {
                            hex.unicodeScalars.append(scalars[j])
                            j += 1
                        }
                        if j < scalars.count && scalars[j] == "}", let code = UInt32(hex, radix: 16), let us = UnicodeScalar(code) {
                            out.unicodeScalars.append(us)
                            i = j + 1
                            continue
                        }
                    } else if i + 5 < scalars.count {
                        let hex = String(String.UnicodeScalarView(scalars[(i + 2)...(i + 5)]))
                        if let code = UInt32(hex, radix: 16), let us = UnicodeScalar(code) {
                            out.unicodeScalars.append(us)
                            i += 6
                            continue
                        }
                    }
                } else if next == "x", i + 3 < scalars.count {
                    let hex = String(String.UnicodeScalarView(scalars[(i + 2)...(i + 3)]))
                    if let code = UInt32(hex, radix: 16), let us = UnicodeScalar(code) {
                        out.unicodeScalars.append(us)
                        i += 4
                        continue
                    }
                }
            }
            out.unicodeScalars.append(scalars[i])
            i += 1
        }
        return out
    }

    private static func stripJSComments(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        let chars = Array(input)
        var i = 0
        var quote: Character? = nil
        var escaped = false
        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                out.append(c)
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == q {
                    quote = nil
                }
                i += 1
                continue
            }
            if c == "'" || c == "\"" || c == "`" {
                quote = c
                out.append(c)
                i += 1
                continue
            }
            if c == "/", i + 1 < chars.count {
                let n = chars[i + 1]
                if n == "*" {
                    i += 2
                    while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") {
                        i += 1
                    }
                    i = min(i + 2, chars.count)
                    continue
                }
                if n == "/" {
                    i += 2
                    while i < chars.count && chars[i] != "\n" && chars[i] != "\r" {
                        i += 1
                    }
                    continue
                }
            }
            out.append(c)
            i += 1
        }
        return out
    }

    private static func foldJSStringConcatenations(_ input: String) -> String {
        var cur = input
        for q in ["\"", "'", "`"] {
            let pattern = "\(q)([^\(q)\\\\]*)\(q)\\s*\\+\\s*\(q)([^\(q)\\\\]*)\(q)"
            while let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(cur.startIndex..<cur.endIndex, in: cur)
                let replaced = regex.stringByReplacingMatches(in: cur, options: [], range: range, withTemplate: "\(q)$1$2\(q)")
                if replaced == cur { break }
                cur = replaced
            }
        }
        return cur
    }

    /// Validate any target or active tab URL before inspecting DOM, executing JS, focusing, or navigating.
    public static func validateTargetURL(_ rawURL: String) -> Result<Void, CUError> {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(CUError(.invalidParams, "Chrome target URL cannot be empty."))
        }
        let lower = trimmed.lowercased()
        for scheme in blockedURLSchemes where lower.hasPrefix(scheme) {
            return .failure(CUError(.deniedApp, "Blocked Chrome internal/restricted URL scheme: \(scheme)"))
        }
        if let parsed = URL(string: trimmed), let host = parsed.host, let port = parsed.port,
           port == 9222 && isCDPLoopbackHost(host) {
            return .failure(CUError(.deniedApp, "Blocked Chrome CDP remote-debugging endpoint URL."))
        }
        if let range = lower.range(of: #"://([^/?#]+):9222(?=[/?#]|$)"#, options: .regularExpression) {
            let authority = String(lower[range].dropFirst(3).dropLast(5))
            let hostPart = authority.components(separatedBy: "@").last ?? authority
            if isCDPLoopbackHost(hostPart) {
                return .failure(CUError(.deniedApp, "Blocked Chrome CDP remote-debugging endpoint URL."))
            }
        }
        if let sensitive = SecurityPolicy.sensitiveWindowReason(title: "", url: trimmed) {
            return .failure(CUError(.needsHuman, sensitive))
        }
        return .success(())
    }

    /// Require explicit http:// or https:// scheme for navigation, then enforce target URL rules.
    public static func validateNavigationURL(_ rawURL: String) -> Result<Void, CUError> {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else {
            return .failure(CUError(.deniedApp, "Navigation requires an explicit http:// or https:// URL."))
        }
        return validateTargetURL(trimmed)
    }

    /// Validate caller-supplied JS expression syntax (preventing statement breakout), length, and forbidden APIs.
    public static func validateJavaScript(_ js: String) -> Result<Void, CUError> {
        let trimmed = js.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(CUError(.invalidParams, "cu_chrome(action:'eval') requires non-empty js."))
        }
        guard trimmed.utf8.count <= 32_768 else {
            return .failure(CUError(.invalidParams, "JavaScript snippet exceeds 32,768 byte limit."))
        }
        let unescaped = unescapeJSSequences(trimmed)
        let uncommented = stripJSComments(unescaped)
        let folded = foldJSStringConcatenations(uncommented)
        let lower = folded.lowercased()
        // Normalize whitespace and optional chaining (`document ?. cookie`, `window [`) before token matching.
        let compact = lower
            .replacingOccurrences(of: "?.", with: ".")
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        let rawCompact = trimmed.lowercased()
            .replacingOccurrences(of: "?.", with: ".")
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        for token in forbiddenJSTokens {
            let compactToken = token.replacingOccurrences(of: " ", with: "")
            if lower.contains(token) || compact.contains(compactToken) || rawCompact.contains(compactToken) {
                return .failure(CUError(.deniedApp, "Blocked restricted JavaScript token '\(token)' in cu_chrome eval (security policy forbids cookie/storage/network/prototype access)."))
            }
        }
        if lower.range(of: #"(?:\{|,)\s*cookie\s*(?::|=|\}|,)"#, options: .regularExpression) != nil ||
           lower.range(of: #"["'`]cookie["'`]"#, options: .regularExpression) != nil {
            return .failure(CUError(.deniedApp, "Blocked restricted JavaScript access/destructuring of 'cookie' in cu_chrome eval."))
        }
        if lower.range(of: #"(?:^|[^a-z0-9_$.])(?:fetch|eval)\s*\(|(?:,|\[|\()\s*(?:fetch|eval)\s*(?:\)|\]|,)"#, options: .regularExpression) != nil {
            return .failure(CUError(.deniedApp, "Blocked restricted indirect call to fetch/eval in cu_chrome eval."))
        }

        // Parse as a single strict arrow-expression in JavaScriptCore without executing it,
        // preventing expression-breakout injections like `1)); evil(); ((1`.
        guard let ctx = JSContext() else {
            return .failure(CUError(.actionFailed, "Failed to initialize JS parser."))
        }
        var parseErr: String?
        ctx.exceptionHandler = { _, exc in
            parseErr = exc?.toString() ?? "SyntaxError"
        }
        _ = ctx.evaluateScript("const __agy_check = () => (\n\(trimmed)\n);")
        if let parseErr {
            return .failure(CUError(.invalidParams, "Invalid or multi-statement JS expression: \(parseErr). Wrap multi-statement code in an invoked arrow IIFE: (() => { ... })()."))
        }
        return .success(())
    }

    private static func validatePositiveIndices(windowIndex: Int?, tabIndex: Int?, tabId: Int?) throws {
        if let w = windowIndex, w < 1 {
            throw CUError(.invalidParams, "window_index must be >= 1 (got \(w)).")
        }
        if let t = tabIndex, t < 1 {
            throw CUError(.invalidParams, "tab_index must be >= 1 (got \(t)).")
        }
        if let tid = tabId, tid < 1 {
            throw CUError(.invalidParams, "tab_id must be >= 1 (got \(tid)).")
        }
    }

    /// Parse integer descriptors from AppleScript, including scientific notation (e.g. `5.36870912E+8`) for values >= 2^29.
    public static func parseAppleScriptInt(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = Int(trimmed) {
            return direct
        }
        if let dec = Decimal(string: trimmed) {
            let ns = NSDecimalNumber(decimal: dec)
            let d = ns.doubleValue
            // Double(Int.max) rounds up to 2^63 (9223372036854775808.0), so Int(exactly:) prevents trap on 2^63.
            if d.isFinite && d >= -9223372036854775808.0 && d < 9223372036854775808.0 {
                let rounded = d.rounded()
                if abs(d - rounded) < 0.001, let exact = Int(exactly: rounded) {
                    return exact
                }
            }
        }
        return nil
    }

    /// Extract normalized registrable-ish host used for user-navigation detection before closing an owned tab.
    public static func normalizedHost(for rawURL: String) -> String {
        guard let host = URL(string: rawURL)?.host?.lowercased(), !host.isEmpty else {
            return ""
        }
        if host.hasPrefix("www.") && host.count > 4 {
            return String(host.dropFirst(4))
        }
        return host
    }

    private static let knownRedirectShorteners: Set<String> = [
        "lnkd.in", "t.co", "bit.ly", "tinyurl.com", "goo.gl", "youtu.be", "ow.ly", "buff.ly"
    ]

    /// Determine expected host when safely closing an owned tab.
    /// If an un-waited tab is still recorded at a known URL shortener, skip host pinning so redirects can close cleanly.
    public static func expectedHostForClose(initialURL: String, lastAgentURL: String) -> String {
        let initHost = normalizedHost(for: initialURL)
        if lastAgentURL == initialURL && knownRedirectShorteners.contains(initHost) {
            return ""
        }
        return normalizedHost(for: lastAgentURL)
    }

    private static func chromeSensitiveAppleScriptList() -> String {
        // AppleScript `contains` lacks negative-lookahead regex, so keep `.env` word-boundary enforcement in Swift `validateTargetURL`
        // while preserving `.env` in `SecurityPolicy.chromeSensitiveSignals` for full catalog parity.
        let items = SecurityPolicy.chromeSensitiveSignals
            .filter { $0 != ".env" }
            .map { sig in
                let esc = sig.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                return "\"\(esc)\""
            }
        return "{\(items.joined(separator: ", "))}"
    }

    // MARK: - Actions

    public static func tabsScript() -> String {
        // Use ASCII Record Separator (30) and Unit Separator (31) so titles with newlines/tabs never corrupt parsing.
        // Fetch id/URL/title lists in bulk per window (3 Apple Events per window instead of 3 per tab).
        return #"""
        tell application "Google Chrome"
            if (count of windows) = 0 then return ""
            set rs to character id 30
            set us to character id 31
            set outList to ""
            set wCount to count of windows
            repeat with wIdx from 1 to wCount
                set w to window wIdx
                set wId to (id of w) as text
                set activeIdx to active tab index of w
                set bStr to ""
                try
                    set b to bounds of w
                    if (count of b) = 4 then
                        set bStr to ((item 1 of b) as text) & "," & ((item 2 of b) as text) & "," & ((item 3 of b) as text) & "," & ((item 4 of b) as text)
                    end if
                end try
                set tCount to count of tabs of w
                if tCount > 0 then
                    set tIds to id of tabs of w
                    set tUrls to URL of tabs of w
                    set tTitles to title of tabs of w
                    repeat with tIdx from 1 to tCount
                        set tId to (item tIdx of tIds) as text
                        set u to item tIdx of tUrls
                        set ttl to item tIdx of tTitles
                        set isAct to "false"
                        if tIdx = activeIdx then set isAct to "true"
                        set rec to (wIdx as text) & us & (tIdx as text) & us & isAct & us & wId & us & tId & us & bStr & us & u & us & ttl
                        if outList is "" then
                            set outList to rec
                        else
                            set outList to outList & rs & rec
                        end if
                    end repeat
                end if
            end repeat
            return outList
        end tell
        """#
    }

    private static func parseWindowBounds(_ raw: String) -> GlobalRect? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let nums = trimmed.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard nums.count == 4 else { return nil }
        let width = max(0, nums[2] - nums[0])
        let height = max(0, nums[3] - nums[1])
        guard width > 0, height > 0 else { return nil }
        return GlobalRect(x: nums[0], y: nums[1], width: width, height: height)
    }

    /// Match Chrome AppleScript window IDs to macOS CGWindowIDs by bounds (with 1-to-1 fallback).
    public static func matchChromeWindowsToCGWindows(
        chromeWindows: [(chromeWindowId: Int, bounds: GlobalRect?)],
        cgWindows: [(windowId: CGWindowID, frame: GlobalRect)],
        tolerance: Double = 6.0
    ) -> [Int: CGWindowID] {
        var result: [Int: CGWindowID] = [:]
        var usedChromeIds: Set<Int> = []
        var usedCGIds: Set<CGWindowID> = []

        var candidates: [(chromeId: Int, cgId: CGWindowID, delta: Double)] = []
        for cw in chromeWindows {
            guard let b = cw.bounds else { continue }
            for cg in cgWindows {
                let dx = abs(b.x - cg.frame.x)
                let dy = abs(b.y - cg.frame.y)
                let dw = abs(b.width - cg.frame.width)
                let dh = abs(b.height - cg.frame.height)
                if dx <= tolerance && dy <= tolerance && dw <= tolerance && dh <= tolerance {
                    candidates.append((cw.chromeWindowId, cg.windowId, dx + dy + dw + dh))
                }
            }
        }
        candidates.sort {
            if $0.delta != $1.delta { return $0.delta < $1.delta }
            if $0.chromeId != $1.chromeId { return $0.chromeId < $1.chromeId }
            return $0.cgId < $1.cgId
        }
        for c in candidates {
            if !usedChromeIds.contains(c.chromeId) && !usedCGIds.contains(c.cgId) {
                result[c.chromeId] = c.cgId
                usedChromeIds.insert(c.chromeId)
                usedCGIds.insert(c.cgId)
            }
        }

        let remainingChrome = chromeWindows.filter { !usedChromeIds.contains($0.chromeWindowId) }
        let remainingCG = cgWindows.filter { !usedCGIds.contains($0.windowId) }
        if remainingChrome.count == 1 && remainingCG.count == 1 {
            result[remainingChrome[0].chromeWindowId] = remainingCG[0].windowId
        }
        return result
    }

    public func tabs() throws -> [String: Any] {
        let script = ChromeBridge.tabsScript()

        var appleScriptErrStderr: String?
        do {
            let res = try runAppleScript(script, timeoutSec: 5.0)
            if res.exitCode == 0 {
                var tabItems: [[String: Any]] = []
                var windowOrder: [Int] = []
                var windowMeta: [Int: (windowIndex: Int, tabCount: Int, activeTabId: Int?, activeTabRestricted: Bool, bounds: GlobalRect?)] = [:]
                let raw = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
                if !raw.isEmpty {
                    let records = raw.split(separator: Character(UnicodeScalar(30)), omittingEmptySubsequences: true)
                    for rec in records {
                        let parts = rec.split(separator: Character(UnicodeScalar(31)), maxSplits: 7, omittingEmptySubsequences: false).map(String.init)
                        guard parts.count >= 8,
                              let wIdx = ChromeBridge.parseAppleScriptInt(parts[0]),
                              let tIdx = ChromeBridge.parseAppleScriptInt(parts[1]),
                              let wId = ChromeBridge.parseAppleScriptInt(parts[3]),
                              let tId = ChromeBridge.parseAppleScriptInt(parts[4]) else { continue }
                        let bounds = ChromeBridge.parseWindowBounds(parts[5])
                        let url = parts[6]
                        let cleanTitle = parts[7].replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
                        let isActive = parts[2] == "true"
                        let isRestricted = ChromeBridge.isRestrictedOrSensitiveTab(title: cleanTitle, url: url)
                        tabItems.append([
                            "window_index": wIdx,
                            "tab_index": tIdx,
                            "chrome_window_id": wId,
                            "tab_id": tId,
                            "active": isActive,
                            "url": isRestricted ? "<RESTRICTED>" : url,
                            "title": isRestricted ? "<REDACTED>" : cleanTitle,
                            "restricted": isRestricted
                        ])
                        if var existing = windowMeta[wId] {
                            existing.tabCount += 1
                            if isActive {
                                existing.activeTabId = tId
                                existing.activeTabRestricted = isRestricted
                            }
                            if existing.bounds == nil { existing.bounds = bounds }
                            windowMeta[wId] = existing
                        } else {
                            windowOrder.append(wId)
                            windowMeta[wId] = (
                                windowIndex: wIdx,
                                tabCount: 1,
                                activeTabId: isActive ? tId : nil,
                                activeTabRestricted: isActive ? isRestricted : false,
                                bounds: bounds
                            )
                        }
                    }
                }
                let windowItems: [[String: Any]] = windowOrder.compactMap { wId in
                    guard let meta = windowMeta[wId] else { return nil }
                    var entry: [String: Any] = [
                        "window_index": meta.windowIndex,
                        "chrome_window_id": wId,
                        "tab_count": meta.tabCount,
                        "active_tab_restricted": meta.activeTabRestricted
                    ]
                    if let activeId = meta.activeTabId {
                        entry["active_tab_id"] = activeId
                    }
                    if let b = meta.bounds {
                        entry["bounds"] = b.toArray()
                    }
                    return entry
                }
                return [
                    "ok": true,
                    "action": "tabs",
                    "backend": "apple_events",
                    "count": tabItems.count,
                    "tabs": tabItems,
                    "windows": windowItems
                ]
            }
            appleScriptErrStderr = res.stderr
        } catch {
            appleScriptErrStderr = error.localizedDescription
        }

        if let cdpTabs = fetchCDPTabs() {
            return [
                "ok": true,
                "action": "tabs",
                "backend": "cdp",
                "count": cdpTabs.count,
                "tabs": cdpTabs
            ]
        }

        if let errText = appleScriptErrStderr {
            let mapped = mapAppleScriptError(errText)
            if mapped.code == .needsPermission {
                throw mapped
            }
        }

        throw CUError(
            .actionFailed,
            "Failed to list Google Chrome tabs via Apple Events or local CDP (127.0.0.1:9222). Ensure Google Chrome is open and Automation permissions are allowed."
        )
    }

    public static func focusTabScript(background: Bool) -> String {
        let badList = chromeSensitiveAppleScriptList()
        if background {
            return """
            on run argv
                set wIdx to (item 1 of argv) as integer
                set tIdx to (item 2 of argv) as integer
                set tIdStr to item 3 of argv
                set us to character id 31
                tell application "Google Chrome"
                    if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                    set targetWin to missing value
                    set targetTabIdx to 0
                    if tIdStr is not "" and tIdStr is not "0" then
                        repeat with w in windows
                            repeat with k from 1 to (count of tabs of w)
                                if ((id of tab k of w) as text) = tIdStr then
                                    set targetWin to w
                                    set targetTabIdx to k
                                    exit repeat
                                end if
                            end repeat
                            if targetWin is not missing value then exit repeat
                        end repeat
                        if targetWin is missing value then error "NO_CHROME_TAB"
                        set t to tab targetTabIdx of targetWin
                        set u to URL of t
                        set ttl to title of t
                        ignoring case
                            repeat with badPat in \(badList)
                                if (u contains badPat) or (ttl contains badPat) then
                                    return "PRECHECK_SENSITIVE" & us & ttl & us & u & us & badPat
                                end if
                            end repeat
                        end ignoring
                        set active tab index of targetWin to targetTabIdx
                        return "OK" & us & (index of targetWin as text) & us & (targetTabIdx as text) & us & ((id of targetWin) as text) & us & ((id of t) as text) & us & u & us & ttl
                    end if
                    if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                    if tIdx > (count of tabs of window wIdx) then error "NO_CHROME_TAB"
                    set t to tab tIdx of window wIdx
                    set u to URL of t
                    set ttl to title of t
                    set active tab index of window wIdx to tIdx
                    return "OK" & us & (wIdx as text) & us & (tIdx as text) & us & ((id of window wIdx) as text) & us & ((id of t) as text) & us & u & us & ttl
                end tell
            end run
            """
        }
        return """
        on run argv
            set wIdx to (item 1 of argv) as integer
            set tIdx to (item 2 of argv) as integer
            set tIdStr to item 3 of argv
            set us to character id 31
            tell application "Google Chrome"
                if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                set targetWin to missing value
                set targetTabIdx to 0
                if tIdStr is not "" and tIdStr is not "0" then
                    repeat with w in windows
                        repeat with k from 1 to (count of tabs of w)
                            if ((id of tab k of w) as text) = tIdStr then
                                set targetWin to w
                                set targetTabIdx to k
                                exit repeat
                            end if
                        end repeat
                        if targetWin is not missing value then exit repeat
                    end repeat
                    if targetWin is missing value then error "NO_CHROME_TAB"
                    set t to tab targetTabIdx of targetWin
                    set u to URL of t
                    set ttl to title of t
                    ignoring case
                        repeat with badPat in \(badList)
                            if (u contains badPat) or (ttl contains badPat) then
                                return "PRECHECK_SENSITIVE" & us & ttl & us & u & us & badPat
                            end if
                        end repeat
                    end ignoring
                    set winId to (id of targetWin) as text
                    set tabId to (id of t) as text
                    set active tab index of targetWin to targetTabIdx
                    set index of targetWin to 1
                    activate
                    return "OK" & us & "1" & us & (targetTabIdx as text) & us & winId & us & tabId & us & u & us & ttl
                end if
                if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                if tIdx > (count of tabs of window wIdx) then error "NO_CHROME_TAB"
                set t to tab tIdx of window wIdx
                set u to URL of t
                set ttl to title of t
                set winId to (id of window wIdx) as text
                set tabId to (id of t) as text
                set active tab index of window wIdx to tIdx
                set index of window wIdx to 1
                activate
                return "OK" & us & "1" & us & (tIdx as text) & us & winId & us & tabId & us & u & us & ttl
            end tell
        end run
        """
    }

    public func focusTab(
        windowIndex: Int?,
        tabIndex: Int?,
        tabId: Int? = nil,
        urlContains: String?,
        background: Bool = false
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)

        // Fast single-Apple-Event path when tab_id is provided directly.
        if let tid = tabId, (urlContains ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let script = ChromeBridge.focusTabScript(background: background)
            let res = try runAppleScript(script, args: ["0", "0", String(tid)], timeoutSec: 5.0)
            if res.exitCode != 0 {
                throw mapAppleScriptError(res.stderr)
            }
            let parts = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
                .split(separator: Character(UnicodeScalar(31)), maxSplits: 6, omittingEmptySubsequences: false)
                .map(String.init)
            if parts.first == "PRECHECK_SENSITIVE" {
                throw CUError(.needsHuman, "Matched Chrome tab is restricted or sensitive; focus skipped.")
            }
            if parts.first == "OK", parts.count >= 7 {
                let wIdx = ChromeBridge.parseAppleScriptInt(parts[1]) ?? 1
                let tIdx = ChromeBridge.parseAppleScriptInt(parts[2]) ?? 1
                let wid = ChromeBridge.parseAppleScriptInt(parts[3])
                let resolvedTid = ChromeBridge.parseAppleScriptInt(parts[4]) ?? tid
                let targetURL = parts[5]
                let targetTitle = parts[6]
                try enforceTabSafety(title: targetTitle, url: targetURL)
                var out: [String: Any] = [
                    "ok": true,
                    "action": "focus_tab",
                    "backend": "apple_events",
                    "background": background,
                    "window_index": wIdx,
                    "tab_index": tIdx,
                    "tab_id": resolvedTid,
                    "url": targetURL,
                    "title": targetTitle
                ]
                if let wid { out["chrome_window_id"] = wid }
                return out
            }
        }

        let current = try tabs()
        let backend = current["backend"] as? String ?? "apple_events"
        guard let list = current["tabs"] as? [[String: Any]], !list.isEmpty else {
            throw CUError(.outOfScope, "No open Chrome tabs found.")
        }

        var matched: [String: Any]?
        if let tid = tabId {
            matched = list.first { ($0["tab_id"] as? Int) == tid }
        } else if let needle = urlContains?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !needle.isEmpty {
            matched = list.first { item in
                if (item["restricted"] as? Bool) == true { return false }
                let u = (item["url"] as? String ?? "").lowercased()
                let t = (item["title"] as? String ?? "").lowercased()
                return u.contains(needle) || t.contains(needle)
            }
        } else if let wIdx = windowIndex, let tIdx = tabIndex {
            matched = list.first {
                ($0["window_index"] as? Int) == wIdx && ($0["tab_index"] as? Int) == tIdx
            }
        } else if let tIdx = tabIndex {
            matched = list.first { ($0["tab_index"] as? Int) == tIdx }
        } else {
            throw CUError(.invalidParams, "focus_tab requires tab_id, tab_index, (window_index + tab_index), or url_contains.")
        }

        guard let target = matched else {
            throw CUError(.outOfScope, "No accessible Chrome tab matched focus criteria.")
        }
        if (target["restricted"] as? Bool) == true {
            throw CUError(.needsHuman, "Matched Chrome tab is restricted or sensitive; focus skipped.")
        }

        let targetURL = target["url"] as? String ?? ""
        if case .failure(let err) = ChromeBridge.validateTargetURL(targetURL) {
            throw err
        }

        if backend == "cdp" {
            if let targetId = target["cdp_id"] as? String, !targetId.isEmpty, activateCDPTab(id: targetId) {
                return [
                    "ok": true,
                    "action": "focus_tab",
                    "backend": "cdp",
                    "cdp_id": targetId,
                    "url": targetURL,
                    "title": target["title"] as? String ?? ""
                ]
            }
            throw CUError(.needsPermission, "Chrome tab discovery fell back to CDP; cannot focus via Apple Events without Automation permission.")
        }

        guard let wIdx = target["window_index"] as? Int,
              let tIdx = target["tab_index"] as? Int else {
            throw CUError(.outOfScope, "Tab descriptor missing Chrome window_index/tab_index.")
        }
        let resolvedTabId = (target["tab_id"] as? Int) ?? tabId ?? 0

        let script = ChromeBridge.focusTabScript(background: background)
        let res = try runAppleScript(script, args: [String(wIdx), String(tIdx), String(resolvedTabId)], timeoutSec: 5.0)
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        var out: [String: Any] = [
            "ok": true,
            "action": "focus_tab",
            "backend": "apple_events",
            "background": background,
            "window_index": wIdx,
            "tab_index": tIdx,
            "url": targetURL,
            "title": target["title"] as? String ?? ""
        ]
        if resolvedTabId > 0 { out["tab_id"] = resolvedTabId }
        if let wid = target["chrome_window_id"] as? Int { out["chrome_window_id"] = wid }
        return out
    }

    public static func newTabScript(background: Bool) -> String {
        if background {
            return #"""
            on run argv
                set targetUrl to item 1 of argv
                set wIdx to (item 2 of argv) as integer
                set skipDelay to false
                if (count of argv) >= 3 and (item 3 of argv) is "1" then set skipDelay to true
                set prefWinId to ""
                if (count of argv) >= 4 then set prefWinId to item 4 of argv
                tell application "Google Chrome"
                    set createdWin to false
                    if (count of windows) = 0 then
                        set targetWin to make new window
                        set createdWin to true
                    else if wIdx > 0 then
                        if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                        set targetWin to window wIdx
                    else
                        set foundPref to false
                        if prefWinId is not "" then
                            repeat with w in windows
                                if ((id of w) as text) = prefWinId then
                                    set targetWin to w
                                    set foundPref to true
                                    exit repeat
                                end if
                            end repeat
                        end if
                        if not foundPref then
                            if (count of windows) > 1 and frontmost then
                                set targetWin to window 2
                            else
                                set targetWin to front window
                            end if
                        end if
                    end if
                    set origTabIdx to active tab index of targetWin
                    if createdWin then
                        set newTab to active tab of targetWin
                        set URL of newTab to targetUrl
                        set newIdx to active tab index of targetWin
                    else
                        set newTab to make new tab at end of tabs of targetWin with properties {URL:targetUrl}
                        set newIdx to count of tabs of targetWin
                        set active tab index of targetWin to origTabIdx
                    end if
                    set actualWinIdx to index of targetWin
                    set winId to (id of targetWin) as text
                    set tabId to (id of newTab) as text
                    set us to character id 31
                    if not skipDelay then delay 0.08
                    return (actualWinIdx as text) & us & (newIdx as text) & us & (title of newTab) & us & (URL of newTab) & us & winId & us & tabId & us & (createdWin as text)
                end tell
            end run
            """#
        }
        return #"""
        on run argv
            set targetUrl to item 1 of argv
            set wIdx to (item 2 of argv) as integer
            set skipDelay to false
            if (count of argv) >= 3 and (item 3 of argv) is "1" then set skipDelay to true
            tell application "Google Chrome"
                set createdWin to false
                if (count of windows) = 0 then
                    set targetWin to make new window
                    set createdWin to true
                else
                    set targetWin to front window
                    if wIdx > 0 then
                        if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                        set targetWin to window wIdx
                    end if
                end if
                if createdWin then
                    set newTab to active tab of targetWin
                    set URL of newTab to targetUrl
                    set newIdx to active tab index of targetWin
                else
                    set newTab to make new tab at end of tabs of targetWin with properties {URL:targetUrl}
                    set newIdx to count of tabs of targetWin
                    set active tab index of targetWin to newIdx
                end if
                set winId to (id of targetWin) as text
                set tabId to (id of newTab) as text
                set index of targetWin to 1
                activate
                set us to character id 31
                if not skipDelay then delay 0.08
                set outTitle to ""
                set outUrl to targetUrl
                repeat with w in windows
                    repeat with tItem in tabs of w
                        if ((id of tItem) as text) = tabId then
                            set outTitle to title of tItem
                            set outUrl to URL of tItem
                            exit repeat
                        end if
                    end repeat
                    if outTitle is not "" then exit repeat
                end repeat
                return "1" & us & (newIdx as text) & us & outTitle & us & outUrl & us & winId & us & tabId & us & (createdWin as text)
            end tell
        end run
        """#
    }

    public static func newWindowScript(background: Bool) -> String {
        if background {
            return #"""
            on run argv
                set targetUrl to item 1 of argv
                set skipDelay to false
                if (count of argv) >= 2 and (item 2 of argv) is "1" then set skipDelay to true
                tell application "Google Chrome"
                    set wCountBefore to count of windows
                    set newWin to make new window
                    set newTab to active tab of newWin
                    set URL of newTab to targetUrl
                    if wCountBefore >= 1 then
                        try
                            set index of newWin to (count of windows)
                        end try
                    end if
                    set actualWinIdx to index of newWin
                    set newIdx to active tab index of newWin
                    set winId to (id of newWin) as text
                    set tabId to (id of newTab) as text
                    set us to character id 31
                    if not skipDelay then delay 0.08
                    return (actualWinIdx as text) & us & (newIdx as text) & us & (title of newTab) & us & (URL of newTab) & us & winId & us & tabId
                end tell
            end run
            """#
        }
        return #"""
        on run argv
            set targetUrl to item 1 of argv
            set skipDelay to false
            if (count of argv) >= 2 and (item 2 of argv) is "1" then set skipDelay to true
            tell application "Google Chrome"
                set newWin to make new window
                set newTab to active tab of newWin
                set URL of newTab to targetUrl
                set index of newWin to 1
                activate
                set newIdx to active tab index of newWin
                set winId to (id of newWin) as text
                set tabId to (id of newTab) as text
                set us to character id 31
                if not skipDelay then delay 0.08
                return "1" & us & (newIdx as text) & us & (title of newTab) & us & (URL of newTab) & us & winId & us & tabId
            end tell
        end run
        """#
    }

    private func waitForTabReady(
        tabId: Int?,
        windowIndex: Int?,
        tabIndex: Int?,
        targetURL: String,
        preURL: String?,
        initialTitle: String,
        initialURL: String,
        timeoutMs: Int
    ) throws -> (ready: Bool, title: String, url: String) {
        let wantPath = URL(string: targetURL)?.path ?? ""
        let boundedMs = max(500, min(30_000, timeoutMs))
        let deadline = Date().addingTimeInterval(Double(boundedMs) / 1000.0)
        var finalTitle = initialTitle
        var finalURL = initialURL
        var pollSec = 0.05

        while Date() < deadline {
            do {
                let chk = try executeAtomicJS(
                    "JSON.stringify({ ready: document.readyState, path: location.pathname, url: location.href, title: document.title })",
                    windowIndex: tabId == nil ? windowIndex : nil,
                    tabIndex: tabId == nil ? tabIndex : nil,
                    tabId: tabId
                )
                if let data = chk.payload.data(using: .utf8),
                   let obj = JSONCodec.parseObject(data) {
                    let rdy = (obj["ready"] as? String) ?? ""
                    let p = (obj["path"] as? String) ?? ""
                    let curURL = (obj["url"] as? String) ?? chk.url
                    let curTitle = (obj["title"] as? String) ?? chk.title
                    finalTitle = curTitle
                    finalURL = curURL

                    let lowerURL = curURL.lowercased()
                    let isRealHTTP = (lowerURL.hasPrefix("http://") || lowerURL.hasPrefix("https://"))
                        && !lowerURL.hasPrefix("chrome-error://")
                    if rdy == "complete" && isRealHTTP {
                        if let preURL {
                            // For navigate(): consider ready once document navigated away from preURL or matches target
                            if curURL != preURL || wantPath.isEmpty || p == wantPath || curURL == targetURL {
                                return (true, finalTitle, finalURL)
                            }
                        } else {
                            // For new_tab/new_window: accept any completed non-blank http(s) page (handles HTTP redirects cleanly)
                            return (true, finalTitle, finalURL)
                        }
                    }
                }
            } catch let err as CUError {
                // Never swallow security, human-handoff, or out-of-scope errors during wait_ready!
                if err.code == .needsHuman || err.code == .deniedApp || err.code == .outOfScope || err.code == .modalSheetOpen {
                    throw err
                }
            } catch {
                // Transient JS execution miss while tab initializes; keep polling until deadline.
            }
            Thread.sleep(forTimeInterval: pollSec)
            pollSec = min(0.12, pollSec + 0.03)
        }
        return (false, finalTitle, finalURL)
    }

    public func newTab(
        url: String,
        windowIndex: Int? = nil,
        background: Bool = true,
        waitReady: Bool = false,
        timeoutMs: Int = 8000,
        preferredWindowId: Int? = nil
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: nil, tabId: nil)
        if case .failure(let err) = ChromeBridge.validateNavigationURL(url) {
            throw err
        }

        let wIdx = windowIndex ?? 0
        let skipDelayStr = waitReady ? "1" : "0"
        let prefWinStr = preferredWindowId.map { String($0) } ?? ""
        let res = try runAppleScript(
            ChromeBridge.newTabScript(background: background),
            args: [url, String(wIdx), skipDelayStr, prefWinStr],
            timeoutSec: 6.0
        )
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let parts = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            .split(separator: Character(UnicodeScalar(31)), maxSplits: 6, omittingEmptySubsequences: false)
            .map(String.init)
        let resolvedWIdx = (parts.count > 0 ? ChromeBridge.parseAppleScriptInt(parts[0]) : nil) ?? (windowIndex ?? 1)
        let newIdx = (parts.count > 1 ? ChromeBridge.parseAppleScriptInt(parts[1]) : nil) ?? 1
        var finalTitle = parts.count > 2 ? parts[2] : ""
        var finalURL = parts.count > 3 ? parts[3] : url
        let resolvedWinId = parts.count > 4 ? ChromeBridge.parseAppleScriptInt(parts[4]) : nil
        let resolvedTabId = parts.count > 5 ? ChromeBridge.parseAppleScriptInt(parts[5]) : nil
        let createdWindow = parts.count > 6 ? (parts[6].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true") : false

        var readySatisfied = !waitReady
        if waitReady {
            do {
                let wr = try waitForTabReady(
                    tabId: resolvedTabId,
                    windowIndex: resolvedWIdx,
                    tabIndex: newIdx,
                    targetURL: url,
                    preURL: nil,
                    initialTitle: finalTitle,
                    initialURL: finalURL,
                    timeoutMs: timeoutMs
                )
                readySatisfied = wr.ready
                finalTitle = wr.title
                finalURL = wr.url
            } catch let err as CUError {
                if err.code == .deniedApp, let tid = resolvedTabId {
                    _ = try? closeTab(tabId: tid, expectedHost: nil, checkUserViewing: false, skipHostCheck: true)
                }
                throw err
            }
        }

        if !finalURL.isEmpty {
            do {
                try enforceTabSafety(title: finalTitle, url: finalURL)
            } catch let err as CUError {
                // Close newly opened tab only if it redirected to a hard-denied URL; leave .needsHuman open for human handoff.
                if err.code == .deniedApp, let tid = resolvedTabId {
                    _ = try? closeTab(tabId: tid, expectedHost: nil, checkUserViewing: false, skipHostCheck: true)
                }
                throw err
            }
        }

        var out: [String: Any] = [
            "ok": true,
            "action": "new_tab",
            "window_index": resolvedWIdx,
            "tab_index": newIdx,
            "created_window": createdWindow,
            "background": background,
            "wait_ready": waitReady,
            "timed_out": waitReady ? !readySatisfied : false,
            "title": finalTitle,
            "url": finalURL
        ]
        if let resolvedWinId { out["chrome_window_id"] = resolvedWinId }
        if let resolvedTabId { out["tab_id"] = resolvedTabId }
        return out
    }

    public func newWindow(
        url: String,
        background: Bool = true,
        waitReady: Bool = false,
        timeoutMs: Int = 8000
    ) throws -> [String: Any] {
        if case .failure(let err) = ChromeBridge.validateNavigationURL(url) {
            throw err
        }

        let skipDelayStr = waitReady ? "1" : "0"
        let res = try runAppleScript(
            ChromeBridge.newWindowScript(background: background),
            args: [url, skipDelayStr],
            timeoutSec: 6.0
        )
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let parts = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            .split(separator: Character(UnicodeScalar(31)), maxSplits: 5, omittingEmptySubsequences: false)
            .map(String.init)
        let resolvedWIdx = (parts.count > 0 ? ChromeBridge.parseAppleScriptInt(parts[0]) : nil) ?? 1
        let newIdx = (parts.count > 1 ? ChromeBridge.parseAppleScriptInt(parts[1]) : nil) ?? 1
        var finalTitle = parts.count > 2 ? parts[2] : ""
        var finalURL = parts.count > 3 ? parts[3] : url
        let resolvedWinId = parts.count > 4 ? ChromeBridge.parseAppleScriptInt(parts[4]) : nil
        let resolvedTabId = parts.count > 5 ? ChromeBridge.parseAppleScriptInt(parts[5]) : nil

        var readySatisfied = !waitReady
        if waitReady {
            do {
                let wr = try waitForTabReady(
                    tabId: resolvedTabId,
                    windowIndex: resolvedWIdx,
                    tabIndex: newIdx,
                    targetURL: url,
                    preURL: nil,
                    initialTitle: finalTitle,
                    initialURL: finalURL,
                    timeoutMs: timeoutMs
                )
                readySatisfied = wr.ready
                finalTitle = wr.title
                finalURL = wr.url
            } catch let err as CUError {
                if err.code == .deniedApp, let tid = resolvedTabId {
                    _ = try? closeTab(tabId: tid, expectedHost: nil, checkUserViewing: false, skipHostCheck: true)
                }
                throw err
            }
        }

        if !finalURL.isEmpty {
            do {
                try enforceTabSafety(title: finalTitle, url: finalURL)
            } catch let err as CUError {
                if err.code == .deniedApp, let tid = resolvedTabId {
                    _ = try? closeTab(tabId: tid, expectedHost: nil, checkUserViewing: false, skipHostCheck: true)
                }
                throw err
            }
        }

        var out: [String: Any] = [
            "ok": true,
            "action": "new_window",
            "window_index": resolvedWIdx,
            "tab_index": newIdx,
            "created_window": true,
            "background": background,
            "wait_ready": waitReady,
            "timed_out": waitReady ? !readySatisfied : false,
            "title": finalTitle,
            "url": finalURL
        ]
        if let resolvedWinId { out["chrome_window_id"] = resolvedWinId }
        if let resolvedTabId { out["tab_id"] = resolvedTabId }
        return out
    }

    public static func navigateScript() -> String {
        #"""
        on run argv
            set targetUrl to item 1 of argv
            set wIdx to (item 2 of argv) as integer
            set tIdx to (item 3 of argv) as integer
            set tIdStr to item 4 of argv
            set expNeedle to item 5 of argv
            set skipDelay to false
            if (count of argv) >= 6 and (item 6 of argv) is "1" then set skipDelay to true
            tell application "Google Chrome"
                if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                set targetWin to front window
                set targetTab to active tab of targetWin
                if tIdStr is not "" and tIdStr is not "0" then
                    set foundTab to false
                    repeat with w in windows
                        repeat with tItem in tabs of w
                            if ((id of tItem) as text) = tIdStr then
                                set targetWin to w
                                set targetTab to tItem
                                set foundTab to true
                                exit repeat
                            end if
                        end repeat
                        if foundTab then exit repeat
                    end repeat
                    if not foundTab then error "NO_CHROME_TAB"
                else
                    if wIdx > 0 then
                        if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                        set targetWin to window wIdx
                    end if
                    set targetTab to active tab of targetWin
                    if tIdx > 0 then
                        if tIdx > (count of tabs of targetWin) then error "NO_CHROME_TAB"
                        set targetTab to tab tIdx of targetWin
                    end if
                end if
                set matchedWinId to (id of targetWin) as text
                set matchedTabId to (id of targetTab) as text
                set preUrl to URL of targetTab
                if expNeedle is not "" then
                    ignoring case
                        if preUrl does not contain expNeedle then error "EXPECTED_URL_MISMATCH"
                    end ignoring
                end if
                set us to character id 31
                set URL of targetTab to targetUrl
                if not skipDelay then delay 0.08
                set outTitle to ""
                set outUrl to targetUrl
                set foundAfter to false
                repeat with w in windows
                    repeat with tItem in tabs of w
                        if ((id of tItem) as text) = matchedTabId then
                            set outTitle to title of tItem
                            set outUrl to URL of tItem
                            set matchedWinId to (id of w) as text
                            set foundAfter to true
                            exit repeat
                        end if
                    end repeat
                    if foundAfter then exit repeat
                end repeat
                return outTitle & us & outUrl & us & matchedTabId & us & matchedWinId & us & preUrl
            end tell
        end run
        """#
    }

    public func navigate(
        url: String,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        waitReady: Bool = false,
        timeoutMs: Int = 8000
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        if case .failure(let err) = ChromeBridge.validateNavigationURL(url) {
            throw err
        }

        let wIdx = windowIndex ?? 0
        let tIdx = tabIndex ?? 0
        let tId = tabId ?? 0
        let expNeedle = expectedUrlContains?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let skipDelayStr = waitReady ? "1" : "0"
        let res = try runAppleScript(ChromeBridge.navigateScript(), args: [url, String(wIdx), String(tIdx), String(tId), expNeedle, skipDelayStr], timeoutSec: 6.0)
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let parts = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            .split(separator: Character(UnicodeScalar(31)), maxSplits: 4, omittingEmptySubsequences: false)
            .map(String.init)
        var finalTitle = parts.count > 0 ? parts[0] : ""
        var finalURL = parts.count > 1 ? parts[1] : url
        let resolvedTabId = (parts.count > 2 ? ChromeBridge.parseAppleScriptInt(parts[2]) : nil) ?? tabId
        let resolvedWinId = parts.count > 3 ? ChromeBridge.parseAppleScriptInt(parts[3]) : nil
        let preURL = parts.count > 4 ? parts[4] : nil

        var readySatisfied = !waitReady
        if waitReady {
            let wr = try waitForTabReady(
                tabId: resolvedTabId,
                windowIndex: windowIndex,
                tabIndex: tabIndex,
                targetURL: url,
                preURL: preURL,
                initialTitle: finalTitle,
                initialURL: finalURL,
                timeoutMs: timeoutMs
            )
            readySatisfied = wr.ready
            finalTitle = wr.title
            finalURL = wr.url
        }

        // Post-redirect gate: catch redirects into internal chrome:// or credential/login pages.
        if !finalURL.isEmpty {
            try enforceTabSafety(title: finalTitle, url: finalURL)
        }

        var out: [String: Any] = [
            "ok": true,
            "action": "navigate",
            "window_index": windowIndex as Any,
            "tab_index": tabIndex as Any,
            "wait_ready": waitReady,
            "timed_out": waitReady ? !readySatisfied : false,
            "title": finalTitle,
            "url": finalURL
        ]
        if let resolvedWinId { out["chrome_window_id"] = resolvedWinId }
        if let resolvedTabId { out["tab_id"] = resolvedTabId }
        return out
    }

    // MARK: - Safe Tab & Window Closing

    public static func closeTabScript() -> String {
        #"""
        on run argv
            set tIdStr to item 1 of argv
            set expectedHost to item 2 of argv
            set checkViewing to (item 3 of argv) is "1"
            set skipHostCheck to (item 4 of argv) is "1"
            tell application "Google Chrome"
                if (count of windows) = 0 then return "ALREADY_CLOSED" & (character id 31) & ""
                set matchedWinId to ""
                set curUrl to ""
                set foundTab to false
                repeat with w in windows
                    set wIdCandidate to (id of w) as text
                    repeat with tItem in tabs of w
                        if ((id of tItem) as text) = tIdStr then
                            set matchedWinId to wIdCandidate
                            set curUrl to URL of tItem
                            set foundTab to true
                            exit repeat
                        end if
                    end repeat
                    if foundTab then exit repeat
                end repeat
                if not foundTab then return "ALREADY_CLOSED" & (character id 31) & ""
                set us to character id 31
                if checkViewing and frontmost then
                    if ((id of (active tab of front window)) as text) = tIdStr then
                        return "SKIPPED_USER_VIEWING" & us & curUrl
                    end if
                end if
                if (not skipHostCheck) and expectedHost is not "" then
                    ignoring case
                        if (curUrl is not "") and (curUrl is not "about:blank") and (curUrl is not "chrome://newtab/") and (curUrl does not contain expectedHost) then
                            return "SKIPPED_USER_NAVIGATED" & us & curUrl
                        end if
                    end ignoring
                end if
                set closedAttempted to false
                repeat with w in windows
                    repeat with tItem in tabs of w
                        if ((id of tItem) as text) = tIdStr then
                            try
                                close tItem
                            on error
                            end try
                            set closedAttempted to true
                            exit repeat
                        end if
                    end repeat
                    if closedAttempted then exit repeat
                end repeat
                set stillExists to false
                repeat with w in windows
                    repeat with tItem in tabs of w
                        if ((id of tItem) as text) = tIdStr then
                            set stillExists to true
                            exit repeat
                        end if
                    end repeat
                    if stillExists then exit repeat
                end repeat
                if stillExists then
                    return "CLOSE_BLOCKED" & us & curUrl
                end if
                return "CLOSED" & us & curUrl
            end tell
        end run
        """#
    }

    public static func closeTabsBatchScript() -> String {
        #"""
        on run argv
            set rs to character id 30
            set us to character id 31
            set outLines to ""
            tell application "Google Chrome"
                if (count of windows) = 0 then return ""
                repeat with pairStr in argv
                    set AppleScript's text item delimiters to "|"
                    set parts to text items of (pairStr as text)
                    set AppleScript's text item delimiters to ""
                    set tIdStr to item 1 of parts
                    set expHost to ""
                    if (count of parts) >= 2 then set expHost to item 2 of parts
                    set chkViewing to true
                    if (count of parts) >= 3 and (item 3 of parts) is "0" then set chkViewing to false
                    set isFront to frontmost
                    set frontActiveId to ""
                    if isFront and (count of windows) > 0 then
                        set frontActiveId to (id of (active tab of front window)) as text
                    end if
                    set foundTab to false
                    set curUrl to ""
                    repeat with w in windows
                        repeat with tItem in tabs of w
                            if ((id of tItem) as text) = tIdStr then
                                set curUrl to URL of tItem
                                set foundTab to true
                                exit repeat
                            end if
                        end repeat
                        if foundTab then exit repeat
                    end repeat
                    set lineOut to ""
                    if not foundTab then
                        set lineOut to tIdStr & us & "ALREADY_CLOSED" & us & ""
                    else
                        if chkViewing and isFront and frontActiveId = tIdStr then
                            set lineOut to tIdStr & us & "SKIPPED_USER_VIEWING" & us & curUrl
                        else
                            set hostOk to true
                            if expHost is not "" then
                                ignoring case
                                    if (curUrl is not "") and (curUrl is not "about:blank") and (curUrl is not "chrome://newtab/") and (curUrl does not contain expHost) then
                                        set hostOk to false
                                    end if
                                end ignoring
                            end if
                            if not hostOk then
                                set lineOut to tIdStr & us & "SKIPPED_USER_NAVIGATED" & us & curUrl
                            else
                                set closedAttempted to false
                                repeat with w in windows
                                    repeat with tItem in tabs of w
                                        if ((id of tItem) as text) = tIdStr then
                                            try
                                                close tItem
                                            on error
                                            end try
                                            set closedAttempted to true
                                            exit repeat
                                        end if
                                    end repeat
                                    if closedAttempted then exit repeat
                                end repeat
                                set stillExists to false
                                repeat with w in windows
                                    repeat with tItem in tabs of w
                                        if ((id of tItem) as text) = tIdStr then
                                            set stillExists to true
                                            exit repeat
                                        end if
                                    end repeat
                                    if stillExists then exit repeat
                                end repeat
                                if stillExists then
                                    set lineOut to tIdStr & us & "CLOSE_BLOCKED" & us & curUrl
                                else
                                    set lineOut to tIdStr & us & "CLOSED" & us & curUrl
                                end if
                            end if
                        end if
                    end if
                    if outLines is "" then
                        set outLines to lineOut
                    else
                        set outLines to outLines & rs & lineOut
                    end if
                end repeat
            end tell
            return outLines
        end run
        """#
    }

    public func resolveTabId(windowIndex: Int?, tabIndex: Int?) throws -> Int {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: nil)
        let wIdx = windowIndex ?? 0
        let tIdx = tabIndex ?? 0
        let script = #"""
        on run argv
            set wIdx to (item 1 of argv) as integer
            set tIdx to (item 2 of argv) as integer
            tell application "Google Chrome"
                if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                set targetWin to front window
                if wIdx > 0 then
                    if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                    set targetWin to window wIdx
                end if
                if tIdx > 0 then
                    if tIdx > (count of tabs of targetWin) then error "NO_CHROME_TAB"
                    set t to tab tIdx of targetWin
                else
                    set t to active tab of targetWin
                end if
                return (id of t) as text
            end tell
        end run
        """#
        let res = try runAppleScript(script, args: [String(wIdx), String(tIdx)], timeoutSec: 4.0)
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        guard let tid = ChromeBridge.parseAppleScriptInt(res.stdout) else {
            throw CUError(.outOfScope, "Could not resolve Chrome tab_id.")
        }
        return tid
    }

    public func closeTab(
        tabId: Int,
        expectedHost: String?,
        checkUserViewing: Bool,
        skipHostCheck: Bool = false
    ) throws -> (status: String, url: String) {
        try ChromeBridge.validatePositiveIndices(windowIndex: nil, tabIndex: nil, tabId: tabId)
        let res = try runAppleScript(
            ChromeBridge.closeTabScript(),
            args: [String(tabId), expectedHost ?? "", checkUserViewing ? "1" : "0", skipHostCheck ? "1" : "0"],
            timeoutSec: 4.0
        )
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let parts = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            .split(separator: Character(UnicodeScalar(31)), maxSplits: 1, omittingEmptySubsequences: false)
            .map(String.init)
        let status = parts.first ?? "CLOSED"
        let url = parts.count > 1 ? parts[1] : ""
        return (status, url)
    }

    public func closeOwnedTabsBatch(
        _ tabs: [(tabId: Int, expectedHost: String, checkUserViewing: Bool)],
        timeoutSec: Double = 2.0
    ) throws -> [(tabId: Int, status: String, url: String)] {
        guard !tabs.isEmpty else { return [] }
        let args = tabs.map { "\($0.tabId)|\($0.expectedHost)|\($0.checkUserViewing ? "1" : "0")" }
        let res = try runAppleScript(ChromeBridge.closeTabsBatchScript(), args: args, timeoutSec: timeoutSec)
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let raw = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        guard !raw.isEmpty else { return [] }
        let records = raw.split(separator: Character(UnicodeScalar(30)), omittingEmptySubsequences: true)
        var out: [(tabId: Int, status: String, url: String)] = []
        for rec in records {
            let parts = rec.split(separator: Character(UnicodeScalar(31)), maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2, let tid = ChromeBridge.parseAppleScriptInt(parts[0]) else { continue }
            let status = parts[1]
            let url = parts.count > 2 ? parts[2] : ""
            out.append((tid, status, url))
        }
        return out
    }

    public func closeOwnedTabsBatch(
        _ tabs: [(tabId: Int, expectedHost: String)],
        checkUserViewing: Bool = true,
        timeoutSec: Double = 2.0
    ) throws -> [(tabId: Int, status: String, url: String)] {
        let expanded = tabs.map { ($0.tabId, $0.expectedHost, checkUserViewing) }
        return try closeOwnedTabsBatch(expanded, timeoutSec: timeoutSec)
    }

    public static func closeWindowAllowUnownedScript() -> String {
        #"""
        on run argv
            set winIdStr to item 1 of argv
            tell application "Google Chrome"
                set found to false
                repeat with w in windows
                    if ((id of w) as text) = winIdStr then
                        set tabCount to count of tabs of w
                        try
                            close w
                        on error
                        end try
                        set found to true
                        exit repeat
                    end if
                end repeat
                if not found then return "ALREADY_CLOSED"
                repeat with w in windows
                    if ((id of w) as text) = winIdStr then return "CLOSE_BLOCKED"
                end repeat
                return "WINDOW_CLOSED"
            end tell
        end run
        """#
    }

    public static func listWindowTabsScript() -> String {
        #"""
        on run argv
            set winIdStr to item 1 of argv
            tell application "Google Chrome"
                set found to false
                set outStr to ""
                repeat with w in windows
                    if ((id of w) as text) = winIdStr then
                        set found to true
                        repeat with t in tabs of w
                            set tidText to (id of t) as text
                            if outStr is "" then
                                set outStr to tidText
                            else
                                set outStr to outStr & "," & tidText
                            end if
                        end repeat
                        exit repeat
                    end if
                end repeat
                if not found then return "ALREADY_CLOSED"
                return outStr
            end tell
        end run
        """#
    }

    public func closeWindow(
        chromeWindowId: Int,
        ownedTabIds: Set<Int>,
        expectedHostByTabId: [Int: String] = [:],
        allowUnowned: Bool,
        force: Bool = false
    ) throws -> [String: Any] {
        guard chromeWindowId > 0 else {
            throw CUError(.invalidParams, "chrome_window_id must be >= 1.")
        }
        if allowUnowned {
            let res = try runAppleScript(ChromeBridge.closeWindowAllowUnownedScript(), args: [String(chromeWindowId)], timeoutSec: 4.0)
            if res.exitCode != 0 {
                throw mapAppleScriptError(res.stderr)
            }
            let st = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return [
                "ok": st != "CLOSE_BLOCKED",
                "action": "close_window",
                "chrome_window_id": chromeWindowId,
                "window_closed": st == "WINDOW_CLOSED" || st == "ALREADY_CLOSED",
                "reason": st.lowercased(),
                "closed_tab_ids": [] as [Int],
                "kept_user_tab_count": 0
            ]
        }

        // Safe provenance mode: inspect all tabs in chromeWindowId; close ONLY owned tabs so user-added sibling tabs survive!
        let listRes = try runAppleScript(ChromeBridge.listWindowTabsScript(), args: [String(chromeWindowId)], timeoutSec: 4.0)
        if listRes.exitCode != 0 {
            throw mapAppleScriptError(listRes.stderr)
        }
        let rawList = listRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if rawList == "ALREADY_CLOSED" {
            return [
                "ok": true,
                "action": "close_window",
                "chrome_window_id": chromeWindowId,
                "window_closed": true,
                "reason": "already_closed",
                "closed_tab_ids": [] as [Int],
                "kept_user_tab_count": 0
            ]
        }
        let windowTabIds = rawList.split(separator: ",").compactMap { ChromeBridge.parseAppleScriptInt(String($0)) }
        let ownedInWindow = windowTabIds.filter { ownedTabIds.contains($0) }
        let unownedCount = windowTabIds.count - ownedInWindow.count
        if ownedInWindow.isEmpty && unownedCount > 0 {
            throw CUError(.outOfScope, "Chrome window \(chromeWindowId) contains only unowned user tabs. Pass allow_unowned: true to close it.")
        }

        let batchPairs = ownedInWindow.map { ($0, force ? "" : (expectedHostByTabId[$0] ?? "")) }
        let batch = try closeOwnedTabsBatch(batchPairs, checkUserViewing: !force, timeoutSec: 3.0)
        let closedIds = batch.filter { $0.status == "CLOSED" || $0.status == "ALREADY_CLOSED" }.map(\.tabId)
        let viewingTabs = batch.filter { $0.status == "SKIPPED_USER_VIEWING" }
        let navigatedTabs = batch.filter { $0.status == "SKIPPED_USER_NAVIGATED" }
        let blockedTabs = batch.filter { $0.status == "CLOSE_BLOCKED" }
        let anyNotClosed = !viewingTabs.isEmpty || !navigatedTabs.isEmpty || !blockedTabs.isEmpty
        var skippedDetails: [[String: Any]] = []
        for t in viewingTabs {
            skippedDetails.append(["tab_id": t.tabId, "url": t.url, "reason": "user_viewing"])
        }
        for t in navigatedTabs {
            skippedDetails.append(["tab_id": t.tabId, "url": t.url, "reason": "user_navigated"])
        }
        for t in blockedTabs {
            skippedDetails.append(["tab_id": t.tabId, "url": t.url, "reason": "close_blocked"])
        }
        let windowClosed = (unownedCount == 0 && !anyNotClosed)
        let reason: String = {
            if !viewingTabs.isEmpty { return "user_viewing" }
            if !navigatedTabs.isEmpty { return "user_navigated" }
            if !blockedTabs.isEmpty { return "close_blocked" }
            if unownedCount > 0 { return "window_kept_user_tabs" }
            return "window_closed"
        }()
        return [
            "ok": !anyNotClosed,
            "action": "close_window",
            "chrome_window_id": chromeWindowId,
            "window_closed": windowClosed,
            "reason": reason,
            "closed_tab_ids": closedIds,
            "skipped_tabs": skippedDetails,
            "kept_user_tab_count": unownedCount
        ]
    }

    /// Declarative postcondition specification for `cu_chrome` (`navigate`, `eval`, `upload_file`).
    public struct ChromeExpectSpec: Sendable {
        public let urlContains: String?
        public let titleContains: String?
        public let selectorExists: String?
        public let selectorAbsent: String?
        public let selectorCountSelector: String?
        public let selectorCountExact: Int?
        public let selectorCountMin: Int?
        public let selectorCountMax: Int?
        public let textContains: String?
        public let textAbsent: String?
        public let timeoutMs: Int

        public init(
            urlContains: String? = nil,
            titleContains: String? = nil,
            selectorExists: String? = nil,
            selectorAbsent: String? = nil,
            selectorCountSelector: String? = nil,
            selectorCountExact: Int? = nil,
            selectorCountMin: Int? = nil,
            selectorCountMax: Int? = nil,
            textContains: String? = nil,
            textAbsent: String? = nil,
            timeoutMs: Int = 0
        ) {
            self.urlContains = urlContains
            self.titleContains = titleContains
            self.selectorExists = selectorExists
            self.selectorAbsent = selectorAbsent
            self.selectorCountSelector = selectorCountSelector
            self.selectorCountExact = selectorCountExact
            self.selectorCountMin = selectorCountMin
            self.selectorCountMax = selectorCountMax
            self.textContains = textContains
            self.textAbsent = textAbsent
            self.timeoutMs = max(0, min(15_000, timeoutMs))
        }

        public static func parse(_ raw: Any?) throws -> ChromeExpectSpec? {
            guard let raw else { return nil }
            guard let dict = raw as? [String: Any] else {
                throw CUError(.invalidParams, "cu_chrome 'expect' must be an object.")
            }
            func nonEmptyStr(_ key: String) -> String? {
                guard let s = dict[key] as? String else { return nil }
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            func optInt(_ key: String) throws -> Int? {
                guard let v = dict[key] else { return nil }
                if v is NSNull { return nil }
                if let n = v as? NSNumber {
                    if CFGetTypeID(n) == CFBooleanGetTypeID() {
                        throw CUError(.invalidParams, "expect.\(key) must be an integer.")
                    }
                    let d = n.doubleValue
                    guard d.isFinite && floor(d) == d else {
                        throw CUError(.invalidParams, "expect.\(key) must be an integer.")
                    }
                    return n.intValue
                }
                throw CUError(.invalidParams, "expect.\(key) must be an integer.")
            }

            let urlContains = nonEmptyStr("url_contains")
            let titleContains = nonEmptyStr("title_contains")
            let selectorExists = nonEmptyStr("selector_exists")
            let selectorAbsent = nonEmptyStr("selector_absent")
            let textContains = nonEmptyStr("text_contains")
            let textAbsent = nonEmptyStr("text_absent")
            var countSel: String?
            var countExact: Int?
            var countMin: Int?
            var countMax: Int?
            if let scRaw = dict["selector_count"] {
                guard let sc = scRaw as? [String: Any] else {
                    throw CUError(.invalidParams, "expect.selector_count must be an object {selector, exact?, min?, max?}.")
                }
                if let s = sc["selector"] as? String {
                    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { countSel = t }
                }
                if countSel == nil {
                    throw CUError(.invalidParams, "expect.selector_count requires a non-empty 'selector'.")
                }
                if let n = sc["exact"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { countExact = n.intValue }
                if let n = sc["min"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { countMin = n.intValue }
                if let n = sc["max"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { countMax = n.intValue }
                if countExact == nil && countMin == nil && countMax == nil {
                    throw CUError(.invalidParams, "expect.selector_count requires at least one of 'exact', 'min', or 'max'.")
                }
            }
            let timeoutMs = try optInt("timeout_ms") ?? 0
            let hasAny = (urlContains != nil || titleContains != nil || selectorExists != nil ||
                          selectorAbsent != nil || countSel != nil || textContains != nil || textAbsent != nil)
            guard hasAny else {
                throw CUError(.invalidParams, "cu_chrome 'expect' must specify at least one predicate (url_contains, title_contains, selector_exists, selector_absent, selector_count, text_contains, text_absent).")
            }
            return ChromeExpectSpec(
                urlContains: urlContains,
                titleContains: titleContains,
                selectorExists: selectorExists,
                selectorAbsent: selectorAbsent,
                selectorCountSelector: countSel,
                selectorCountExact: countExact,
                selectorCountMin: countMin,
                selectorCountMax: countMax,
                textContains: textContains,
                textAbsent: textAbsent,
                timeoutMs: timeoutMs
            )
        }
    }

    /// Deterministic in-page FNV-1a 64-bit structural DOM fingerprint (two 32-bit halves -> 16-char hex).
    /// Walks document + open Shadow DOM + same-origin iframes and NEVER hashes secret/password values.
    public static let domHashHelperJS: String = """
    const __agyDomHash = () => {
      let h1 = 0x811c9dc5 >>> 0;
      let h2 = 0x811c9dc5 ^ 0x9e3779b9;
      const mix = (str) => {
        const s = String(str || '');
        for (let i = 0; i < s.length; i++) {
          const c = s.charCodeAt(i);
          h1 = Math.imul(h1 ^ c, 0x01000193) >>> 0;
          h2 = Math.imul(h2 ^ (c + i), 0x01000193) >>> 0;
        }
        h1 = Math.imul(h1 ^ 0x7c, 0x01000193) >>> 0;
        h2 = Math.imul(h2 ^ 0x7c, 0x01000193) >>> 0;
      };
      const secretRe = /pass(word|code|phrase)?|secret|token|otp|2fa|mfa|cvv|cvc|ssn|pin|auth[-_]?code|cc[-_ ]?(number|csc|cvv|cvc|exp|name)|card[-_ ]?(number|num)|iban|routing|account[-_ ]?num|credit[-_ ]?card|security[-_ ]?code/i;
      const sel = 'a, button, input, textarea, select, [role="button"], [role="link"], [role="textbox"], [contenteditable="true"]';
      mix((typeof location !== 'undefined' && location.href) || '');
      mix((typeof document !== 'undefined' && document.title) || '');
      const nodes = [];
      const walk = (root) => {
        if (!root || nodes.length >= 300) return;
        if (root.nodeType === 1 && root.matches && root.matches(sel)) nodes.push(root);
        if (root.shadowRoot) walk(root.shadowRoot);
        if (root.tagName === 'IFRAME') {
          try { if (root.contentDocument && root.contentDocument.body) walk(root.contentDocument.body); } catch (_) {}
        }
        const kids = root.children || [];
        for (let i = 0; i < kids.length && nodes.length < 300; i++) walk(kids[i]);
      };
      if (typeof document !== 'undefined') walk(document.body || document.documentElement);
      for (let i = 0; i < nodes.length; i++) {
        const el = nodes[i];
        const tag = (el.tagName || '').toLowerCase();
        const type = (el.getAttribute && el.getAttribute('type') || '').toLowerCase();
        const role = (el.getAttribute && el.getAttribute('role') || '').toLowerCase();
        const id = el.id || '';
        const name = (el.getAttribute && el.getAttribute('name') || '');
        const aria = (el.getAttribute && el.getAttribute('aria-label') || '');
        const meta = type + ' ' + name + ' ' + id + ' ' + aria;
        const isSecret = (tag === 'input' && type === 'password') || secretRe.test(meta);
        const label = isSecret ? (aria || name || id) : ((aria || el.innerText || el.textContent || name || id || '').replace(/\\s+/g, ' ').trim().slice(0, 80));
        mix(tag + ':' + role + ':' + id + ':' + name + ':' + (el.disabled ? '1' : '0') + ':' + label);
      }
      return (h1 >>> 0).toString(16).padStart(8, '0') + (h2 >>> 0).toString(16).padStart(8, '0');
    };
    """

    /// Swift-side deterministic structural DOM fingerprint helper for unit tests and offline checks.
    public static func computeDOMHash(url: String, title: String, elements: [[String: Any]]) -> String {
        var lines: [String] = [url, title]
        lines.reserveCapacity(elements.count + 2)
        for el in elements.prefix(300) {
            let tag = (el["tag"] as? String ?? "").lowercased()
            let role = (el["role"] as? String ?? "").lowercased()
            let id = el["id"] as? String ?? ""
            let name = el["name"] as? String ?? ""
            let disabled = ((el["disabled"] as? Bool) ?? false) ? "1" : "0"
            let label = (el["redacted"] as? Bool == true) ? "" : (el["label"] as? String ?? "")
            lines.append("\(tag):\(role):\(id):\(name):\(disabled):\(label)")
        }
        let data = Data(lines.joined(separator: "\n").utf8)
        let digest = SHA256.hash(data: data)
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public func domSnapshot(
        maxElements: Int = 120,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        let clampedMax = min(max(10, maxElements), 300)
        let js = """
        (() => {
          const href = (location.href || '').toLowerCase();
          if (!href.startsWith('http://') && !href.startsWith('https://')) {
            return JSON.stringify({ error: 'BLOCKED_SCHEME', url: location.href || '' });
          }
          \(ChromeBridge.domHashHelperJS)
          const maxEl = \(clampedMax);
          const secretRe = /pass(word|code|phrase)?|secret|token|otp|2fa|mfa|cvv|cvc|ssn|pin|auth[-_]?code|cc[-_ ]?(number|csc|cvv|cvc|exp|name)|card[-_ ]?(number|num)|iban|routing|account[-_ ]?num|credit[-_ ]?card|security[-_ ]?code/i;
          const sel = 'a, button, input, textarea, select, [role="button"], [role="link"], [role="textbox"], [contenteditable="true"]';
          let shadowRootsVisited = 0;
          function collectMatching(root, maxScan) {
            const out = [];
            const walk = (n) => {
              if (!n || out.length >= maxScan) return;
              if (n.nodeType === 1 && n.matches && n.matches(sel)) out.push(n);
              if (n.shadowRoot) { shadowRootsVisited++; walk(n.shadowRoot); }
              if (n.tagName === 'IFRAME') {
                try { if (n.contentDocument && n.contentDocument.body) walk(n.contentDocument.body); } catch (_) {}
              }
              const kids = n.children || [];
              for (let i = 0; i < kids.length && out.length < maxScan; i++) walk(kids[i]);
            };
            walk(root);
            return out;
          }
          const nodes = collectMatching(document.body || document.documentElement, 2500);
          const items = [];
          let redactedCount = 0;
          for (let i = 0; i < nodes.length && items.length < maxEl; i++) {
            const el = nodes[i];
            const tag = el.tagName.toLowerCase();
            const type = (el.getAttribute('type') || '').toLowerCase();
            const rect = el.getBoundingClientRect();
            const isHiddenFile = (tag === 'input' && type === 'file');
            if (!isHiddenFile && (rect.width < 2 || rect.height < 2)) continue;
            const style = window.getComputedStyle(el);
            if (!isHiddenFile && (style.visibility === 'hidden' || style.display === 'none' || style.opacity === '0')) continue;
            const role = el.getAttribute('role') || '';
            const aria = el.getAttribute('aria-label') || '';
            const name = el.getAttribute('name') || '';
            const id = el.id || '';
            let assocLabel = '';
            if (id) {
              const doc = el.ownerDocument || document;
              const lbl = doc.querySelector ? doc.querySelector('label[for="' + id.replace(/"/g, '\\\\"') + '"]') : null;
              if (lbl) assocLabel = (lbl.innerText || lbl.textContent || '').trim();
            }
            const placeholder = el.getAttribute('placeholder') || '';
            const autocomplete = (el.getAttribute('autocomplete') || '').toLowerCase();
            const meta = [type, name, id, aria, assocLabel, placeholder, autocomplete].join(' ');
            const isSecret = (tag === 'input' && type === 'password')
              || autocomplete === 'one-time-code'
              || autocomplete.includes('password')
              || autocomplete.startsWith('cc-')
              || secretRe.test(meta);
            let value = '';
            if (isSecret) {
              value = '<REDACTED>';
              redactedCount++;
            } else if ('value' in el && el.value !== undefined && el.value !== null) {
              value = String(el.value).slice(0, 120);
            }
            const rawLabel = isSecret
              ? (aria || assocLabel || placeholder || name || id || '')
              : (aria || assocLabel || el.innerText || el.textContent || placeholder || name || id || '');
            const label = rawLabel.replace(/\\s+/g, ' ').trim().slice(0, 120);
            items.push({
              index: items.length,
              tag,
              type: type || undefined,
              role: role || undefined,
              label,
              value: value || undefined,
              redacted: isSecret || undefined,
              href: tag === 'a' ? (el.getAttribute('href') || '').slice(0, 180) : undefined,
              rect: [Math.round(rect.left), Math.round(rect.top), Math.round(rect.width), Math.round(rect.height)],
              disabled: !!el.disabled
            });
          }
          return JSON.stringify({
            title: document.title || '',
            url: location.href || '',
            dom_hash: __agyDomHash(),
            viewport: [window.innerWidth, window.innerHeight],
            element_count: items.length,
            redacted_count: redactedCount,
            shadow_roots_visited: shadowRootsVisited,
            elements: items
          });
        })()
        """

        let execResult = try executeAtomicJS(js, windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId, expectedUrlContains: expectedUrlContains)
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            var fallback: [String: Any] = [
                "ok": true,
                "action": "dom_snapshot",
                "title": execResult.title,
                "url": execResult.url,
                "raw": execResult.payload
            ]
            if let tid = execResult.tabId { fallback["tab_id"] = tid }
            if let wid = execResult.chromeWindowId { fallback["chrome_window_id"] = wid }
            return fallback
        }
        if (parsed["error"] as? String) == "BLOCKED_SCHEME" {
            throw CUError(.deniedApp, "Blocked restricted URL scheme inside Chrome DOM snapshot.")
        }
        parsed["ok"] = true
        parsed["action"] = "dom_snapshot"
        if let tid = execResult.tabId { parsed["tab_id"] = tid }
        if let wid = execResult.chromeWindowId { parsed["chrome_window_id"] = wid }
        if let elems = parsed["elements"] as? [[String: Any]] {
            let tabKey = execResult.tabId.map { "tab:\($0)" } ?? "url:\(execResult.url)"
            let annotated = annotateNewElements(tabKey: tabKey, url: execResult.url, elements: elems)
            parsed["elements"] = annotated.elements
            parsed["new_element_count"] = annotated.newCount
        }
        return parsed
    }

    public static func extractPageScript() -> String {
        """
        (() => {
          const href = (location.href || '').toLowerCase();
          if (!href.startsWith('http://') && !href.startsWith('https://')) {
            return JSON.stringify({ error: 'BLOCKED_SCHEME' });
          }
          const root = document.querySelector('article') || document.querySelector('main') || document.body;
          const h1 = (document.querySelector('h1')?.innerText || '').trim();
          function queryAllDeep(node, sel, limit) {
            const out = [];
            const walk = (n) => {
              if (!n || out.length >= limit) return;
              if (n.nodeType === 1 && n.matches && n.matches(sel)) out.push(n);
              if (n.shadowRoot) walk(n.shadowRoot);
              if (n.tagName === 'IFRAME') {
                try { if (n.contentDocument && n.contentDocument.body) walk(n.contentDocument.body); } catch (_) {}
              }
              const kids = n.children || [];
              for (let i = 0; i < kids.length && out.length < limit; i++) walk(kids[i]);
            };
            walk(node);
            return out;
          }
          function collectVisibleTextFromRoot(sr) {
            if (!sr) return '';
            const ownerDoc = sr.ownerDocument || document;
            if (!ownerDoc.createTreeWalker) return '';
            const parts = [];
            const tw = ownerDoc.createTreeWalker(sr, 4);
            let cur;
            while ((cur = tw.nextNode())) {
              const p = cur.parentElement;
              const pTag = p ? p.tagName : '';
              if (pTag === 'STYLE' || pTag === 'SCRIPT' || pTag === 'NOSCRIPT' || pTag === 'TEMPLATE') continue;
              const txt = (cur.nodeValue || '').trim();
              if (txt) parts.push(txt);
            }
            return parts.join(' ').trim();
          }
          function extractDeepText(node, limit) {
            const base = ((node && node.innerText) || '').replace(/\\n{3,}/g, '\\n\\n');
            const shadowParts = [];
            const seenRoots = [];
            const walkShadow = (n) => {
              if (!n || shadowParts.join('\\n').length >= limit) return;
              if (n.shadowRoot && !seenRoots.includes(n.shadowRoot)) {
                seenRoots.push(n.shadowRoot);
                const st = collectVisibleTextFromRoot(n.shadowRoot);
                if (st) shadowParts.push(st);
                walkShadow(n.shadowRoot);
              }
              if (n.tagName === 'IFRAME') {
                try {
                  if (n.contentDocument && n.contentDocument.body) {
                    const it = (n.contentDocument.body.innerText || '').trim();
                    if (it) shadowParts.push(it);
                    walkShadow(n.contentDocument.body);
                  }
                } catch (_) {}
              }
              const kids = n.children || [];
              for (let i = 0; i < kids.length; i++) walkShadow(kids[i]);
            };
            walkShadow(node);
            const combined = shadowParts.length ? (base + '\\n' + shadowParts.join('\\n')) : base;
            return combined.replace(/\\n{3,}/g, '\\n\\n').slice(0, limit);
          }
          const headings = queryAllDeep(root, 'h1,h2,h3', 30)
            .map(h => (h.innerText || '').replace(/\\s+/g, ' ').trim())
            .filter(Boolean);
          const links = queryAllDeep(root, 'a[href]', 80)
            .map(a => ({
              text: (a.innerText || '').replace(/\\s+/g, ' ').trim().slice(0, 120),
              href: a.href
            }))
            .filter(x => x.href && (x.href.startsWith('http://') || x.href.startsWith('https://')))
            .slice(0, 40);
          const text = extractDeepText(root, 12000);
          return JSON.stringify({
            url: location.href || '',
            title: document.title || '',
            h1,
            headings,
            links,
            text
          });
        })()
        """
    }

    /// Safe built-in read-only article/page extractor returning structured title, headings, links, and text (including open Shadow DOM & same-origin iframes).
    public func extractPage(
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        let js = ChromeBridge.extractPageScript()
        let execResult = try executeAtomicJS(js, windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId, expectedUrlContains: expectedUrlContains)
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            var fallback: [String: Any] = [
                "ok": true,
                "action": "extract_page",
                "title": execResult.title,
                "url": execResult.url,
                "raw": execResult.payload
            ]
            if let tid = execResult.tabId { fallback["tab_id"] = tid }
            if let wid = execResult.chromeWindowId { fallback["chrome_window_id"] = wid }
            return fallback
        }
        if (parsed["error"] as? String) == "BLOCKED_SCHEME" {
            throw CUError(.deniedApp, "Blocked restricted URL scheme inside extract_page.")
        }
        parsed["ok"] = true
        parsed["action"] = "extract_page"
        if let tid = execResult.tabId { parsed["tab_id"] = tid }
        if let wid = execResult.chromeWindowId { parsed["chrome_window_id"] = wid }
        return parsed
    }

    public static func evalWrapperJS(_ userJS: String, expectedDomHash: String? = nil) -> String {
        let trimmed = userJS.trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = expectedDomHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let preCheck: String = expected.isEmpty ? "" : """
            const __expectedDomHash = \(ChromeBridge.jsStringLiteral(expected));
            const __actualDomHash = __agyDomHash();
            if (__actualDomHash !== __expectedDomHash) {
              return JSON.stringify({ ok: false, error: 'DOM_HASH_MISMATCH', expected_dom_hash: __expectedDomHash, actual_dom_hash: __actualDomHash });
            }
        """
        return """
        (() => {
          try {
            const href = (typeof location !== 'undefined' && location.href ? location.href : '').toLowerCase();
            if (!href.startsWith('http://') && !href.startsWith('https://')) {
              return JSON.stringify({ ok: false, error: 'BLOCKED_SCHEME' });
            }
            \(ChromeBridge.domHashHelperJS)
        \(preCheck)
            const __r = (() => { return (
        \(trimmed)
            ); })();
            if (__r && typeof __r.then === 'function') {
              return JSON.stringify({ ok: false, error: 'ASYNC_PROMISE_UNSUPPORTED' });
            }
            let __domHashAfter = '';
            try { __domHashAfter = __agyDomHash(); } catch (_) {}
            return JSON.stringify({ ok: true, dom_hash: __domHashAfter, result: __r === undefined ? null : __r });
          } catch (__e) {
            return JSON.stringify({ ok: false, error: 'JS_EXCEPTION', message: __e ? (String(__e) + (__e.stack ? '\\n' + __e.stack : '')) : 'Unknown JS error' });
          }
        })()
        """
    }

    public func evalJS(
        _ js: String,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        expectedDomHash: String? = nil
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        if case .failure(let err) = ChromeBridge.validateJavaScript(js) {
            throw err
        }

        let wrapped = ChromeBridge.evalWrapperJS(js, expectedDomHash: expectedDomHash)
        // Fast path: only use CDP shortcut when caller did not specify explicit tab/window identity
        // and needle uniquely matches a target URL outside query/fragment.
        if tabId == nil && windowIndex == nil && tabIndex == nil,
           ChromeCDPClient.isEnabled,
           let needle = expectedUrlContains?.trimmingCharacters(in: .whitespacesAndNewlines),
           !needle.isEmpty,
           cdpClient.isEndpointReachable(),
           let targets = cdpClient.listTargets(),
           case let matches = targets.filter({ Self.cdpURLMatchesNeedle(url: $0.url, needle: needle) }),
           matches.count == 1,
           case .success = ChromeBridge.validateTargetURL(matches[0].url),
           !ChromeBridge.isRestrictedOrSensitiveTab(title: matches[0].title, url: matches[0].url) {
            let cdpRes = cdpClient.evaluate(target: matches[0], expression: wrapped, timeoutSec: 5.0)
            if cdpRes.ok, let jsonStr = cdpRes.value as? String,
               let data = jsonStr.data(using: .utf8),
               var parsed = JSONCodec.parseObject(data) {
                if (parsed["error"] as? String) == "DOM_HASH_MISMATCH" {
                    let exp = parsed["expected_dom_hash"] as? String ?? ""
                    let act = parsed["actual_dom_hash"] as? String ?? ""
                    throw CUError(
                        .stateMismatch,
                        "Chrome DOM changed before eval (expected dom_hash '\(exp)', actual '\(act)'). Capture a fresh dom_snapshot before retrying.",
                        details: ["expected_dom_hash": exp, "actual_dom_hash": act]
                    )
                }
                if parsed["error"] == nil {
                    parsed["action"] = "eval"
                    parsed["backend"] = "cdp"
                    parsed["url"] = matches[0].url
                    parsed["title"] = matches[0].title
                    return parsed
                }
            }
        }
        let execResult = try executeAtomicJS(wrapped, windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId, expectedUrlContains: expectedUrlContains)
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            let preview = execResult.payload.isEmpty ? "<empty>" : String(execResult.payload.prefix(200))
            throw CUError(.actionFailed, "cu_chrome eval failed or returned non-JSON payload: \(preview)")
        }
        if let errTag = parsed["error"] as? String {
            if errTag == "BLOCKED_SCHEME" {
                throw CUError(.deniedApp, "Blocked restricted URL scheme inside cu_chrome eval.")
            }
            if errTag == "DOM_HASH_MISMATCH" {
                let exp = parsed["expected_dom_hash"] as? String ?? ""
                let act = parsed["actual_dom_hash"] as? String ?? ""
                throw CUError(
                    .stateMismatch,
                    "Chrome DOM changed before eval (expected dom_hash '\(exp)', actual '\(act)'). Capture a fresh dom_snapshot before retrying.",
                    details: ["expected_dom_hash": exp, "actual_dom_hash": act]
                )
            }
            if errTag == "ASYNC_PROMISE_UNSUPPORTED" {
                throw CUError(.invalidParams, "cu_chrome eval received an async Promise; only synchronous expressions are supported.")
            }
            if errTag == "JS_EXCEPTION" {
                let msg = parsed["message"] as? String ?? "JavaScript exception"
                throw CUError(.actionFailed, "cu_chrome eval threw JS exception: \(msg)")
            }
            throw CUError(.actionFailed, "cu_chrome eval error: \(errTag)")
        }
        parsed["action"] = "eval"
        parsed["url"] = execResult.url
        parsed["title"] = execResult.title
        if let tid = execResult.tabId { parsed["tab_id"] = tid }
        if let wid = execResult.chromeWindowId { parsed["chrome_window_id"] = wid }
        return parsed
    }

    public static func buildExpectVerificationJS(_ spec: ChromeExpectSpec) -> String {
        let urlNeedle = ChromeBridge.jsStringLiteral(spec.urlContains ?? "")
        let titleNeedle = ChromeBridge.jsStringLiteral(spec.titleContains ?? "")
        let selExists = ChromeBridge.jsStringLiteral(spec.selectorExists ?? "")
        let selAbsent = ChromeBridge.jsStringLiteral(spec.selectorAbsent ?? "")
        let selCountSel = ChromeBridge.jsStringLiteral(spec.selectorCountSelector ?? "")
        let selCountExact = spec.selectorCountExact.map(String.init) ?? "null"
        let selCountMin = spec.selectorCountMin.map(String.init) ?? "null"
        let selCountMax = spec.selectorCountMax.map(String.init) ?? "null"
        let textContains = ChromeBridge.jsStringLiteral(spec.textContains ?? "")
        let textAbsent = ChromeBridge.jsStringLiteral(spec.textAbsent ?? "")
        return """
        (() => {
          const href = (typeof location !== 'undefined' && location.href ? location.href : '').toLowerCase();
          if (!href.startsWith('http://') && !href.startsWith('https://')) {
            return JSON.stringify({ ok: false, error: 'BLOCKED_SCHEME' });
          }
          \(ChromeBridge.domHashHelperJS)
          const collectRoots = (root, out = []) => {
            if (!root || out.includes(root)) return out;
            out.push(root);
            const all = root.querySelectorAll ? root.querySelectorAll('*') : [];
            for (const el of all) {
              if (el.shadowRoot) collectRoots(el.shadowRoot, out);
              if (el.tagName === 'IFRAME') {
                try { if (el.contentDocument) collectRoots(el.contentDocument, out); } catch (_) {}
              }
            }
            return out;
          };
          const queryAllDeep = (sel) => {
            if (!sel) return [];
            const roots = collectRoots(document, []);
            const res = [];
            for (const r of roots) {
              if (r.querySelectorAll) {
                for (const el of r.querySelectorAll(sel)) res.push(el);
              }
            }
            return res;
          };
          const urlCur = String((typeof location !== 'undefined' && location.href) || '');
          const titleCur = String((typeof document !== 'undefined' && document.title) || '');
          const bodyText = String((document.body && document.body.innerText) || '');
          const failed = [];
          const evidence = { url: urlCur, title: titleCur, dom_hash: __agyDomHash() };

          try {
            const urlNeedle = \(urlNeedle);
            if (urlNeedle && !urlCur.toLowerCase().includes(urlNeedle.toLowerCase())) {
              failed.push('url_contains');
            }
            const titleNeedle = \(titleNeedle);
            if (titleNeedle && !titleCur.toLowerCase().includes(titleNeedle.toLowerCase())) {
              failed.push('title_contains');
            }
            const selExists = \(selExists);
            if (selExists) {
              const existsCount = queryAllDeep(selExists).length;
              evidence.selector_exists = existsCount > 0;
              if (existsCount === 0) failed.push('selector_exists');
            }
            const selAbsent = \(selAbsent);
            if (selAbsent) {
              const absentCount = queryAllDeep(selAbsent).length;
              evidence.selector_absent = absentCount === 0;
              if (absentCount > 0) failed.push('selector_absent');
            }
            const selCountSel = \(selCountSel);
            if (selCountSel) {
              const cnt = queryAllDeep(selCountSel).length;
              evidence.selector_count = cnt;
              const exact = \(selCountExact);
              const minV = \(selCountMin);
              const maxV = \(selCountMax);
              if (exact !== null && cnt !== exact) failed.push('selector_count.exact');
              if (minV !== null && cnt < minV) failed.push('selector_count.min');
              if (maxV !== null && cnt > maxV) failed.push('selector_count.max');
            }
            const textContains = \(textContains);
            if (textContains) {
              const matched = bodyText.toLowerCase().includes(textContains.toLowerCase());
              evidence.text_matched = matched;
              if (!matched) failed.push('text_contains');
            }
            const textAbsent = \(textAbsent);
            if (textAbsent) {
              const found = bodyText.toLowerCase().includes(textAbsent.toLowerCase());
              evidence.text_absent = !found;
              if (found) failed.push('text_absent');
            }
            return JSON.stringify({ ok: failed.length === 0, failed_checks: failed, evidence });
          } catch (__e) {
            return JSON.stringify({ ok: false, error: 'INVALID_SELECTOR', message: __e ? String(__e) : 'SyntaxError' });
          }
        })()
        """
    }

    public func verifyExpect(
        _ spec: ChromeExpectSpec,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil
    ) throws -> [String: Any] {
        let js = ChromeBridge.buildExpectVerificationJS(spec)
        let deadline = Date().addingTimeInterval(Double(spec.timeoutMs) / 1000.0)
        var lastFailed: [String] = []
        var lastEvidence: [String: Any] = [:]

        repeat {
            let execResult = try executeAtomicJS(
                js,
                windowIndex: windowIndex,
                tabIndex: tabIndex,
                tabId: tabId,
                expectedUrlContains: expectedUrlContains
            )
            guard let data = execResult.payload.data(using: .utf8),
                  let parsed = JSONCodec.parseObject(data) else {
                throw CUError(.actionFailed, "Unexpected expect verification payload from Chrome.")
            }
            if (parsed["error"] as? String) == "BLOCKED_SCHEME" {
                throw CUError(.deniedApp, "Blocked restricted URL scheme during expect verification.")
            }
            if (parsed["error"] as? String) == "INVALID_SELECTOR" {
                let msg = parsed["message"] as? String ?? "SyntaxError"
                throw CUError(.invalidParams, "Invalid CSS selector in expect: \(msg)")
            }
            lastEvidence = (parsed["evidence"] as? [String: Any]) ?? [:]
            if (parsed["ok"] as? Bool) == true {
                return lastEvidence
            }
            lastFailed = (parsed["failed_checks"] as? [String]) ?? ["unknown"]
            if Date() >= deadline {
                break
            }
            Thread.sleep(forTimeInterval: 0.15)
        } while true

        throw CUError(
            .predicateFailed,
            "Chrome expect postcondition failed: \(lastFailed.joined(separator: ", ")).",
            details: ["failed_checks": lastFailed, "evidence": lastEvidence]
        )
    }

    public static let maxUploadBytes = 25 * 1024 * 1024

    public static func inferMimeType(forPath path: String) -> String {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "pdf": return "application/pdf"
        case "txt": return "text/plain"
        case "md": return "text/markdown"
        case "csv": return "text/csv"
        case "json": return "application/json"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }

    private static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
              let str = String(data: data, encoding: .utf8),
              str.count >= 2 else {
            return "\"\""
        }
        return String(str.dropFirst().dropLast())
    }

    /// Reads the JS payload from a local UTF-8 file so multi-megabyte `upload_file` payloads
    /// execute in one single background Apple Event without hitting macOS `ARG_MAX` limits.
    public static func atomicJSFileScript() -> String {
        let badList = chromeSensitiveAppleScriptList()
        return """
        on run argv
            set jsPath to item 1 of argv
            set wIdx to (item 2 of argv) as integer
            set tIdx to (item 3 of argv) as integer
            set tIdStr to item 4 of argv
            set expNeedle to item 5 of argv
            set jsCode to read (POSIX file jsPath) as «class utf8»
            tell application "Google Chrome"
                if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                set targetWin to front window
                set t to active tab of targetWin
                if tIdStr is not "" and tIdStr is not "0" then
                    set foundTab to false
                    repeat with w in windows
                        repeat with tItem in tabs of w
                            if ((id of tItem) as text) = tIdStr then
                                set targetWin to w
                                set t to tItem
                                set foundTab to true
                                exit repeat
                            end if
                        end repeat
                        if foundTab then exit repeat
                    end repeat
                    if not foundTab then error "NO_CHROME_TAB"
                else
                    if wIdx > 0 then
                        if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                        set targetWin to window wIdx
                    end if
                    set t to active tab of targetWin
                    if tIdx > 0 then
                        if tIdx > (count of tabs of targetWin) then error "NO_CHROME_TAB"
                        set t to tab tIdx of targetWin
                    end if
                end if
                set matchedWinId to (id of targetWin) as text
                set matchedTabId to (id of t) as text
                set u to URL of t
                set rawTtl to title of t
                set us to character id 31
                set AppleScript's text item delimiters to us
                set ttlParts to text items of rawTtl
                set AppleScript's text item delimiters to " "
                set ttl to ttlParts as text
                set AppleScript's text item delimiters to ""
                if expNeedle is not "" then
                    ignoring case
                        if u does not contain expNeedle then
                            return "EXPECTED_URL_MISMATCH" & us & u & us & expNeedle & us & ttl
                        end if
                    end ignoring
                end if
                ignoring case
                    set isHttp to (u starts with "http://") or (u starts with "https://")
                    if not isHttp then
                        return "PRECHECK_BLOCKED" & us & u & us & "NON_HTTP_SCHEME" & us & ttl
                    end if
                    repeat with badPat in \(badList)
                        if (u contains badPat) or (ttl contains badPat) then
                            return "PRECHECK_SENSITIVE" & us & u & us & badPat & us & ttl
                        end if
                    end repeat
                end ignoring
                set reFound to false
                repeat with w in windows
                    repeat with tItem in tabs of w
                        if ((id of tItem) as text) = matchedTabId then
                            set t to tItem
                            set reFound to true
                            exit repeat
                        end if
                    end repeat
                    if reFound then exit repeat
                end repeat
                if not reFound then error "Chrome tab vanished before JS execution."
                set jsOut to execute t javascript jsCode
                if jsOut is missing value then set jsOut to ""
                return "OK" & us & matchedWinId & us & matchedTabId & us & u & us & ttl & us & jsOut
            end tell
        end run
        """
    }

    private func executeAtomicJSFromFile(
        _ js: String,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        timeoutSec: Double = 15.0
    ) throws -> (title: String, url: String, payload: String, chromeWindowId: Int?, tabId: Int?) {
        let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("agy-cu-upload-\(UUID().uuidString).js")
        guard let jsData = js.data(using: .utf8),
              FileManager.default.createFile(atPath: tmpURL.path, contents: jsData, attributes: [.posixPermissions: 0o600]) else {
            throw CUError(.actionFailed, "Failed to create temporary JS file for Chrome upload.")
        }
        defer {
            try? FileManager.default.removeItem(at: tmpURL)
        }

        let wIdx = max(0, windowIndex ?? 0)
        let tIdx = max(0, tabIndex ?? 0)
        let tId = max(0, tabId ?? 0)
        let expNeedle = expectedUrlContains?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let res = try runAppleScript(
            ChromeBridge.atomicJSFileScript(),
            args: [tmpURL.path, String(wIdx), String(tIdx), String(tId), expNeedle],
            timeoutSec: timeoutSec
        )
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let rawOut = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        let usChar = Character(UnicodeScalar(31))
        let isOK = rawOut.hasPrefix("OK\(usChar)")
        let parts = rawOut
            .split(separator: usChar, maxSplits: isOK ? 5 : 3, omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= (isOK ? 6 : 4) else {
            throw CUError(.actionFailed, "Unexpected response format from Chrome Apple Event.")
        }
        let status = parts[0]
        let chromeWinId = isOK ? ChromeBridge.parseAppleScriptInt(parts[1]) : nil
        let resolvedTabId = isOK ? ChromeBridge.parseAppleScriptInt(parts[2]) : nil
        let url = isOK ? parts[3] : parts[1]
        let title = isOK ? parts[4] : parts[3]
        let payload = isOK ? parts[5] : parts[2]

        if status == "EXPECTED_URL_MISMATCH" {
            throw CUError(.outOfScope, "Resolved Chrome tab URL '\(url)' did not match expected_url_contains '\(payload)'.")
        }
        if status == "PRECHECK_BLOCKED" {
            throw CUError(.deniedApp, "Blocked restricted Chrome tab scheme before file upload.")
        }
        if status == "PRECHECK_SENSITIVE" {
            throw CUError(.needsHuman, "Target Chrome tab '\(title)' looks sensitive (\(payload)); paused for human review.")
        }
        try enforceTabSafety(title: title, url: url)
        return (title, url, payload, chromeWinId, resolvedTabId)
    }

    /// Populate a local `<input type="file">` (or drag-and-drop dropzone via `dropSelector`) inside a Chrome tab
    /// (including open Shadow DOM & same-origin iframes) directly via `DataTransfer` + `File` without opening `NSOpenPanel` or stealing window focus.
    public func uploadFile(
        path rawPath: String,
        selector: String? = nil,
        triggerSelector: String? = nil,
        dropSelector: String? = nil,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil,
        expectedDomHash: String? = nil
    ) throws -> [String: Any] {
        try ChromeBridge.validatePositiveIndices(windowIndex: windowIndex, tabIndex: tabIndex, tabId: tabId)
        let trimmedPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else {
            throw CUError(.invalidParams, "cu_chrome(action:'upload_file') requires non-empty path.")
        }

        let expandedURL = URL(fileURLWithPath: (trimmedPath as NSString).expandingTildeInPath).standardizedFileURL
        let resolvedURL = expandedURL.resolvingSymlinksInPath()
        if let sensitive = SecurityPolicy.isSensitiveFilePath(expandedURL.path) ?? SecurityPolicy.isSensitiveFilePath(resolvedURL.path) {
            throw CUError(.needsHuman, sensitive, details: ["path": expandedURL.path])
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir), !isDir.boolValue else {
            throw CUError(.invalidParams, "Upload file does not exist (or is a directory) at '\(expandedURL.path)'.")
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: resolvedURL.path)
        let fileType = attrs[.type] as? FileAttributeType
        guard fileType == .typeRegular else {
            throw CUError(.invalidParams, "Upload path '\(expandedURL.path)' is not a regular file (refusing special/device/FIFO node).")
        }
        let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard fileSize <= ChromeBridge.maxUploadBytes else {
            throw CUError(.invalidParams, "File '\(expandedURL.lastPathComponent)' (\(fileSize) bytes) exceeds max upload size of \(ChromeBridge.maxUploadBytes) bytes.")
        }

        let fileData = try Data(contentsOf: resolvedURL)
        let b64 = fileData.base64EncodedString()
        let fileName = expandedURL.lastPathComponent
        let mimeType = ChromeBridge.inferMimeType(forPath: expandedURL.path)
        let fileExt = expandedURL.pathExtension.lowercased()
        let trimmedSelector = selector?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedTrigger = triggerSelector?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedDrop = dropSelector?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let expectedDomHashTrimmed = expectedDomHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        // Fast CDP path for <input type="file"> (handles closed Shadow DOM without DataTransfer JS).
        // Only engage when no explicit tab/window identity is requested, no expectedDomHash guard is set,
        // and URL matches outside query/fragment.
        if tabId == nil && windowIndex == nil && tabIndex == nil && expectedDomHashTrimmed.isEmpty,
           !trimmedSelector.isEmpty && trimmedTrigger.isEmpty && trimmedDrop.isEmpty,
           ChromeCDPClient.isEnabled,
           let needle = expectedUrlContains?.trimmingCharacters(in: .whitespacesAndNewlines),
           !needle.isEmpty,
           cdpClient.isEndpointReachable(),
           let targets = cdpClient.listTargets(),
           case let matches = targets.filter({ Self.cdpURLMatchesNeedle(url: $0.url, needle: needle) }),
           matches.count == 1,
           case .success = ChromeBridge.validateTargetURL(matches[0].url),
           !ChromeBridge.isRestrictedOrSensitiveTab(title: matches[0].title, url: matches[0].url) {
            let cdpUpload = cdpClient.setFileInputFiles(target: matches[0], selector: trimmedSelector, filePath: resolvedURL.path)
            if cdpUpload.ok {
                return [
                    "ok": true,
                    "action": "upload_file",
                    "backend": "cdp",
                    "method": "DOM.setFileInputFiles",
                    "path": expandedURL.path,
                    "file_name": fileName,
                    "size_bytes": fileSize,
                    "url": matches[0].url,
                    "title": matches[0].title
                ]
            }
        }

        let js = """
        (() => {
          try {
            const href = (location.href || '').toLowerCase();
            if (!href.startsWith('http://') && !href.startsWith('https://')) {
              return JSON.stringify({ ok: false, error: 'BLOCKED_SCHEME' });
            }
            \(ChromeBridge.domHashHelperJS)
            const expectedDomHash = \(ChromeBridge.jsStringLiteral(expectedDomHashTrimmed));
            if (expectedDomHash) {
              const actualDomHash = __agyDomHash();
              if (actualDomHash !== expectedDomHash) {
                return JSON.stringify({ ok: false, error: 'DOM_HASH_MISMATCH', expected_dom_hash: expectedDomHash, actual_dom_hash: actualDomHash });
              }
            }
            const collectRoots = (root, out = []) => {
              if (!root || out.includes(root)) return out;
              out.push(root);
              const all = root.querySelectorAll ? root.querySelectorAll('*') : [];
              for (const el of all) {
                if (el.shadowRoot) collectRoots(el.shadowRoot, out);
                if (el.tagName === 'IFRAME') {
                  try { if (el.contentDocument) collectRoots(el.contentDocument, out); } catch (_) {}
                }
              }
              return out;
            };
            const queryAllDeep = (sel) => {
              if (!sel) return [];
              const roots = collectRoots(document, []);
              const res = [];
              for (const r of roots) {
                if (r.querySelectorAll) {
                  for (const el of r.querySelectorAll(sel)) res.push(el);
                }
              }
              return res;
            };

            const selector = \(ChromeBridge.jsStringLiteral(trimmedSelector));
            const triggerSelector = \(ChromeBridge.jsStringLiteral(trimmedTrigger));
            const dropSelector = \(ChromeBridge.jsStringLiteral(trimmedDrop));
            const fileName = \(ChromeBridge.jsStringLiteral(fileName));
            const mimeType = \(ChromeBridge.jsStringLiteral(mimeType));
            const fileExt = \(ChromeBridge.jsStringLiteral(fileExt));
            const b64 = \(ChromeBridge.jsStringLiteral(b64));

            const bin = atob(b64);
            const bytes = new Uint8Array(bin.length);
            for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
            const file = new File([bytes], fileName, { type: mimeType, lastModified: Date.now() });
            const dt = new DataTransfer();
            dt.items.add(file);

            if (dropSelector) {
              const dropTarget = queryAllDeep(dropSelector)[0] || null;
              if (!dropTarget) {
                return JSON.stringify({ ok: false, error: 'NO_DROP_TARGET', count: 0 });
              }
              for (const evType of ['dragenter', 'dragover', 'drop']) {
                dropTarget.dispatchEvent(new DragEvent(evType, {
                  bubbles: true,
                  cancelable: true,
                  composed: true,
                  dataTransfer: dt
                }));
              }
              return JSON.stringify({
                ok: true,
                dom_hash: __agyDomHash(),
                file_name: fileName,
                mime_type: mimeType,
                byte_count: bytes.length,
                files_count: 1,
                input_accept: '',
                used_trigger: false,
                used_drop: true
              });
            }

            let captured = (window.__agyCapturedFileInput && window.__agyCapturedFileInput.tagName === 'INPUT' && window.__agyCapturedFileInput.type === 'file')
              ? window.__agyCapturedFileInput
              : null;
            let usedTrigger = false;

            if (triggerSelector) {
              const origClick = HTMLInputElement.prototype.click;
              HTMLInputElement.prototype.click = function() {
                if (this && this.type === 'file') {
                  captured = this;
                  window.__agyCapturedFileInput = this;
                  return;
                }
                return origClick.apply(this, arguments);
              };
              try {
                const trigEl = queryAllDeep(triggerSelector)[0];
                if (trigEl) {
                  usedTrigger = true;
                  trigEl.click();
                }
              } finally {
                HTMLInputElement.prototype.click = origClick;
              }
            }

            const allInputs = queryAllDeep('input[type="file"]');
            let target = captured;
            if (!target && selector) {
              target = queryAllDeep(selector).find(el => el.tagName === 'INPUT' && el.type === 'file') || null;
            }
            if (!target && allInputs.length > 0) {
              const mimePrefix = mimeType.includes('/') ? mimeType.split('/')[0] + '/*' : '';
              target = allInputs.find(el => {
                const acc = (el.accept || '').toLowerCase();
                if (!acc) return false;
                return acc.includes(mimeType.toLowerCase())
                  || (mimePrefix && acc.includes(mimePrefix))
                  || (fileExt && acc.includes('.' + fileExt));
              }) || allInputs[0];
            }

            if (!target) {
              return JSON.stringify({ ok: false, error: 'NO_FILE_INPUT', count: 0, used_trigger: usedTrigger });
            }

            let tempParent = null;
            if (!target.isConnected && document.body) {
              target.style.display = 'none';
              document.body.appendChild(target);
              tempParent = document.body;
            }
            try {
              const nativeFilesSetter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'files')?.set;
              if (nativeFilesSetter) {
                nativeFilesSetter.call(target, dt.files);
              } else {
                target.files = dt.files;
              }
              if (target._valueTracker && typeof target._valueTracker.setValue === 'function') {
                target._valueTracker.setValue('');
              }
              target.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
              target.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
            } finally {
              if (tempParent && target.parentNode === tempParent) {
                tempParent.removeChild(target);
              }
            }
            window.__agyCapturedFileInput = null;

            return JSON.stringify({
              ok: true,
              dom_hash: __agyDomHash(),
              file_name: fileName,
              mime_type: mimeType,
              byte_count: bytes.length,
              files_count: target.files ? target.files.length : 0,
              input_accept: target.accept || '',
              used_trigger: usedTrigger,
              used_drop: false
            });
          } catch (err) {
            return JSON.stringify({ ok: false, error: 'JS_EXCEPTION', message: String(err && err.stack ? err.stack : err) });
          }
        })()
        """

        let execResult = try executeAtomicJSFromFile(
            js,
            windowIndex: windowIndex,
            tabIndex: tabIndex,
            tabId: tabId,
            expectedUrlContains: expectedUrlContains,
            timeoutSec: 15.0
        )
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            throw CUError(.actionFailed, "Unexpected upload_file response from Chrome.")
        }
        if let errTag = parsed["error"] as? String {
            if errTag == "BLOCKED_SCHEME" {
                throw CUError(.deniedApp, "Blocked restricted URL scheme inside cu_chrome upload_file.")
            }
            if errTag == "DOM_HASH_MISMATCH" {
                let exp = parsed["expected_dom_hash"] as? String ?? ""
                let act = parsed["actual_dom_hash"] as? String ?? ""
                throw CUError(
                    .stateMismatch,
                    "Chrome DOM changed before upload_file (expected dom_hash '\(exp)', actual '\(act)'). Capture a fresh dom_snapshot before retrying.",
                    details: ["expected_dom_hash": exp, "actual_dom_hash": act]
                )
            }
            if errTag == "NO_FILE_INPUT" {
                throw CUError(.actionFailed, "No <input type=\"file\"> found in target Chrome tab (including open Shadow DOM). Open the upload UI first or pass trigger_selector.")
            }
            if errTag == "NO_DROP_TARGET" {
                throw CUError(.actionFailed, "No element matched drop_selector '\(trimmedDrop)' in target Chrome tab.")
            }
            if errTag == "JS_EXCEPTION" {
                let msg = parsed["message"] as? String ?? "JavaScript exception"
                throw CUError(.actionFailed, "Chrome upload_file threw JS exception: \(msg)")
            }
            throw CUError(.actionFailed, "Chrome upload_file failed: \(errTag)")
        }
        parsed["action"] = "upload_file"
        parsed["url"] = execResult.url
        parsed["title"] = execResult.title
        if let tid = execResult.tabId { parsed["tab_id"] = tid }
        if let wid = execResult.chromeWindowId { parsed["chrome_window_id"] = wid }
        return parsed
    }

    // MARK: - Internal Helpers

    private static func isRestrictedOrSensitiveTab(title: String, url: String) -> Bool {
        if case .failure = validateTargetURL(url) {
            return true
        }
        return SecurityPolicy.sensitiveWindowReason(title: title, url: url) != nil
    }

    private func enforceTabSafety(title: String, url: String) throws {
        if case .failure(let err) = ChromeBridge.validateTargetURL(url) {
            throw err
        }
        if let sensitive = SecurityPolicy.sensitiveWindowReason(title: title, url: url) {
            throw CUError(.needsHuman, sensitive)
        }
    }

    /// Detects any open macOS `AXSheet` (e.g. NSOpenPanel) on Chrome with short AX timeout so `cu_chrome` fails fast instead of blocking Apple Events.
    public static func detectOpenModalSheet(chromePid: pid_t) -> String? {
        guard chromePid > 0 else { return nil }
        let appEl = AXUIElementCreateApplication(chromePid)
        AXUIElementSetMessagingTimeout(appEl, 0.25)
        var winsObj: AnyObject?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsObj) == .success,
              let windows = winsObj as? [AXUIElement] else {
            return nil
        }

        func roleOf(_ el: AXUIElement) -> String? {
            var v: AnyObject?
            guard AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &v) == .success else { return nil }
            return v as? String
        }

        func titleOf(_ el: AXUIElement) -> String? {
            for attr in [kAXTitleAttribute, kAXDescriptionAttribute] {
                var v: AnyObject?
                if AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success,
                   let s = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !s.isEmpty {
                    return s
                }
            }
            return nil
        }

        for win in windows {
            AXUIElementSetMessagingTimeout(win, 0.25)
            var sheetsObj: AnyObject?
            if AXUIElementCopyAttributeValue(win, "AXSheets" as CFString, &sheetsObj) == .success,
               let sheets = sheetsObj as? [AXUIElement] {
                if let firstSheet = sheets.first {
                    return titleOf(firstSheet) ?? "open"
                }
                // Chrome explicitly returned zero open sheets; skip expensive child/grandchild walk.
                continue
            }
            var childrenObj: AnyObject?
            guard AXUIElementCopyAttributeValue(win, kAXChildrenAttribute as CFString, &childrenObj) == .success,
                  let children = childrenObj as? [AXUIElement] else {
                continue
            }
            for child in children.prefix(40) {
                if roleOf(child) == kAXSheetRole {
                    return titleOf(child) ?? "open"
                }
                var grandObj: AnyObject?
                if AXUIElementCopyAttributeValue(child, kAXChildrenAttribute as CFString, &grandObj) == .success,
                   let grandchildren = grandObj as? [AXUIElement] {
                    for g in grandchildren.prefix(40) where roleOf(g) == kAXSheetRole {
                        return titleOf(g) ?? "open"
                    }
                }
            }
        }
        return nil
    }

    public static func atomicJSScript() -> String {
        let badList = chromeSensitiveAppleScriptList()
        return """
        on run argv
            set jsCode to item 1 of argv
            set wIdx to (item 2 of argv) as integer
            set tIdx to (item 3 of argv) as integer
            set tIdStr to item 4 of argv
            set expNeedle to item 5 of argv
            tell application "Google Chrome"
                if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                set targetWin to front window
                set t to active tab of targetWin
                if tIdStr is not "" and tIdStr is not "0" then
                    set foundTab to false
                    repeat with w in windows
                        repeat with tItem in tabs of w
                            if ((id of tItem) as text) = tIdStr then
                                set targetWin to w
                                set t to tItem
                                set foundTab to true
                                exit repeat
                            end if
                        end repeat
                        if foundTab then exit repeat
                    end repeat
                    if not foundTab then error "NO_CHROME_TAB"
                else
                    if wIdx > 0 then
                        if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                        set targetWin to window wIdx
                    end if
                    set t to active tab of targetWin
                    if tIdx > 0 then
                        if tIdx > (count of tabs of targetWin) then error "NO_CHROME_TAB"
                        set t to tab tIdx of targetWin
                    end if
                end if
                set matchedWinId to (id of targetWin) as text
                set matchedTabId to (id of t) as text
                set u to URL of t
                set rawTtl to title of t
                set us to character id 31
                set AppleScript's text item delimiters to us
                set ttlParts to text items of rawTtl
                set AppleScript's text item delimiters to " "
                set ttl to ttlParts as text
                set AppleScript's text item delimiters to ""
                if expNeedle is not "" then
                    ignoring case
                        if u does not contain expNeedle then
                            return "EXPECTED_URL_MISMATCH" & us & u & us & expNeedle & us & ttl
                        end if
                    end ignoring
                end if
                ignoring case
                    set isHttp to (u starts with "http://") or (u starts with "https://")
                    if not isHttp then
                        return "PRECHECK_BLOCKED" & us & u & us & "NON_HTTP_SCHEME" & us & ttl
                    end if
                    repeat with badPat in \(badList)
                        if (u contains badPat) or (ttl contains badPat) then
                            return "PRECHECK_SENSITIVE" & us & u & us & badPat & us & ttl
                        end if
                    end repeat
                end ignoring
                set reFound to false
                repeat with w in windows
                    repeat with tItem in tabs of w
                        if ((id of tItem) as text) = matchedTabId then
                            set t to tItem
                            set reFound to true
                            exit repeat
                        end if
                    end repeat
                    if reFound then exit repeat
                end repeat
                if not reFound then error "Chrome tab vanished before JS execution."
                set jsOut to execute t javascript jsCode
                if jsOut is missing value then set jsOut to ""
                return "OK" & us & matchedWinId & us & matchedTabId & us & u & us & ttl & us & jsOut
            end tell
        end run
        """
    }

    /// Atomically checks target tab scheme & safety INSIDE the same Apple Event that executes JS,
    /// closing any two-process TOCTOU window between inspect and execute.
    private func executeAtomicJS(
        _ js: String,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        expectedUrlContains: String? = nil
    ) throws -> (title: String, url: String, payload: String, chromeWindowId: Int?, tabId: Int?) {
        let wIdx = max(0, windowIndex ?? 0)
        let tIdx = max(0, tabIndex ?? 0)
        let tId = max(0, tabId ?? 0)
        let expNeedle = expectedUrlContains?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let res = try runAppleScript(
            ChromeBridge.atomicJSScript(),
            args: [js, String(wIdx), String(tIdx), String(tId), expNeedle],
            timeoutSec: 6.0
        )
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let rawOut = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        let usChar = Character(UnicodeScalar(31))
        let isOK = rawOut.hasPrefix("OK\(usChar)")
        let parts = rawOut
            .split(separator: usChar, maxSplits: isOK ? 5 : 3, omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= (isOK ? 6 : 4) else {
            throw CUError(.actionFailed, "Unexpected response format from Chrome Apple Event.")
        }
        let status = parts[0]
        let chromeWinId = isOK ? ChromeBridge.parseAppleScriptInt(parts[1]) : nil
        let resolvedTabId = isOK ? ChromeBridge.parseAppleScriptInt(parts[2]) : nil
        let url = isOK ? parts[3] : parts[1]
        let title = isOK ? parts[4] : parts[3]
        let payload = isOK ? parts[5] : parts[2]

        if status == "EXPECTED_URL_MISMATCH" {
            throw CUError(.outOfScope, "Resolved Chrome tab URL '\(url)' did not match expected_url_contains '\(payload)'.")
        }
        if status == "PRECHECK_BLOCKED" {
            throw CUError(.deniedApp, "Blocked restricted Chrome tab scheme before JS execution.")
        }
        if status == "PRECHECK_SENSITIVE" {
            throw CUError(.needsHuman, "Target Chrome tab '\(title)' looks sensitive (\(payload)); paused for human review.")
        }
        try enforceTabSafety(title: title, url: url)
        return (title, url, payload, chromeWinId, resolvedTabId)
    }

    private func mapAppleScriptError(_ stderr: String) -> CUError {
        let lower = stderr.lowercased()
        if lower.contains("expected_url_mismatch") {
            return CUError(.outOfScope, "Resolved Chrome tab URL did not match expected_url_contains.")
        }
        if lower.contains("turned off") || lower.contains("allow javascript from apple events") {
            return CUError(
                .needsPermission,
                "Chrome 'Allow JavaScript from Apple Events' is disabled. Enable View -> Developer -> Allow JavaScript from Apple Events in Google Chrome (setting persists across restarts)."
            )
        }
        if lower.contains("not authorized") || lower.contains("-1743") {
            return CUError(
                .needsPermission,
                "macOS Automation permission for Google Chrome is denied. Allow Terminal/Antigravity under System Settings -> Privacy & Security -> Automation -> Google Chrome."
            )
        }
        if lower.contains("no_chrome_tab") {
            return CUError(.outOfScope, "Chrome tab_index or tab_id did not match an open tab.")
        }
        if lower.contains("no_chrome_window") {
            return CUError(.outOfScope, "No open Google Chrome windows found.")
        }
        let msg = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return CUError(.actionFailed, msg.isEmpty ? "Chrome Apple Events call failed." : msg)
    }

    /// Fetch tab descriptors from a local Chrome remote debugging port (if launched with --remote-debugging-port).
    public func fetchCDPTabs(port: Int = 9222, timeoutSec: Double = 1.5) -> [[String: Any]]? {
        guard let res = cdpClient.listTargets(port: port, timeoutSec: timeoutSec) else {
            return nil
        }
        var tabs: [[String: Any]] = []
        for item in res {
            let title = item.title.replacingOccurrences(of: "\n", with: " ")
            let restricted = ChromeBridge.isRestrictedOrSensitiveTab(title: title, url: item.url)
            tabs.append([
                "cdp_id": item.id,
                "url": restricted ? "<RESTRICTED>" : item.url,
                "title": restricted ? "<REDACTED>" : title,
                "restricted": restricted
            ])
        }
        return tabs
    }

    /// Passive CDP console error ring buffer for a tab matched uniquely via loopback CDP.
    public func consoleErrors(
        urlContains: String? = nil,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        port: Int = ChromeCDPClient.defaultPort
    ) -> [String: Any] {
        guard let targets = cdpClient.listTargets(port: port) else {
            return [
                "ok": true,
                "action": "console_errors",
                "cdp_required": true,
                "errors": [] as [[String: Any]],
                "hint": "Launch Chrome with --remote-debugging-port=\(port) to enable passive CDP console/network error capture."
            ]
        }
        let target: ChromeCDPClient.TargetInfo?
        if let needle = urlContains?.trimmingCharacters(in: .whitespacesAndNewlines), !needle.isEmpty {
            let matches = targets.filter { Self.cdpURLMatchesNeedle(url: $0.url, needle: needle) || $0.title.localizedCaseInsensitiveContains(needle) }
            target = matches.count == 1 ? matches[0] : nil
        } else if targets.count == 1 && tabId == nil && windowIndex == nil && tabIndex == nil {
            target = targets[0]
        } else {
            target = nil
        }
        guard let resolved = target else {
            return [
                "ok": true,
                "action": "console_errors",
                "cdp_required": false,
                "ambiguous": true,
                "errors": [] as [[String: Any]],
                "hint": "Pass url_contains to target a specific CDP tab."
            ]
        }
        if ChromeBridge.isRestrictedOrSensitiveTab(title: resolved.title, url: resolved.url) {
            return [
                "ok": false,
                "error_code": CUErrorCode.needsHuman.rawValue,
                "message": "Target Chrome tab looks sensitive; refusing CDP console read."
            ]
        }
        let errs = cdpClient.consoleErrors(for: resolved)
        return [
            "ok": true,
            "action": "console_errors",
            "backend": "cdp",
            "url": resolved.url,
            "count": errs.count,
            "errors": errs
        ]
    }

    /// Passive CDP HTTP >= 400 / failed load ring buffer for a tab matched uniquely via loopback CDP.
    public func networkErrors(
        urlContains: String? = nil,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        tabId: Int? = nil,
        port: Int = ChromeCDPClient.defaultPort
    ) -> [String: Any] {
        guard let targets = cdpClient.listTargets(port: port) else {
            return [
                "ok": true,
                "action": "network_errors",
                "cdp_required": true,
                "errors": [] as [[String: Any]],
                "hint": "Launch Chrome with --remote-debugging-port=\(port) to enable passive CDP console/network error capture."
            ]
        }
        let target: ChromeCDPClient.TargetInfo?
        if let needle = urlContains?.trimmingCharacters(in: .whitespacesAndNewlines), !needle.isEmpty {
            let matches = targets.filter { Self.cdpURLMatchesNeedle(url: $0.url, needle: needle) || $0.title.localizedCaseInsensitiveContains(needle) }
            target = matches.count == 1 ? matches[0] : nil
        } else if targets.count == 1 && tabId == nil && windowIndex == nil && tabIndex == nil {
            target = targets[0]
        } else {
            target = nil
        }
        guard let resolved = target else {
            return [
                "ok": true,
                "action": "network_errors",
                "cdp_required": false,
                "ambiguous": true,
                "errors": [] as [[String: Any]],
                "hint": "Pass url_contains to target a specific CDP tab."
            ]
        }
        if ChromeBridge.isRestrictedOrSensitiveTab(title: resolved.title, url: resolved.url) {
            return [
                "ok": false,
                "error_code": CUErrorCode.needsHuman.rawValue,
                "message": "Target Chrome tab looks sensitive; refusing CDP network read."
            ]
        }
        let errs = cdpClient.networkErrors(for: resolved)
        return [
            "ok": true,
            "action": "network_errors",
            "backend": "cdp",
            "url": resolved.url,
            "count": errs.count,
            "errors": errs
        ]
    }

    private func activateCDPTab(id: String, port: Int = 9222, timeoutSec: Double = 1.5) -> Bool {
        guard ChromeBridge.isValidCDPTargetId(id),
              let url = URL(string: "http://127.0.0.1:\(port)/json/activate/\(id)"),
              let host = url.host,
              ChromeBridge.isStrictLoopbackConnectHost(host) else {
            return false
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSec
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        session.dataTask(with: url) { _, response, _ in
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                ok = true
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeoutSec + 0.5)
        return ok
    }

    private func runAppleScript(_ script: String, args: [String] = [], timeoutSec: Double = 5.0) throws -> (stdout: String, stderr: String, exitCode: Int32) {
        let mode = (ProcessInfo.processInfo.environment["AGY_CU_OSA_MODE"] ?? "inproc").lowercased()
        if mode != "subprocess",
           let workerResult = osaWorker.execute(script, args: args, timeoutSec: timeoutSec) {
            return (workerResult.stdout, workerResult.stderr, workerResult.exitCode)
        }
        return try runOsascriptSubprocess(script, args: args, timeoutSec: timeoutSec)
    }

    private func runOsascriptSubprocess(_ script: String, args: [String] = [], timeoutSec: Double = 5.0) throws -> (stdout: String, stderr: String, exitCode: Int32) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-"] + args

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        defer {
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
        }

        let doneSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in doneSem.signal() }

        let dataLock = NSLock()
        var stdoutData = Data()
        var stderrData = Data()
        let ioGroup = DispatchGroup()

        try proc.run()

        if let data = script.data(using: .utf8) {
            try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
        }
        try? stdinPipe.fileHandleForWriting.close()

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let chunk = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            dataLock.lock()
            stdoutData = chunk
            dataLock.unlock()
            ioGroup.leave()
        }
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let chunk = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            dataLock.lock()
            stderrData = chunk
            dataLock.unlock()
            ioGroup.leave()
        }

        if doneSem.wait(timeout: .now() + timeoutSec) == .timedOut {
            proc.terminate()
            if doneSem.wait(timeout: .now() + 0.2) == .timedOut {
                Darwin.kill(proc.processIdentifier, SIGKILL)
                _ = doneSem.wait(timeout: .now() + 0.3)
            }
            let ioDone = ioGroup.wait(timeout: .now() + 0.3) == .success
            if !ioDone {
                return ("", "osascript timed out after \(timeoutSec)s (terminated; side-effect status unknown)", -1)
            }
            dataLock.lock()
            let errText = String(data: stderrData, encoding: .utf8) ?? ""
            dataLock.unlock()
            return ("", "osascript timed out after \(timeoutSec)s (\(errText))", -1)
        }

        let ioOk = ioGroup.wait(timeout: .now() + 1.0) == .success
        dataLock.lock()
        let outStr = ioOk ? (String(data: stdoutData, encoding: .utf8) ?? "") : ""
        let errStr = ioOk ? (String(data: stderrData, encoding: .utf8) ?? "") : ""
        dataLock.unlock()
        return (outStr, errStr, proc.terminationStatus)
    }
}
