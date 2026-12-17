import ApplicationServices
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
        "eval(",
        "function(",
        "import(",
        "atob(",
        "fromcharcode",
        "reflect.",
        "globalthis[",
        "window[",
        "document["
    ]

    public init() {}

    // MARK: - Fail-Closed Security Validators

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
        let lower = trimmed.lowercased()
        for token in forbiddenJSTokens where lower.contains(token) {
            return .failure(CUError(.deniedApp, "Blocked restricted JavaScript token '\(token)' in cu_chrome eval."))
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
            return .failure(CUError(.invalidParams, "Invalid or multi-statement JS expression: \(parseErr)"))
        }
        return .success(())
    }

    // MARK: - Actions

    public func tabs() throws -> [String: Any] {
        // Use ASCII Record Separator (30) and Unit Separator (31) so titles with newlines/tabs never corrupt parsing.
        let script = #"""
        tell application "Google Chrome"
            if (count of windows) = 0 then return ""
            set rs to character id 30
            set us to character id 31
            set outList to ""
            set wCount to count of windows
            repeat with wIdx from 1 to wCount
                set w to window wIdx
                set activeIdx to active tab index of w
                set tCount to count of tabs of w
                repeat with tIdx from 1 to tCount
                    set t to tab tIdx of w
                    set u to URL of t
                    set ttl to title of t
                    set isAct to "false"
                    if tIdx = activeIdx then set isAct to "true"
                    set rec to (wIdx as text) & us & (tIdx as text) & us & isAct & us & u & us & ttl
                    if outList is "" then
                        set outList to rec
                    else
                        set outList to outList & rs & rec
                    end if
                end repeat
            end repeat
            return outList
        end tell
        """#

        if let res = try? runAppleScript(script, timeoutSec: 5.0), res.exitCode == 0 {
            var tabItems: [[String: Any]] = []
            let raw = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            if !raw.isEmpty {
                let records = raw.split(separator: Character(UnicodeScalar(30)), omittingEmptySubsequences: true)
                for rec in records {
                    let parts = rec.split(separator: Character(UnicodeScalar(31)), maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
                    guard parts.count >= 5,
                          let wIdx = Int(parts[0]),
                          let tIdx = Int(parts[1]) else { continue }
                    let url = parts[3]
                    let cleanTitle = parts[4].replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
                    let isRestricted = ChromeBridge.isRestrictedOrSensitiveTab(title: cleanTitle, url: url)
                    tabItems.append([
                        "window_index": wIdx,
                        "tab_index": tIdx,
                        "active": parts[2] == "true",
                        "url": isRestricted ? "<RESTRICTED>" : url,
                        "title": isRestricted ? "<REDACTED>" : cleanTitle,
                        "restricted": isRestricted
                    ])
                }
            }
            return [
                "ok": true,
                "action": "tabs",
                "backend": "apple_events",
                "count": tabItems.count,
                "tabs": tabItems
            ]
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

        throw CUError(
            .actionFailed,
            "Failed to list Google Chrome tabs via Apple Events or local CDP (127.0.0.1:9222). Ensure Google Chrome is open and Automation permissions are allowed."
        )
    }

    public static func focusTabScript(background: Bool) -> String {
        if background {
            return """
            on run argv
                set wIdx to (item 1 of argv) as integer
                set tIdx to (item 2 of argv) as integer
                tell application "Google Chrome"
                    set active tab index of window wIdx to tIdx
                end tell
            end run
            """
        }
        return """
        on run argv
            set wIdx to (item 1 of argv) as integer
            set tIdx to (item 2 of argv) as integer
            tell application "Google Chrome"
                set active tab index of window wIdx to tIdx
                set index of window wIdx to 1
                activate
            end tell
        end run
        """
    }

    public func focusTab(windowIndex: Int?, tabIndex: Int?, urlContains: String?, background: Bool = false) throws -> [String: Any] {
        let current = try tabs()
        let backend = current["backend"] as? String ?? "apple_events"
        guard let list = current["tabs"] as? [[String: Any]], !list.isEmpty else {
            throw CUError(.outOfScope, "No open Chrome tabs found.")
        }

        var matched: [String: Any]?
        if let needle = urlContains?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !needle.isEmpty {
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
            throw CUError(.invalidParams, "focus_tab requires tab_index, (window_index + tab_index), or url_contains.")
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

        let script = ChromeBridge.focusTabScript(background: background)
        let res = try runAppleScript(script, args: [String(wIdx), String(tIdx)], timeoutSec: 5.0)
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        return [
            "ok": true,
            "action": "focus_tab",
            "backend": "apple_events",
            "background": background,
            "window_index": wIdx,
            "tab_index": tIdx,
            "url": targetURL,
            "title": target["title"] as? String ?? ""
        ]
    }

    public static func newTabScript(background: Bool) -> String {
        if background {
            return #"""
            on run argv
                set targetUrl to item 1 of argv
                set wIdx to (item 2 of argv) as integer
                tell application "Google Chrome"
                    if (count of windows) = 0 then
                        set targetWin to make new window
                    else
                        set targetWin to front window
                        if wIdx > 0 then
                            if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                            set targetWin to window wIdx
                        end if
                    end if
                    set origTabIdx to active tab index of targetWin
                    set newTab to make new tab at end of tabs of targetWin with properties {URL:targetUrl}
                    set newIdx to count of tabs of targetWin
                    set active tab index of targetWin to origTabIdx
                    set actualWinIdx to index of targetWin
                    set us to character id 31
                    delay 0.08
                    return (actualWinIdx as text) & us & (newIdx as text) & us & (title of newTab) & us & (URL of newTab)
                end tell
            end run
            """#
        }
        return #"""
        on run argv
            set targetUrl to item 1 of argv
            set wIdx to (item 2 of argv) as integer
            tell application "Google Chrome"
                if (count of windows) = 0 then
                    set targetWin to make new window
                else
                    set targetWin to front window
                    if wIdx > 0 then
                        if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                        set targetWin to window wIdx
                    end if
                end if
                set newTab to make new tab at end of tabs of targetWin with properties {URL:targetUrl}
                set newIdx to count of tabs of targetWin
                set active tab index of targetWin to newIdx
                set index of targetWin to 1
                activate
                set us to character id 31
                delay 0.08
                return "1" & us & (newIdx as text) & us & (title of newTab) & us & (URL of newTab)
            end tell
        end run
        """#
    }

    public func newTab(
        url: String,
        windowIndex: Int? = nil,
        background: Bool = true,
        waitReady: Bool = false,
        timeoutMs: Int = 8000
    ) throws -> [String: Any] {
        if case .failure(let err) = ChromeBridge.validateNavigationURL(url) {
            throw err
        }

        let wIdx = max(0, windowIndex ?? 0)
        let res = try runAppleScript(ChromeBridge.newTabScript(background: background), args: [url, String(wIdx)], timeoutSec: 6.0)
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let parts = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            .split(separator: Character(UnicodeScalar(31)), maxSplits: 3, omittingEmptySubsequences: false)
            .map(String.init)
        let resolvedWIdx = (parts.count > 0 ? Int(parts[0]) : nil) ?? (windowIndex ?? 1)
        let newIdx = (parts.count > 1 ? Int(parts[1]) : nil) ?? 1
        var finalTitle = parts.count > 2 ? parts[2] : ""
        var finalURL = parts.count > 3 ? parts[3] : url

        if waitReady {
            let wantPath = URL(string: url)?.path ?? ""
            let deadline = Date().addingTimeInterval(Double(max(500, min(30_000, timeoutMs))) / 1000.0)
            while Date() < deadline {
                if let chk = try? executeAtomicJS(
                    "JSON.stringify({ ready: document.readyState, path: location.pathname, url: location.href, title: document.title })",
                    windowIndex: resolvedWIdx,
                    tabIndex: newIdx
                ),
                   let data = chk.payload.data(using: .utf8),
                   let obj = JSONCodec.parseObject(data) {
                    let rdy = (obj["ready"] as? String) ?? ""
                    let p = (obj["path"] as? String) ?? ""
                    finalTitle = (obj["title"] as? String) ?? chk.title
                    finalURL = (obj["url"] as? String) ?? chk.url
                    if rdy == "complete" && (wantPath.isEmpty || p == wantPath || finalURL == url) {
                        break
                    }
                }
                Thread.sleep(forTimeInterval: 0.2)
            }
        }

        if !finalURL.isEmpty {
            try enforceTabSafety(title: finalTitle, url: finalURL)
        }

        return [
            "ok": true,
            "action": "new_tab",
            "window_index": resolvedWIdx,
            "tab_index": newIdx,
            "background": background,
            "wait_ready": waitReady,
            "title": finalTitle,
            "url": finalURL
        ]
    }

    public func navigate(
        url: String,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil,
        waitReady: Bool = false,
        timeoutMs: Int = 8000
    ) throws -> [String: Any] {
        if case .failure(let err) = ChromeBridge.validateNavigationURL(url) {
            throw err
        }

        let wIdx = max(0, windowIndex ?? 0)
        let tIdx = max(0, tabIndex ?? 0)
        let script = #"""
        on run argv
            set targetUrl to item 1 of argv
            set wIdx to (item 2 of argv) as integer
            set tIdx to (item 3 of argv) as integer
            tell application "Google Chrome"
                if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                set targetWin to front window
                if wIdx > 0 then
                    if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                    set targetWin to window wIdx
                end if
                set targetTab to active tab of targetWin
                if tIdx > 0 then
                    if tIdx > (count of tabs of targetWin) then error "NO_CHROME_TAB"
                    set targetTab to tab tIdx of targetWin
                end if
                set us to character id 31
                set URL of targetTab to targetUrl
                delay 0.08
                return (title of targetTab) & us & (URL of targetTab)
            end tell
        end run
        """#
        let res = try runAppleScript(script, args: [url, String(wIdx), String(tIdx)], timeoutSec: 6.0)
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let parts = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            .split(separator: Character(UnicodeScalar(31)), maxSplits: 1, omittingEmptySubsequences: false)
            .map(String.init)
        var finalTitle = parts.count > 0 ? parts[0] : ""
        var finalURL = parts.count > 1 ? parts[1] : url

        if waitReady {
            let wantPath = URL(string: url)?.path ?? ""
            let deadline = Date().addingTimeInterval(Double(max(500, min(30_000, timeoutMs))) / 1000.0)
            while Date() < deadline {
                if let chk = try? executeAtomicJS(
                    "JSON.stringify({ ready: document.readyState, path: location.pathname, url: location.href, title: document.title })",
                    windowIndex: windowIndex,
                    tabIndex: tabIndex
                ),
                   let data = chk.payload.data(using: .utf8),
                   let obj = JSONCodec.parseObject(data) {
                    let rdy = (obj["ready"] as? String) ?? ""
                    let p = (obj["path"] as? String) ?? ""
                    finalTitle = (obj["title"] as? String) ?? chk.title
                    finalURL = (obj["url"] as? String) ?? chk.url
                    if rdy == "complete" && (wantPath.isEmpty || p == wantPath || finalURL == url) {
                        break
                    }
                }
                Thread.sleep(forTimeInterval: 0.2)
            }
        }

        // Post-redirect gate: catch redirects into internal chrome:// or credential/login pages.
        if !finalURL.isEmpty {
            try enforceTabSafety(title: finalTitle, url: finalURL)
        }

        return [
            "ok": true,
            "action": "navigate",
            "window_index": windowIndex as Any,
            "tab_index": tabIndex as Any,
            "wait_ready": waitReady,
            "title": finalTitle,
            "url": finalURL
        ]
    }

    public func domSnapshot(maxElements: Int = 120, windowIndex: Int? = nil, tabIndex: Int? = nil) throws -> [String: Any] {
        let clampedMax = min(max(10, maxElements), 300)
        let js = """
        (() => {
          const href = (location.href || '').toLowerCase();
          if (!href.startsWith('http://') && !href.startsWith('https://')) {
            return JSON.stringify({ error: 'BLOCKED_SCHEME', url: location.href || '' });
          }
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
            const rect = el.getBoundingClientRect();
            if (rect.width < 2 || rect.height < 2) continue;
            const style = window.getComputedStyle(el);
            if (style.visibility === 'hidden' || style.display === 'none' || style.opacity === '0') continue;
            const tag = el.tagName.toLowerCase();
            const type = (el.getAttribute('type') || '').toLowerCase();
            const role = el.getAttribute('role') || '';
            const aria = el.getAttribute('aria-label') || '';
            const name = el.getAttribute('name') || '';
            const id = el.id || '';
            const placeholder = el.getAttribute('placeholder') || '';
            const autocomplete = (el.getAttribute('autocomplete') || '').toLowerCase();
            const meta = [type, name, id, aria, placeholder, autocomplete].join(' ');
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
              ? (aria || placeholder || name || id || '')
              : (aria || el.innerText || el.textContent || placeholder || name || id || '');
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
            viewport: [window.innerWidth, window.innerHeight],
            element_count: items.length,
            redacted_count: redactedCount,
            shadow_roots_visited: shadowRootsVisited,
            elements: items
          });
        })()
        """

        let execResult = try executeAtomicJS(js, windowIndex: windowIndex, tabIndex: tabIndex)
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            return [
                "ok": true,
                "action": "dom_snapshot",
                "title": execResult.title,
                "url": execResult.url,
                "raw": execResult.payload
            ]
        }
        if (parsed["error"] as? String) == "BLOCKED_SCHEME" {
            throw CUError(.deniedApp, "Blocked restricted URL scheme inside Chrome DOM snapshot.")
        }
        parsed["ok"] = true
        parsed["action"] = "dom_snapshot"
        return parsed
    }

    /// Safe built-in read-only article/page extractor returning structured title, headings, links, and text (including open Shadow DOM).
    public func extractPage(windowIndex: Int? = nil, tabIndex: Int? = nil) throws -> [String: Any] {
        let js = """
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
              const kids = n.children || [];
              for (let i = 0; i < kids.length && out.length < limit; i++) walk(kids[i]);
            };
            walk(node);
            return out;
          }
          function extractDeepText(node, limit) {
            const base = ((node && node.innerText) || '').replace(/\\n{3,}/g, '\\n\\n');
            const shadowParts = [];
            const walkShadow = (n) => {
              if (!n || shadowParts.join('\\n').length >= limit) return;
              if (n.shadowRoot) {
                const st = (n.shadowRoot.innerText || n.shadowRoot.textContent || '').trim();
                if (st) shadowParts.push(st);
                walkShadow(n.shadowRoot);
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
        let execResult = try executeAtomicJS(js, windowIndex: windowIndex, tabIndex: tabIndex)
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            return [
                "ok": true,
                "action": "extract_page",
                "title": execResult.title,
                "url": execResult.url,
                "raw": execResult.payload
            ]
        }
        if (parsed["error"] as? String) == "BLOCKED_SCHEME" {
            throw CUError(.deniedApp, "Blocked restricted URL scheme inside extract_page.")
        }
        parsed["ok"] = true
        parsed["action"] = "extract_page"
        return parsed
    }

    public func evalJS(_ js: String, windowIndex: Int? = nil, tabIndex: Int? = nil) throws -> [String: Any] {
        if case .failure(let err) = ChromeBridge.validateJavaScript(js) {
            throw err
        }

        let trimmed = js.trimmingCharacters(in: .whitespacesAndNewlines)
        let wrapped = """
        (() => {
          const href = (location.href || '').toLowerCase();
          if (!href.startsWith('http://') && !href.startsWith('https://')) {
            return JSON.stringify({ ok: false, error: 'BLOCKED_SCHEME' });
          }
          const __r = (() => { return (
        \(trimmed)
          ); })();
          if (__r && typeof __r.then === 'function') {
            return JSON.stringify({ ok: false, error: 'ASYNC_PROMISE_UNSUPPORTED' });
          }
          return JSON.stringify({ ok: true, result: __r === undefined ? null : __r });
        })()
        """
        let execResult = try executeAtomicJS(wrapped, windowIndex: windowIndex, tabIndex: tabIndex)
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            return [
                "ok": true,
                "action": "eval",
                "url": execResult.url,
                "title": execResult.title,
                "result": execResult.payload
            ]
        }
        if let errTag = parsed["error"] as? String {
            if errTag == "BLOCKED_SCHEME" {
                throw CUError(.deniedApp, "Blocked restricted URL scheme inside cu_chrome eval.")
            }
            if errTag == "ASYNC_PROMISE_UNSUPPORTED" {
                throw CUError(.invalidParams, "cu_chrome eval received an async Promise; only synchronous expressions are supported.")
            }
        }
        parsed["action"] = "eval"
        parsed["url"] = execResult.url
        parsed["title"] = execResult.title
        return parsed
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
        #"""
        on run argv
            set jsPath to item 1 of argv
            set wIdx to (item 2 of argv) as integer
            set tIdx to (item 3 of argv) as integer
            set jsCode to read (POSIX file jsPath) as «class utf8»
            tell application "Google Chrome"
                if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                set targetWin to front window
                if wIdx > 0 then
                    if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                    set targetWin to window wIdx
                end if
                set t to active tab of targetWin
                if tIdx > 0 then
                    if tIdx > (count of tabs of targetWin) then error "NO_CHROME_TAB"
                    set t to tab tIdx of targetWin
                end if
                set u to URL of t
                set ttl to title of t
                set us to character id 31
                ignoring case
                    set isHttp to (u starts with "http://") or (u starts with "https://")
                    if not isHttp then
                        return "PRECHECK_BLOCKED" & us & ttl & us & u & us & "NON_HTTP_SCHEME"
                    end if
                    repeat with badPat in {"accounts.google", "passwords.google", "1password", "bitwarden", "lastpass", "dashlane", "captcha", "verify you are human", "challenge", "bank", "checkout", "payment"}
                        if (u contains badPat) or (ttl contains badPat) then
                            return "PRECHECK_SENSITIVE" & us & ttl & us & u & us & badPat
                        end if
                    end repeat
                end ignoring
                set jsOut to execute t javascript jsCode
                return "OK" & us & ttl & us & u & us & jsOut
            end tell
        end run
        """#
    }

    private func executeAtomicJSFromFile(_ js: String, windowIndex: Int? = nil, tabIndex: Int? = nil, timeoutSec: Double = 15.0) throws -> (title: String, url: String, payload: String) {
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
        let res = try runAppleScript(ChromeBridge.atomicJSFileScript(), args: [tmpURL.path, String(wIdx), String(tIdx)], timeoutSec: timeoutSec)
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let parts = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            .split(separator: Character(UnicodeScalar(31)), maxSplits: 3, omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= 4 else {
            throw CUError(.actionFailed, "Unexpected response format from Chrome Apple Event.")
        }
        let status = parts[0]
        let title = parts[1]
        let url = parts[2]
        let payload = parts[3]

        if status == "PRECHECK_BLOCKED" {
            throw CUError(.deniedApp, "Blocked restricted Chrome tab scheme before file upload.")
        }
        if status == "PRECHECK_SENSITIVE" {
            throw CUError(.needsHuman, "Target Chrome tab '\(title)' looks sensitive (\(payload)); paused for human review.")
        }
        try enforceTabSafety(title: title, url: url)
        return (title, url, payload)
    }

    /// Populate a local `<input type="file">` (or drag-and-drop dropzone via `dropSelector`) inside a Chrome tab
    /// (including open Shadow DOM) directly via `DataTransfer` + `File` without opening `NSOpenPanel` or stealing window focus.
    public func uploadFile(
        path rawPath: String,
        selector: String? = nil,
        triggerSelector: String? = nil,
        dropSelector: String? = nil,
        windowIndex: Int? = nil,
        tabIndex: Int? = nil
    ) throws -> [String: Any] {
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
        guard FileManager.default.fileExists(atPath: expandedURL.path, isDirectory: &isDir), !isDir.boolValue else {
            throw CUError(.invalidParams, "Upload file does not exist (or is a directory) at '\(expandedURL.path)'.")
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: resolvedURL.path)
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

        let js = """
        (() => {
          const href = (location.href || '').toLowerCase();
          if (!href.startsWith('http://') && !href.startsWith('https://')) {
            return JSON.stringify({ ok: false, error: 'BLOCKED_SCHEME' });
          }
          const collectRoots = (root, out = []) => {
            if (!root) return out;
            out.push(root);
            const all = root.querySelectorAll ? root.querySelectorAll('*') : [];
            for (const el of all) {
              if (el.shadowRoot) collectRoots(el.shadowRoot, out);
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
              file_name: fileName,
              mime_type: mimeType,
              byte_count: bytes.length,
              files_count: 1,
              input_accept: '',
              used_trigger: false,
              used_drop: true
            });
          }

          let captured = (window.__agyCapturedFileInput && window.__agyCapturedFileInput.isConnected && window.__agyCapturedFileInput.tagName === 'INPUT' && window.__agyCapturedFileInput.type === 'file')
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

          target.files = dt.files;
          target.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
          target.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
          window.__agyCapturedFileInput = null;

          return JSON.stringify({
            ok: true,
            file_name: fileName,
            mime_type: mimeType,
            byte_count: bytes.length,
            files_count: target.files ? target.files.length : 0,
            input_accept: target.accept || '',
            used_trigger: usedTrigger,
            used_drop: false
          });
        })()
        """

        let execResult = try executeAtomicJSFromFile(js, windowIndex: windowIndex, tabIndex: tabIndex, timeoutSec: 15.0)
        guard let data = execResult.payload.data(using: .utf8),
              var parsed = JSONCodec.parseObject(data) else {
            throw CUError(.actionFailed, "Unexpected upload_file response from Chrome.")
        }
        if let errTag = parsed["error"] as? String {
            if errTag == "BLOCKED_SCHEME" {
                throw CUError(.deniedApp, "Blocked restricted URL scheme inside cu_chrome upload_file.")
            }
            if errTag == "NO_FILE_INPUT" {
                throw CUError(.actionFailed, "No <input type=\"file\"> found in target Chrome tab (including open Shadow DOM). Open the upload UI first or pass trigger_selector.")
            }
            if errTag == "NO_DROP_TARGET" {
                throw CUError(.actionFailed, "No element matched drop_selector '\(trimmedDrop)' in target Chrome tab.")
            }
            throw CUError(.actionFailed, "Chrome upload_file failed: \(errTag)")
        }
        parsed["action"] = "upload_file"
        parsed["url"] = execResult.url
        parsed["title"] = execResult.title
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

    /// Detects any open macOS `AXSheet` (e.g. NSOpenPanel) on Chrome in <20 ms so `cu_chrome` fails fast instead of blocking Apple Events.
    public static func detectOpenModalSheet(chromePid: pid_t) -> String? {
        guard chromePid > 0 else { return nil }
        let appEl = AXUIElementCreateApplication(chromePid)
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
        #"""
        on run argv
            set jsCode to item 1 of argv
            set wIdx to (item 2 of argv) as integer
            set tIdx to (item 3 of argv) as integer
            tell application "Google Chrome"
                if (count of windows) = 0 then error "NO_CHROME_WINDOW"
                set targetWin to front window
                if wIdx > 0 then
                    if wIdx > (count of windows) then error "NO_CHROME_WINDOW"
                    set targetWin to window wIdx
                end if
                set t to active tab of targetWin
                if tIdx > 0 then
                    if tIdx > (count of tabs of targetWin) then error "NO_CHROME_TAB"
                    set t to tab tIdx of targetWin
                end if
                set u to URL of t
                set ttl to title of t
                set us to character id 31
                ignoring case
                    set isHttp to (u starts with "http://") or (u starts with "https://")
                    if not isHttp then
                        return "PRECHECK_BLOCKED" & us & ttl & us & u & us & "NON_HTTP_SCHEME"
                    end if
                    repeat with badPat in {"accounts.google", "passwords.google", "1password", "bitwarden", "lastpass", "dashlane", "captcha", "verify you are human", "challenge", "bank", "checkout", "payment"}
                        if (u contains badPat) or (ttl contains badPat) then
                            return "PRECHECK_SENSITIVE" & us & ttl & us & u & us & badPat
                        end if
                    end repeat
                end ignoring
                set jsOut to execute t javascript jsCode
                return "OK" & us & ttl & us & u & us & jsOut
            end tell
        end run
        """#
    }

    /// Atomically checks target tab scheme & safety INSIDE the same Apple Event that executes JS,
    /// closing any two-process TOCTOU window between inspect and execute.
    private func executeAtomicJS(_ js: String, windowIndex: Int? = nil, tabIndex: Int? = nil) throws -> (title: String, url: String, payload: String) {
        let wIdx = max(0, windowIndex ?? 0)
        let tIdx = max(0, tabIndex ?? 0)
        let res = try runAppleScript(ChromeBridge.atomicJSScript(), args: [js, String(wIdx), String(tIdx)], timeoutSec: 6.0)
        if res.exitCode != 0 {
            throw mapAppleScriptError(res.stderr)
        }
        let parts = res.stdout.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            .split(separator: Character(UnicodeScalar(31)), maxSplits: 3, omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= 4 else {
            throw CUError(.actionFailed, "Unexpected response format from Chrome Apple Event.")
        }
        let status = parts[0]
        let title = parts[1]
        let url = parts[2]
        let payload = parts[3]

        if status == "PRECHECK_BLOCKED" {
            throw CUError(.deniedApp, "Blocked restricted Chrome tab scheme before JS execution.")
        }
        if status == "PRECHECK_SENSITIVE" {
            throw CUError(.needsHuman, "Target Chrome tab '\(title)' looks sensitive (\(payload)); paused for human review.")
        }
        try enforceTabSafety(title: title, url: url)
        return (title, url, payload)
    }

    private func mapAppleScriptError(_ stderr: String) -> CUError {
        let lower = stderr.lowercased()
        if lower.contains("turned off") || lower.contains("allow javascript from apple events") {
            return CUError(
                .needsPermission,
                "Chrome 'Allow JavaScript from Apple Events' is disabled. Enable View -> Developer -> Allow JavaScript from Apple Events in Google Chrome (or launch Chrome with --remote-debugging-port=9222)."
            )
        }
        if lower.contains("not authorized") || lower.contains("-1743") {
            return CUError(
                .needsPermission,
                "macOS Automation permission for Google Chrome is denied. Allow Terminal/Antigravity under System Settings -> Privacy & Security -> Automation -> Google Chrome."
            )
        }
        if lower.contains("no_chrome_tab") {
            return CUError(.outOfScope, "Chrome tab_index is out of range for target window.")
        }
        if lower.contains("no_chrome_window") {
            return CUError(.outOfScope, "No open Google Chrome windows found.")
        }
        let msg = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return CUError(.actionFailed, msg.isEmpty ? "Chrome Apple Events call failed." : msg)
    }

    /// Fetch tab descriptors from a local Chrome remote debugging port (if launched with --remote-debugging-port).
    public func fetchCDPTabs(port: Int = 9222, timeoutSec: Double = 1.5) -> [[String: Any]]? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/json/list") else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSec
        config.timeoutIntervalForResource = timeoutSec
        let session = URLSession(configuration: config)

        let sem = DispatchSemaphore(value: 0)
        var result: [[String: Any]]?
        let task = session.dataTask(with: url) { data, response, _ in
            defer { sem.signal() }
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200,
                  let data,
                  let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                return
            }
            var tabs: [[String: Any]] = []
            for item in raw where (item["type"] as? String) == "page" {
                let pageURL = item["url"] as? String ?? ""
                let title = (item["title"] as? String ?? "").replacingOccurrences(of: "\n", with: " ")
                let restricted = ChromeBridge.isRestrictedOrSensitiveTab(title: title, url: pageURL)
                tabs.append([
                    "cdp_id": item["id"] as? String ?? "",
                    "url": restricted ? "<RESTRICTED>" : pageURL,
                    "title": restricted ? "<REDACTED>" : title,
                    "restricted": restricted
                ])
            }
            result = tabs
        }
        task.resume()
        _ = sem.wait(timeout: .now() + timeoutSec + 0.5)
        return result
    }

    private func activateCDPTab(id: String, port: Int = 9222, timeoutSec: Double = 1.5) -> Bool {
        guard let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "http://127.0.0.1:\(port)/json/activate/\(encoded)") else {
            return false
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSec
        let session = URLSession(configuration: config)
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
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-"] + args

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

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
