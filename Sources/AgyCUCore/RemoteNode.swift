import Darwin
import Foundation

/// Authenticated loopback-only (`127.0.0.1`) TCP relay hub allowing remote `role: node`
/// workers (e.g., Windows/Linux box over SSH/Tailscale tunnel) to register and execute
/// forwarded `cu_*` JSON-RPC tool calls under the same MCP contract.
/// Fail-closed: refuses to start if `authToken` is empty.
public final class RemoteNodeHub: @unchecked Sendable {
    public struct NodeInfo: Sendable {
        public let nodeId: String
        public let capabilities: [String]
        public let connectedAt: Date

        public func toDict() -> [String: Any] {
            [
                "node_id": nodeId,
                "capabilities": capabilities,
                "connected_at": ISO8601DateFormatter().string(from: connectedAt)
            ]
        }
    }

    private final class ConnectedNode {
        let info: NodeInfo
        let fd: Int32
        let writeLock = NSLock()
        let pendingLock = NSLock()
        var nextId: Int = 1
        var pending: [Int: (sem: DispatchSemaphore, response: [String: Any]?)] = [:]
        var closed = false

        init(info: NodeInfo, fd: Int32) {
            self.info = info
            self.fd = fd
        }
    }

    public let port: UInt16
    public private(set) var boundPort: UInt16 = 0
    private let authToken: String
    private let stateLock = NSLock()
    private var listenFd: Int32 = -1
    private var running = false
    private var nodes: [String: ConnectedNode] = [:]
    private let readySem = DispatchSemaphore(value: 0)

