import CoreGraphics
import Darwin
import Foundation

/// Cross-client lease table allowing parallel daemon clients to own distinct
/// macOS windows or Chrome tabs concurrently without stepping on each other.
public final class ResourceLeaseTable: @unchecked Sendable {
    private let lock = NSLock()
    private var windowLeases: [CGWindowID: String] = [:]
    private var tabLeases: [Int: String] = [:]

    public init() {}

    public func acquireWindow(_ windowId: CGWindowID, clientId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if let owner = windowLeases[windowId], owner != clientId {
            throw CUError(
                .outOfScope,
                "Window \(windowId) is currently leased by another daemon client ('\(owner)'). Target a different window or release it first."
            )
        }
        windowLeases[windowId] = clientId
    }

    public func releaseWindow(_ windowId: CGWindowID, clientId: String) {
        lock.lock()
        if windowLeases[windowId] == clientId {
            windowLeases.removeValue(forKey: windowId)
        }
        lock.unlock()
    }

    public func acquireTab(_ tabId: Int, clientId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if let owner = tabLeases[tabId], owner != clientId {
            throw CUError(
                .outOfScope,
                "Chrome tab \(tabId) is currently leased by another daemon client ('\(owner)')."
            )
        }
        tabLeases[tabId] = clientId
    }

    public func releaseTab(_ tabId: Int, clientId: String) {
        lock.lock()
        if tabLeases[tabId] == clientId {
            tabLeases.removeValue(forKey: tabId)
        }
        lock.unlock()
    }

    public func releaseAll(clientId: String) {
        lock.lock()
        windowLeases = windowLeases.filter { $0.value != clientId }
        tabLeases = tabLeases.filter { $0.value != clientId }
        lock.unlock()
    }

    public func snapshot() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "windows": Dictionary(uniqueKeysWithValues: windowLeases.map { (String($0.key), $0.value) }),
            "tabs": Dictionary(uniqueKeysWithValues: tabLeases.map { (String($0.key), $0.value) })
        ]
    }
}

/// Shared warm runtime amortized across all MCP clients connected to `agy-cu --daemon`.
/// Each client retains its own isolated `CUSession` (`OwnedResources`, `StuckDetector`, scope),
/// while sharing compiled AppleScripts, pooled CDP WebSockets, `PlanCache`, `RecipeStore`, `leases`, and `CaptureEngine`.
public final class SharedRuntime: @unchecked Sendable {
    public let planCache: PlanCache
    public let recipeStore: RecipeStore
    public let osaCache: OSAScriptCache
    public let cdpClient: ChromeCDPClient
    public let captureEngine: CaptureEngine
    public let auditLogger: AuditLogger
    public let leases: ResourceLeaseTable
    public let drivers: DriverRegistry

    public init(
        planCache: PlanCache = PlanCache(filePath: PlanCache.defaultCachePath),
        recipeStore: RecipeStore = RecipeStore(),
        osaCache: OSAScriptCache = OSAScriptCache(),
        cdpClient: ChromeCDPClient = ChromeCDPClient(),
        captureEngine: CaptureEngine = CaptureEngine(),
        auditLogger: AuditLogger = AuditLogger(),
        leases: ResourceLeaseTable = ResourceLeaseTable()
    ) {
        self.planCache = planCache
        self.recipeStore = recipeStore
        self.osaCache = osaCache
        self.cdpClient = cdpClient
        self.captureEngine = captureEngine
        self.auditLogger = auditLogger
        self.leases = leases
        self.drivers = DriverRegistry.makeDefault(osaCache: osaCache, cdpClient: cdpClient)
    }

    public func makeSession(clientId: String = String(UUID().uuidString.prefix(8)), startEventTap: Bool = true) -> CUSession {
        CUSession(sharedRuntime: self, clientId: clientId, startEventTap: startEventTap)
    }

    public func shutdown() {
        captureEngine.stopWarmStream()
        cdpClient.disconnectAll()
        osaCache.clear()
    }
}

