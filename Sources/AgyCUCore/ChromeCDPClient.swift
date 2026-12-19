import Foundation

/// Thread-safe bounded ring buffer capturing passive console/network errors from CDP.
/// Enforces max entry count, string truncation, and strips all headers/cookies/tokens.
public final class CDPErrorRingBuffer: @unchecked Sendable {
    public let capacity: Int
    public let maxStringLength: Int
    private let lock = NSLock()
    private var entries: [[String: Any]] = []

    public init(capacity: Int = 50, maxStringLength: Int = 500) {
        self.capacity = max(1, capacity)
        self.maxStringLength = max(32, maxStringLength)
    }

    public func append(_ raw: [String: Any]) {
        var sanitized: [String: Any] = [:]
        for (k, v) in raw {
            let lower = k.lowercased()
            if lower.contains("cookie") || lower.contains("authorization") || lower.contains("token") || lower.contains("header") || lower.contains("secret") || lower.contains("password") {
                continue
            }
            if let s = v as? String {
                if s.count > maxStringLength {
                    sanitized[k] = String(s.prefix(maxStringLength)) + "…"
                } else {
                    sanitized[k] = s
                }
            } else if v is Int || v is Double || v is Bool {
                sanitized[k] = v
            }
        }
        lock.lock()
        entries.append(sanitized)
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
        lock.unlock()
    }

    public func snapshot() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}

/// Zero-dependency persistent Chrome DevTools Protocol (CDP) WebSocket client.
/// Strictly loopback-only (`isCDPLoopbackHost`) on BOTH HTTP discovery and WebSocket URLs.
/// Pools one live WebSocket per targetId with passive console/network error ring buffers.
public final class ChromeCDPClient: @unchecked Sendable {
    public struct TargetInfo: Sendable {
        public let id: String
        public let url: String
        public let title: String
        public let wsURL: String
    }

    private final class Connection {
        let targetId: String
        let wsURL: URL
        let task: URLSessionWebSocketTask
        let lock = NSLock()
        var nextId: Int = 1
        var pending: [Int: (sem: DispatchSemaphore, response: [String: Any]?)] = [:]
        var closed = false
        var domainsEnabled = false
        let consoleErrors = CDPErrorRingBuffer(capacity: 50, maxStringLength: 500)
        let networkErrors = CDPErrorRingBuffer(capacity: 50, maxStringLength: 500)

        init(targetId: String, wsURL: URL, task: URLSessionWebSocketTask) {
            self.targetId = targetId
            self.wsURL = wsURL
            self.task = task
        }
    }

    public static var defaultPort: Int {
        if let raw = ProcessInfo.processInfo.environment["AGY_CU_CDP_PORT"],
           let p = Int(raw), (1...65535).contains(p) {
            return p
        }
        return 9222
    }