    public init(port: UInt16 = 0, authToken: String) throws {
        let trimmed = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CUError(.invalidParams, "RemoteNodeHub requires a non-empty auth token (AGY_CU_NODE_TOKEN).")
        }
        self.port = port
        self.authToken = trimmed
    }

    deinit {
        stop()
    }

    public func start() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw CUError(.actionFailed, "Failed to create RemoteNodeHub TCP socket (errno=\(errno)).")
        }
        var yes: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        // Strictly loopback 127.0.0.1 only.
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRc == 0 else {
            let err = errno
            Darwin.close(fd)
            throw CUError(.actionFailed, "RemoteNodeHub bind failed on 127.0.0.1:\(port) (errno=\(err)).")
        }
        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw CUError(.actionFailed, "RemoteNodeHub listen failed (errno=\(err)).")
        }

        var actual = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gn = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &actualLen)
            }
        }
        if gn == 0 {
            self.boundPort = UInt16(bigEndian: actual.sin_port)
        } else {
            self.boundPort = port
        }

        stateLock.lock()
        self.listenFd = fd
        self.running = true
        stateLock.unlock()

        let t = Thread { [weak self] in
            self?.acceptLoop(listenFd: fd)
        }
        t.name = "agy-cu.remote-node-hub"
        t.start()
        _ = readySem.wait(timeout: .now() + 0.5)
    }

    public func stop() {
        stateLock.lock()
        let lfd = listenFd
        listenFd = -1
        running = false
        let allNodes = Array(nodes.values)
        nodes.removeAll()
        stateLock.unlock()

        if lfd >= 0 {
            _ = Darwin.shutdown(lfd, SHUT_RDWR)
            _ = Darwin.close(lfd)
        }
        for n in allNodes {
            closeNode(n)
        }
    }

    public func listNodes() -> [NodeInfo] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return nodes.keys.sorted().compactMap { nodes[$0]?.info }
    }

    /// Forward a `tools/call` payload to a registered node and return its JSON-RPC result.
    public func callNode(
        nodeId: String,
        toolName: String,
        args: [String: Any],
        timeoutSec: Double = 5.0
    ) throws -> [String: Any] {
        stateLock.lock()
        let node = nodes[nodeId]
        stateLock.unlock()
        guard let node else {
            throw CUError(.outOfScope, "Remote node '\(nodeId)' is not connected.")
        }

        let sem = DispatchSemaphore(value: 0)
        node.pendingLock.lock()
        if node.closed {
            node.pendingLock.unlock()
            throw CUError(.actionFailed, "Remote node '\(nodeId)' disconnected.")
        }
        let reqId = node.nextId
        node.nextId += 1
        node.pending[reqId] = (sem: sem, response: nil)
        node.pendingLock.unlock()

        let msg: [String: Any] = [
            "jsonrpc": "2.0",
            "id": reqId,
            "method": "tools/call",
            "params": ["name": toolName, "arguments": args]
        ]
        do {
            try writeLine(fd: node.fd, lock: node.writeLock, line: JSONCodec.stringify(msg))
        } catch {
            node.pendingLock.lock()
            node.pending.removeValue(forKey: reqId)
            node.pendingLock.unlock()
            throw error
        }

        let wait = sem.wait(timeout: .now() + timeoutSec)
        node.pendingLock.lock()
        let entry = node.pending.removeValue(forKey: reqId)
        node.pendingLock.unlock()
        if wait == .timedOut {
            throw CUError(.actionFailed, "Remote node '\(nodeId)' timed out after \(timeoutSec)s.")
        }
        guard let resp = entry?.response else {
            throw CUError(.actionFailed, "Remote node '\(nodeId)' closed before replying.")
        }
        if let err = resp["error"] as? [String: Any] {
            throw CUError(.actionFailed, err["message"] as? String ?? "Remote node error")
        }
        return (resp["result"] as? [String: Any]) ?? resp
    }

    private func acceptLoop(listenFd: Int32) {
        readySem.signal()
        while true {
            stateLock.lock()
            let alive = running
            stateLock.unlock()
            if !alive { break }

            var clientAddr = sockaddr()
            var clientLen = socklen_t(MemoryLayout<sockaddr>.size)
            let cfd = Darwin.accept(listenFd, &clientAddr, &clientLen)
            if cfd < 0 {
                if errno == EINTR { continue }
                break
            }
            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.serveNode(fd: cfd)
            }
        }
    }

    private func serveNode(fd: Int32) {
        var registeredNode: ConnectedNode?
        defer {
            if let n = registeredNode {
                stateLock.lock()
                if nodes[n.info.nodeId] === n {
                    nodes.removeValue(forKey: n.info.nodeId)
                }
                stateLock.unlock()
                closeNode(n)
            } else {
                _ = Darwin.close(fd)
            }
        }

        var buffer = Data()
        let maxBufferBytes = 4 * 1024 * 1024
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            if buffer.count + n > maxBufferBytes { break }
            buffer.append(contentsOf: chunk[0..<n])

            while let nl = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let obj = JSONCodec.parseObject(Data(lineData)) else {
                    if registeredNode == nil { return }
                    continue
                }

                if registeredNode == nil {
                    guard (obj["type"] as? String) == "register",
                          let nodeId = obj["node_id"] as? String, !nodeId.isEmpty,
                          let tok = obj["token"] as? String,
                          Self.constantTimeEquals(tok, authToken) else {
                        try? writeLine(fd: fd, lock: NSLock(), line: JSONCodec.stringify(["type": "error", "error": "UNAUTHORIZED"]))
                        return
                    }
                    let caps = (obj["capabilities"] as? [String]) ?? []
                    let node = ConnectedNode(
                        info: NodeInfo(nodeId: nodeId, capabilities: caps, connectedAt: Date()),
                        fd: fd
                    )
                    registeredNode = node
                    stateLock.lock()
                    let previous = nodes.updateValue(node, forKey: nodeId)
                    stateLock.unlock()
                    if let prev = previous, prev !== node {
                        closeNode(prev)
                    }
                    try? writeLine(fd: fd, lock: node.writeLock, line: JSONCodec.stringify(["type": "registered", "node_id": nodeId]))
                    continue
                }

                if let reqId = obj["id"] as? Int, let node = registeredNode {
                    node.pendingLock.lock()
                    if var pending = node.pending[reqId] {
                        pending.response = obj
                        node.pending[reqId] = pending
                        pending.sem.signal()
                    }
                    node.pendingLock.unlock()
                }
            }
        }
    }

    private func closeNode(_ node: ConnectedNode) {
        node.pendingLock.lock()
        if node.closed {
            node.pendingLock.unlock()
            return
        }
        node.closed = true
        let pending = Array(node.pending.values)
        node.pending.removeAll()
        node.pendingLock.unlock()
        for p in pending { p.sem.signal() }
        _ = Darwin.shutdown(node.fd, SHUT_RDWR)
        _ = Darwin.close(node.fd)
    }

    private func writeLine(fd: Int32, lock: NSLock, line: String) throws {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        var ok = true
        data.withUnsafeBytes { buf in
            var written = 0
            while written < buf.count {
                let n = Darwin.write(fd, buf.baseAddress!.advanced(by: written), buf.count - written)
                if n <= 0 { ok = false; break }
                written += n
            }
        }
        if !ok {
            throw CUError(.actionFailed, "Failed writing to remote node socket.")
        }
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }
}