/// Resident same-UID Unix domain socket daemon serving concurrent MCP clients
/// over newline-delimited JSON-RPC 2.0 with strict `getpeereid` authorization.
public final class DaemonServer: @unchecked Sendable {
    public static var defaultSocketPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".cache/agy-cu/daemon.sock")
    }

    public let socketPath: String
    public let profile: MCPToolProfile
    public let runtime: SharedRuntime
    public let startEventTapPerSession: Bool

    private let stateLock = NSLock()
    private var listenFd: Int32 = -1
    private var running = false
    private var clientFds: Set<Int32> = []
    private var acceptThread: Thread?
    private let readySem = DispatchSemaphore(value: 0)
    private var startError: String?

    public init(
        socketPath: String = DaemonServer.defaultSocketPath,
        profile: MCPToolProfile = .full,
        runtime: SharedRuntime = SharedRuntime(),
        startEventTapPerSession: Bool = false
    ) {
        self.socketPath = socketPath
        self.profile = profile
        self.runtime = runtime
        self.startEventTapPerSession = startEventTapPerSession
    }

    deinit {
        stop()
    }

    public func start() throws {
        stateLock.lock()
        if running {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        let parentDir = (socketPath as NSString).deletingLastPathComponent
        if !parentDir.isEmpty {
            var parentStat = stat()
            if Darwin.lstat(parentDir, &parentStat) == 0 && (parentStat.st_mode & S_IFMT) == S_IFLNK {
                throw CUError(.actionFailed, "Refusing symlinked daemon socket directory '\(parentDir)'.")
            }
            try FileManager.default.createDirectory(
                atPath: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = Darwin.chmod(parentDir, 0o700)
        }

        // Refuse symlinked socket path and probe stale socket before unlinking.
        var existingStat = stat()
        if Darwin.lstat(socketPath, &existingStat) == 0 {
            if (existingStat.st_mode & S_IFMT) == S_IFLNK {
                throw CUError(.actionFailed, "Refusing symlinked daemon socket '\(socketPath)'.")
            }
            if existingStat.st_uid != Darwin.getuid() {
                throw CUError(.actionFailed, "Existing daemon socket '\(socketPath)' is not owned by current user.")
            }
            if Self.canConnect(to: socketPath) {
                throw CUError(.actionFailed, "Another agy-cu daemon is already listening at '\(socketPath)'.")
            }
            _ = Darwin.unlink(socketPath)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw CUError(.actionFailed, "Failed to create AF_UNIX socket (errno=\(errno)).")
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(fd)
            throw CUError(.invalidParams, "Daemon socket path exceeds \(maxLen) bytes.")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: CChar.self, repeating: 0)
            pathBytes.withUnsafeBytes { src in
                rawBuf.copyMemory(from: src)
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, addrLen)
            }
        }
        guard bindRc == 0 else {
            let err = errno
            Darwin.close(fd)
            throw CUError(.actionFailed, "Failed to bind daemon socket '\(socketPath)' (errno=\(err)).")
        }
        _ = Darwin.chmod(socketPath, 0o600)

        guard Darwin.listen(fd, 32) == 0 else {
            let err = errno
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw CUError(.actionFailed, "Failed to listen on daemon socket '\(socketPath)' (errno=\(err)).")
        }

        stateLock.lock()
        self.listenFd = fd
        self.running = true
        stateLock.unlock()

        let t = Thread { [weak self] in
            self?.acceptLoop(listenFd: fd)
        }
        t.name = "agy-cu.daemon-accept"
        t.qualityOfService = .userInitiated
        self.acceptThread = t
        t.start()
        _ = readySem.wait(timeout: .now() + 0.5)
    }

    public func stop() {
        stateLock.lock()
        let wasRunning = running
        running = false
        let lfd = listenFd
        listenFd = -1
        let fds = Array(clientFds)
        clientFds.removeAll()
        stateLock.unlock()

        guard wasRunning || lfd >= 0 else { return }
        if lfd >= 0 {
            _ = Darwin.shutdown(lfd, SHUT_RDWR)
            _ = Darwin.close(lfd)
        }
        for cfd in fds {
            _ = Darwin.shutdown(cfd, SHUT_RDWR)
            _ = Darwin.close(cfd)
        }
        _ = Darwin.unlink(socketPath)
    }

    public func runUntilStopped() {
        while true {
            stateLock.lock()
            let alive = running
            stateLock.unlock()
            if !alive { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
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

            // Strict peer UID verification: reject any connection from another user.
            var euid: uid_t = 0
            var egid: gid_t = 0
            if Darwin.getpeereid(cfd, &euid, &egid) != 0 || euid != Darwin.getuid() {
                Darwin.close(cfd)
                continue
            }

            stateLock.lock()
            if !running {
                stateLock.unlock()
                Darwin.close(cfd)
                break
            }
            clientFds.insert(cfd)
            stateLock.unlock()

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.serveClient(fd: cfd)
            }
        }
    }

    private func serveClient(fd: Int32) {
        let clientId = "cli-\(fd)-\(UUID().uuidString.prefix(6))"
        let session = runtime.makeSession(clientId: clientId, startEventTap: startEventTapPerSession)
        let server = MCPServer(session: session, profile: profile)
        let writeLock = NSLock()
        let group = DispatchGroup()

        defer {
            group.wait()
            session.shutdownCleanup(closeEphemeralTabs: true)
            runtime.leases.releaseAll(clientId: clientId)
            stateLock.lock()
            clientFds.remove(fd)
            stateLock.unlock()
            _ = Darwin.close(fd)
        }

        func writeLine(_ line: String) {
            guard let data = (line + "\n").data(using: .utf8) else { return }
            writeLock.lock()
            defer { writeLock.unlock() }
            data.withUnsafeBytes { buf in
                var written = 0
                while written < buf.count {
                    let n = Darwin.write(fd, buf.baseAddress!.advanced(by: written), buf.count - written)
                    if n <= 0 { break }
                    written += n
                }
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

            while let nlIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<nlIndex]
                buffer.removeSubrange(buffer.startIndex...nlIndex)
                var str = String(decoding: lineData, as: UTF8.self)
                if str.hasSuffix("\r") { str.removeLast() }
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }

                group.enter()
                Task.detached(priority: .userInitiated) {
                    defer { group.leave() }
                    if let resp = await server.handleJSONLine(trimmed) {
                        writeLine(resp)
                    }
                }
            }
        }
    }

    public static func canConnect(to socketPath: String) -> Bool {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        guard let rc = try? connectSocket(fd: fd, socketPath: socketPath) else {
            return false
        }
        return rc == 0
    }

    public static func connectSocket(fd: Int32, socketPath: String) throws -> Int32 {
        var st = stat()
        guard Darwin.lstat(socketPath, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFSOCK,
              st.st_uid == Darwin.getuid() else {
            throw CUError(.actionFailed, "Daemon socket '\(socketPath)' missing, symlinked, or wrong owner.")
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            throw CUError(.invalidParams, "Daemon socket path exceeds \(maxLen) bytes.")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: CChar.self, repeating: 0)
            pathBytes.withUnsafeBytes { src in
                rawBuf.copyMemory(from: src)
            }
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, addrLen)
            }
        }
    }
}