    public static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["AGY_CU_CDP_ENABLE"] != "0"
    }

    private let poolLock = NSLock()
    private var connections: [String: Connection] = [:]
    private let session: URLSession
    private var reachableCache: (port: Int, reachable: Bool, checkedAt: CFAbsoluteTime)?

    public init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3.0
        cfg.timeoutIntervalForResource = 30.0
        self.session = URLSession(configuration: cfg)
    }

    deinit {
        disconnectAll()
        session.invalidateAndCancel()
    }

    /// Strictly validate that a CDP WebSocket URL is loopback-only (`ws://127.0.0.1|localhost|::1:...`).
    public static func validateLoopbackWebSocketURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss",
              let host = url.host,
              ChromeBridge.isStrictLoopbackConnectHost(host) else {
            return nil
        }
        return url
    }

    /// Negative-cached loopback reachability probe (2s TTL) so non-CDP Chrome pays 0.00ms.
    public func isEndpointReachable(port: Int = ChromeCDPClient.defaultPort) -> Bool {
        guard Self.isEnabled else { return false }
        let now = CFAbsoluteTimeGetCurrent()
        poolLock.lock()
        if let c = reachableCache, c.port == port, (now - c.checkedAt) < 2.0 {
            poolLock.unlock()
            return c.reachable
        }
        poolLock.unlock()

        let ok = listTargets(port: port, timeoutSec: 0.25) != nil
        poolLock.lock()
        reachableCache = (port: port, reachable: ok, checkedAt: now)
        poolLock.unlock()
        return ok
    }

    /// Discover open page targets from loopback `http://127.0.0.1:<port>/json/list`.
    public func listTargets(port: Int = ChromeCDPClient.defaultPort, timeoutSec: Double = 0.8) -> [TargetInfo]? {
        guard Self.isEnabled,
              let url = URL(string: "http://127.0.0.1:\(port)/json/list"),
              let host = url.host,
              ChromeBridge.isStrictLoopbackConnectHost(host) else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeoutSec

        let sem = DispatchSemaphore(value: 0)
        let resLock = NSLock()
        var out: [TargetInfo]?

        session.dataTask(with: req) { data, response, error in
            defer { sem.signal() }
            guard error == nil,
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let data,
                  let rawArr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
                return
            }
            var targets: [TargetInfo] = []
            for item in rawArr {
                guard (item["type"] as? String) == "page",
                      let id = item["id"] as? String, !id.isEmpty,
                      let wsRaw = item["webSocketDebuggerUrl"] as? String,
                      Self.validateLoopbackWebSocketURL(wsRaw) != nil else {
                    continue
                }
                targets.append(TargetInfo(
                    id: id,
                    url: item["url"] as? String ?? "",
                    title: item["title"] as? String ?? "",
                    wsURL: wsRaw
                ))
            }
            resLock.lock()
            out = targets
            resLock.unlock()
        }.resume()

        if sem.wait(timeout: .now() + timeoutSec + 0.2) == .timedOut {
            return nil
        }
        resLock.lock()
        defer { resLock.unlock() }
        return out
    }

    /// Match a tab uniquely by exact URL (and optional title) among discovered CDP page targets.
    /// Returns `nil` if ambiguous (multiple matching tabs) so we fail closed rather than targeting the wrong tab.
    public func findUniqueTarget(matchingURL url: String, title: String? = nil, port: Int = ChromeCDPClient.defaultPort) -> TargetInfo? {
        guard let targets = listTargets(port: port) else { return nil }
        let byURL = targets.filter { $0.url == url }
        if byURL.count == 1 {
            return byURL[0]
        }
        if byURL.count > 1, let title, !title.isEmpty {
            let byTitle = byURL.filter { $0.title == title }
            if byTitle.count == 1 {
                return byTitle[0]
            }
        }
        return nil
    }

    public func evaluate(target: TargetInfo, expression: String, timeoutSec: Double = 5.0) -> (ok: Bool, value: Any?, errorMessage: String?) {
        guard let conn = getOrCreateConnection(target: target) else {
            return (false, nil, "CDP WebSocket connection unavailable")
        }
        ensurePassiveDomains(conn)
        guard let resp = send(conn, method: "Runtime.evaluate", params: [
            "expression": expression,
            "returnByValue": true,
            "awaitPromise": false
        ], timeoutSec: timeoutSec) else {
            return (false, nil, "CDP Runtime.evaluate timed out or failed")
        }
        if let err = resp["error"] as? [String: Any] {
            return (false, nil, err["message"] as? String ?? "CDP error")
        }
        guard let result = resp["result"] as? [String: Any] else {
            return (false, nil, "Missing CDP result payload")
        }
        if let exc = result["exceptionDetails"] as? [String: Any] {
            let text = exc["text"] as? String ?? "JS exception"
            let desc = (exc["exception"] as? [String: Any])?["description"] as? String
            return (false, nil, desc ?? text)
        }
        let remoteObj = result["result"] as? [String: Any]
        return (true, remoteObj?["value"], nil)
    }

    public func navigate(target: TargetInfo, url: String, timeoutSec: Double = 5.0) -> Bool {
        guard let conn = getOrCreateConnection(target: target) else { return false }
        ensurePassiveDomains(conn)
        guard let resp = send(conn, method: "Page.navigate", params: ["url": url], timeoutSec: timeoutSec),
              resp["error"] == nil else {
            return false
        }
        return true
    }

    public func setFileInputFiles(target: TargetInfo, selector: String, filePath: String, timeoutSec: Double = 5.0) -> (ok: Bool, errorMessage: String?) {
        guard let conn = getOrCreateConnection(target: target) else {
            return (false, "CDP WebSocket unavailable")
        }
        guard let docResp = send(conn, method: "DOM.getDocument", params: ["depth": 1, "pierce": true], timeoutSec: timeoutSec),
              let docResult = docResp["result"] as? [String: Any],
              let root = docResult["root"] as? [String: Any],
              let rootId = root["nodeId"] as? Int else {
            return (false, "DOM.getDocument failed")
        }
        guard let qResp = send(conn, method: "DOM.querySelector", params: ["nodeId": rootId, "selector": selector], timeoutSec: timeoutSec),
              let qResult = qResp["result"] as? [String: Any],
              let nodeId = qResult["nodeId"] as? Int, nodeId > 0 else {
            return (false, "Selector '\(selector)' not found via CDP")
        }
        guard let setResp = send(conn, method: "DOM.setFileInputFiles", params: ["nodeId": nodeId, "files": [filePath]], timeoutSec: timeoutSec) else {
            return (false, "DOM.setFileInputFiles timed out or failed")
        }
        if setResp["error"] != nil {
            let msg = setRespError(setResp) ?? "DOM.setFileInputFiles failed"
            return (false, msg)
        }
        return (true, nil)
    }

    public func createTarget(url: String, port: Int = ChromeCDPClient.defaultPort, timeoutSec: Double = 3.0) -> TargetInfo? {
        guard let encoded = url.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let reqURL = URL(string: "http://127.0.0.1:\(port)/json/new?\(encoded)"),
              let host = reqURL.host,
              ChromeBridge.isStrictLoopbackConnectHost(host) else {
            return nil
        }
        var req = URLRequest(url: reqURL)
        req.httpMethod = "PUT"
        req.timeoutInterval = timeoutSec

        let sem = DispatchSemaphore(value: 0)
        let resLock = NSLock()
        var out: TargetInfo?
        session.dataTask(with: req) { data, resp, err in
            defer { sem.signal() }
            guard err == nil,
                  let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let data,
                  let item = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let id = item["id"] as? String,
                  let wsRaw = item["webSocketDebuggerUrl"] as? String,
                  Self.validateLoopbackWebSocketURL(wsRaw) != nil else {
                return
            }
            resLock.lock()
            out = TargetInfo(id: id, url: item["url"] as? String ?? url, title: item["title"] as? String ?? "", wsURL: wsRaw)
            resLock.unlock()
        }.resume()
        _ = sem.wait(timeout: .now() + timeoutSec + 0.2)
        resLock.lock()
        defer { resLock.unlock() }
        return out
    }

    public func closeTarget(targetId: String, port: Int = ChromeCDPClient.defaultPort, timeoutSec: Double = 2.0) -> Bool {
        guard ChromeBridge.isValidCDPTargetId(targetId) else {
            return false
        }
        disconnect(targetId: targetId)
        guard let reqURL = URL(string: "http://127.0.0.1:\(port)/json/close/\(targetId)"),
              let host = reqURL.host,
              ChromeBridge.isStrictLoopbackConnectHost(host) else {
            return false
        }
        var req = URLRequest(url: reqURL)
        req.timeoutInterval = timeoutSec
        let sem = DispatchSemaphore(value: 0)
        let okLock = NSLock()
        var ok = false
        session.dataTask(with: req) { _, resp, err in
            defer { sem.signal() }
            if err == nil, let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                okLock.lock()
                ok = true
                okLock.unlock()
            }
        }.resume()
        _ = sem.wait(timeout: .now() + timeoutSec + 0.2)
        okLock.lock()
        defer { okLock.unlock() }
        return ok
    }

    public func consoleErrors(for target: TargetInfo) -> [[String: Any]] {
        guard let conn = getOrCreateConnection(target: target) else { return [] }
        ensurePassiveDomains(conn)
        return conn.consoleErrors.snapshot()
    }

    public func networkErrors(for target: TargetInfo) -> [[String: Any]] {
        guard let conn = getOrCreateConnection(target: target) else { return [] }
        ensurePassiveDomains(conn)
        return conn.networkErrors.snapshot()
    }

    public func disconnect(targetId: String) {
        poolLock.lock()
        let conn = connections.removeValue(forKey: targetId)
        poolLock.unlock()
        if let conn {
            closeConnection(conn)
        }
    }

    public func disconnectAll() {
        poolLock.lock()
        let all = Array(connections.values)
        connections.removeAll()
        poolLock.unlock()
        for conn in all {
            closeConnection(conn)
        }
    }

    // MARK: - Internal WebSocket Pooling

    private func setRespError(_ resp: [String: Any]?) -> String? {
        (resp?["error"] as? [String: Any])?["message"] as? String
    }

    private func getOrCreateConnection(target: TargetInfo) -> Connection? {
        guard let wsURL = Self.validateLoopbackWebSocketURL(target.wsURL) else {
            return nil
        }
        poolLock.lock()
        if let existing = connections[target.id] {
            existing.lock.lock()
            let alive = !existing.closed
            existing.lock.unlock()
            if alive {
                poolLock.unlock()
                return existing
            }
            connections.removeValue(forKey: target.id)
        }
        let task = session.webSocketTask(with: wsURL)
        let conn = Connection(targetId: target.id, wsURL: wsURL, task: task)
        connections[target.id] = conn
        poolLock.unlock()

        task.resume()
        receiveLoop(conn)
        return conn
    }

    private func ensurePassiveDomains(_ conn: Connection) {
        conn.lock.lock()
        if conn.domainsEnabled {
            conn.lock.unlock()
            return
        }
        conn.domainsEnabled = true
        conn.lock.unlock()

        _ = send(conn, method: "Runtime.enable", params: [:], timeoutSec: 1.5)
        _ = send(conn, method: "Network.enable", params: [:], timeoutSec: 1.5)
    }

    private func send(_ conn: Connection, method: String, params: [String: Any], timeoutSec: Double) -> [String: Any]? {
        let sem = DispatchSemaphore(value: 0)
        conn.lock.lock()
        if conn.closed {
            conn.lock.unlock()
            return nil
        }
        let reqId = conn.nextId
        conn.nextId += 1
        conn.pending[reqId] = (sem: sem, response: nil)
        conn.lock.unlock()

        let payload: [String: Any] = ["id": reqId, "method": method, "params": params]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else {
            conn.lock.lock()
            conn.pending.removeValue(forKey: reqId)
            conn.lock.unlock()
            return nil
        }

        conn.task.send(.string(text)) { [weak self] err in
            if err != nil {
                self?.closeConnection(conn)
            }
        }

        let waitResult = sem.wait(timeout: .now() + timeoutSec)
        conn.lock.lock()
        let entry = conn.pending.removeValue(forKey: reqId)
        conn.lock.unlock()
        if waitResult == .timedOut {
            return nil
        }
        return entry?.response
    }

    private func receiveLoop(_ conn: Connection) {
        conn.task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                self.closeConnection(conn)
                self.poolLock.lock()
                if self.connections[conn.targetId] === conn {
                    self.connections.removeValue(forKey: conn.targetId)
                }
                self.poolLock.unlock()
            case .success(let message):
                let data: Data?
                switch message {
                case .string(let s): data = s.data(using: .utf8)
                case .data(let d): data = d
                @unknown default: data = nil
                }
                if let data, let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    if let id = json["id"] as? Int {
                        conn.lock.lock()
                        if var pending = conn.pending[id] {
                            pending.response = json
                            conn.pending[id] = pending
                            pending.sem.signal()
                        }
                        conn.lock.unlock()
                    } else if let method = json["method"] as? String {
                        self.handleEvent(conn, method: method, params: json["params"] as? [String: Any] ?? [:])
                    }
                }
                conn.lock.lock()
                let isClosed = conn.closed
                conn.lock.unlock()
                if !isClosed {
                    self.receiveLoop(conn)
                }
            }
        }
    }

    private static let secretMessageRegexes: [NSRegularExpression] = [
        #"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]+"#,
        #"\bsk-[A-Za-z0-9_-]{8,}"#,
        #"\bgh[pousr]_[A-Za-z0-9]{12,}"#,
        #"\bxox[a-z]-[A-Za-z0-9-]{8,}"#,
        #"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]*"#,
        #"(?i)(authorization|api[_-]?key|access[_-]?token|secret|password)\s*[:=]\s*\S+"#
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    public static func redactMessage(_ raw: String) -> String {
        var out = raw
        for rx in secretMessageRegexes {
            let range = NSRange(out.startIndex..., in: out)
            out = rx.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "<REDACTED>")
        }
        return out
    }

    public static func sanitizeNetworkURL(_ raw: String) -> String {
        if var comps = URLComponents(string: raw) {
            comps.user = nil
            comps.password = nil
            comps.query = nil
            comps.fragment = nil
            if let s = comps.string {
                return s
            }
        }
        var cleaned = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? raw
        cleaned = cleaned.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? cleaned
        if let rx = try? NSRegularExpression(pattern: #"://[^/@]+@"#) {
            let range = NSRange(cleaned.startIndex..., in: cleaned)
            cleaned = rx.stringByReplacingMatches(in: cleaned, options: [], range: range, withTemplate: "://")
        }
        return cleaned
    }

    private func handleEvent(_ conn: Connection, method: String, params: [String: Any]) {
        switch method {
        case "Runtime.consoleAPICalled":
            let level = (params["type"] as? String ?? "").lowercased()
            guard level == "error" || level == "warning" || level == "assert" else { return }
            let args = params["args"] as? [[String: Any]] ?? []
            let msg = args.compactMap { item -> String? in
                if let v = item["value"] as? String { return v }
                if let d = item["description"] as? String { return d }
                return nil
            }.joined(separator: " ")
            conn.consoleErrors.append([
                "kind": "console",
                "level": level,
                "message": Self.redactMessage(msg),
                "ts": params["timestamp"] as? Double ?? 0
            ])
        case "Runtime.exceptionThrown":
            let details = params["exceptionDetails"] as? [String: Any] ?? [:]
            let desc = (details["exception"] as? [String: Any])?["description"] as? String
            let text = details["text"] as? String ?? "exception"
            conn.consoleErrors.append([
                "kind": "exception",
                "level": "error",
                "message": Self.redactMessage(desc ?? text),
                "line": details["lineNumber"] as? Int ?? 0,
                "col": details["columnNumber"] as? Int ?? 0
            ])
        case "Network.responseReceived":
            let resp = params["response"] as? [String: Any] ?? [:]
            let status = resp["status"] as? Int ?? 0
            guard status >= 400 else { return }
            let rawURL = resp["url"] as? String ?? ""
            conn.networkErrors.append([
                "kind": "http",
                "status": status,
                "url": Self.sanitizeNetworkURL(rawURL),
                "status_text": resp["statusText"] as? String ?? ""
            ])
        case "Network.loadingFailed":
            conn.networkErrors.append([
                "kind": "load_failed",
                "error_text": params["errorText"] as? String ?? "unknown",
                "canceled": params["canceled"] as? Bool ?? false,
                "type": params["type"] as? String ?? ""
            ])
        default:
            break
        }
    }

    private func closeConnection(_ conn: Connection) {
        conn.lock.lock()
        if conn.closed {
            conn.lock.unlock()
            return
        }
        conn.closed = true
        let pending = Array(conn.pending.values)
        conn.pending.removeAll()
        conn.lock.unlock()
        for p in pending {
            p.sem.signal()
        }
        conn.task.cancel(with: .normalClosure, reason: nil)
    }
}