/// Thin stdio <-> Unix-socket relay client for `agy-cu --connect` (supports `--autostart`).
public enum DaemonClient {
    public static func ensureDaemonRunning(
        socketPath: String = DaemonServer.defaultSocketPath,
        profile: MCPToolProfile = .full,
        executablePath: String = CommandLine.arguments[0],
        timeoutSec: Double = 2.0
    ) throws {
        if DaemonServer.canConnect(to: socketPath) { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = ["--daemon", "--socket", socketPath, "--profile", profile.rawValue]
        let devNull = FileHandle(forWritingAtPath: "/dev/null")
        proc.standardInput = FileHandle(forReadingAtPath: "/dev/null")
        proc.standardOutput = devNull
        proc.standardError = devNull
        try proc.run()

        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if DaemonServer.canConnect(to: socketPath) {
                return
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        throw CUError(.actionFailed, "Auto-started agy-cu daemon did not become reachable at '\(socketPath)' within \(timeoutSec)s.")
    }

    public static func relayStdio(
        socketPath: String = DaemonServer.defaultSocketPath,
        autostart: Bool = false,
        profile: MCPToolProfile = .full
    ) throws {
        if autostart && !DaemonServer.canConnect(to: socketPath) {
            try ensureDaemonRunning(socketPath: socketPath, profile: profile)
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw CUError(.actionFailed, "Failed to create client AF_UNIX socket.")
        }
        defer { _ = Darwin.close(fd) }
        let rc = try DaemonServer.connectSocket(fd: fd, socketPath: socketPath)
        guard rc == 0 else {
            throw CUError(.actionFailed, "Failed to connect to daemon socket '\(socketPath)' (errno=\(errno)).")
        }

        let readerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 16_384)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n <= 0 { break }
                let data = Data(bytes: buf, count: n)
                FileHandle.standardOutput.write(data)
                fflush(stdout)
            }
            readerDone.signal()
        }

        var inBuf = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = Darwin.read(STDIN_FILENO, &inBuf, inBuf.count)
            if n <= 0 { break }
            var written = 0
            while written < n {
                let w = inBuf.withUnsafeBytes { raw in
                    Darwin.write(fd, raw.baseAddress!.advanced(by: written), n - written)
                }
                if w <= 0 { break }
                written += w
            }
        }
        _ = Darwin.shutdown(fd, SHUT_WR)
        _ = readerDone.wait(timeout: .now() + 2.0)
    }
}
