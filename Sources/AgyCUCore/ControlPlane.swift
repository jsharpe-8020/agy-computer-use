import CryptoKit
import Darwin
import Foundation

/// Tri-state dispatch outcome modeled after NOCA's "Reconciliation Instead of Replay".
/// Tells callers deterministically whether a mutating action landed, was refused before dispatch,
/// or may have started before failing (requiring fresh observation rather than blind retry).
public enum DispatchStatus: String, Sendable {
    case dispatched = "dispatched"
    case notDispatched = "not_dispatched"
    case uncertain = "uncertain"

    /// Error codes guaranteed to have failed BEFORE emitting any side-effecting action.
    private static let preDispatchErrorCodes: Set<CUErrorCode> = [
        .invalidParams,
        .deniedApp,
        .outOfScope,
        .staleRef,
        .staleImage,
        .outOfBounds,
        .secretFieldBlocked,
        .needsHuman,
        .confirmRequired,
        .approvalInvalid,
        .windowChanged,
        .windowOccluded,
        .stateMismatch,
        .idempotencyConflict,
        .modalSheetOpen,
        .captureBusy,
        .stuckLoop,
        .ambiguousTarget,
        .needsPermission
    ]

    public static func classify(error: CUError?, mutationStarted: Bool) -> DispatchStatus {
        guard let error else { return .dispatched }
        if preDispatchErrorCodes.contains(error.code) {
            return .notDispatched
        }
        return mutationStarted ? .uncertain : .notDispatched
    }
}

/// Checks that a leaf app-owned directory or file path is not a symlink without rejecting
/// macOS system ancestor symlinks (e.g. `/var` -> `/private/var` or `/tmp` -> `/private/tmp`).
private func refuseLeafSymlink(_ path: String) throws {
    var st = stat()
    if Darwin.lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
        throw CUError(.actionFailed, "Refusing symlinked path '\(path)'.")
    }
}

/// Single-use, state-bound exact-call approval store (NOCA "Exact-Call Approvals").
/// Approves exactly `(tool, canonicalArgsHash, stateBinding)` with TTL and atomic `0600` persistence.
public final class ExactApprovalStore: @unchecked Sendable {
    public struct ApprovalRecord: Codable, Sendable {
        public let approvalId: String
        public let tool: String
        public let canonicalArgsHash: String
        public let stateBinding: String
        public let reason: String
        public let preview: String
        public let createdAt: Double
        public let expiresAt: Double
        public var approved: Bool
        public var approvedAt: Double?
        public var consumed: Bool

        public func toDict() -> [String: Any] {
            var dict: [String: Any] = [
                "approval_id": approvalId,
                "tool": tool,
                "canonical_args_hash": canonicalArgsHash,
                "state_binding": stateBinding,
                "reason": reason,
                "preview": preview,
                "created_at": createdAt,
                "expires_at": expiresAt,
                "approved": approved,
                "consumed": consumed
            ]
            if let approvedAt {
                dict["approved_at"] = approvedAt
            }
            return dict
        }
    }

    public static var defaultStorePath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".cache/agy-cu/approvals.json")
    }

    public let storePath: String?
    private let lock = NSLock()
    private var memoryRecords: [ApprovalRecord] = []

    public init(storePath: String? = ExactApprovalStore.defaultStorePath) {
        self.storePath = storePath
    }

    /// Serializes reads/writes both in-process (`NSLock`) and across processes (`flock(LOCK_EX)`)
    /// when backed by disk; runs in-memory only when `storePath == nil`.
    private func withFileLock<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let path = storePath else {
            return try body()
        }
        let dir = (path as NSString).deletingLastPathComponent
        if !dir.isEmpty {
            try refuseLeafSymlink(dir)
            try FileManager.default.createDirectory(
                atPath: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = Darwin.chmod(dir, 0o700)
        }
        let lockPath = "\(path).lock"
        try refuseLeafSymlink(lockPath)
        let lockFD = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lockFD >= 0 else {
            throw CUError(.approvalInvalid, "Failed to open approval lock '\(lockPath)' (errno=\(errno)).")
        }
        defer {
            _ = posixFlock(lockFD, LOCK_UN)
            _ = Darwin.close(lockFD)
        }
        guard posixFlock(lockFD, LOCK_EX) == 0 else {
            throw CUError(.approvalInvalid, "Failed to acquire approval lock '\(lockPath)' (errno=\(errno)).")
        }
        return try body()
    }

    /// Compute SHA-256 over canonical `(tool, args)` with `confirm_token` and `idempotency_key` stripped.
    public static func canonicalArgsHash(tool: String, args: [String: Any]) -> String {
        var filtered: [String: Any] = [:]
        for (k, v) in args where k != "confirm_token" && k != "idempotency_key" {
            filtered[k] = v
        }
        let payload: [String: Any] = [
            "tool": tool,
            "args": filtered
        ]
        let canonical = JSONCodec.stringify(payload)
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func loadRecordsLocked() throws -> [ApprovalRecord] {
        guard let storePath else {
            return memoryRecords
        }
        let dir = (storePath as NSString).deletingLastPathComponent
        if !dir.isEmpty {
            try refuseLeafSymlink(dir)
        }
        try refuseLeafSymlink(storePath)

        let fd = Darwin.open(storePath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 {
            if errno == ENOENT { return [] }
            throw CUError(.approvalInvalid, "Failed to open approval store '\(storePath)' (errno=\(errno)).")
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw CUError(.approvalInvalid, "Approval store '\(storePath)' is not a regular file.")
        }

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                data.append(buf, count: n)
            } else {
                break
            }
        }
        if data.isEmpty { return [] }
        guard let decoded = try? JSONDecoder().decode([ApprovalRecord].self, from: data) else {
            throw CUError(.approvalInvalid, "Approval store '\(storePath)' is corrupt; failing closed.")
        }
        return decoded
    }

    private func saveRecordsLocked(_ records: [ApprovalRecord]) throws {
        guard let storePath else {
            memoryRecords = records
            return
        }
        let dir = (storePath as NSString).deletingLastPathComponent
        if !dir.isEmpty {
            try refuseLeafSymlink(dir)
            try FileManager.default.createDirectory(
                atPath: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = Darwin.chmod(dir, 0o700)
        }
        try refuseLeafSymlink(storePath)

        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let data = try enc.encode(records)
        let tmpPath = "\(storePath).tmp.\(getpid()).\(UUID().uuidString.prefix(8))"
        let fd = Darwin.open(tmpPath, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw CUError(.actionFailed, "Failed to write approval temp file (errno=\(errno)).")
        }
        var writeOK = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n <= 0 {
                    writeOK = false
                    break
                }
                written += n
            }
        }
        _ = Darwin.fsync(fd)
        _ = Darwin.close(fd)
        guard writeOK else {
            _ = Darwin.unlink(tmpPath)
            throw CUError(.actionFailed, "Short write while persisting approval store.")
        }
        _ = Darwin.chmod(tmpPath, 0o600)
        guard Darwin.rename(tmpPath, storePath) == 0 else {
            let err = errno
            _ = Darwin.unlink(tmpPath)
            throw CUError(.actionFailed, "Failed to atomically replace approval store (errno=\(err)).")
        }
    }

    private static func generateApprovalId() -> String {
        var bytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return "apr_" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    public func issuePending(
        tool: String,
        args: [String: Any],
        stateBinding: String,
        reason: String,
        preview: String,
        ttlSec: Double = 300
    ) throws -> ApprovalRecord {
        let now = Date().timeIntervalSince1970
        let rec = ApprovalRecord(
            approvalId: Self.generateApprovalId(),
            tool: tool,
            canonicalArgsHash: Self.canonicalArgsHash(tool: tool, args: args),
            stateBinding: stateBinding,
            reason: reason,
            preview: preview,
            createdAt: now,
            expiresAt: now + ttlSec,
            approved: false,
            approvedAt: nil,
            consumed: false
        )
        return try withFileLock {
            var records = try loadRecordsLocked()
            records.removeAll { $0.expiresAt + 3600 < now }
            records.append(rec)
            try saveRecordsLocked(records)
            return rec
        }
    }

    public func approve(id: String) throws -> ApprovalRecord {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CUError(.approvalInvalid, "Approval ID cannot be empty.")
        }
        return try withFileLock {
            var records = try loadRecordsLocked()
            guard let idx = records.firstIndex(where: { $0.approvalId == trimmed }) else {
                throw CUError(.approvalInvalid, "Unknown approval_id '\(trimmed)'.")
            }
            if records[idx].consumed {
                throw CUError(.approvalInvalid, "Approval '\(trimmed)' was already consumed.")
            }
            let now = Date().timeIntervalSince1970
            if now > records[idx].expiresAt {
                throw CUError(.approvalInvalid, "Approval '\(trimmed)' has expired.")
            }
            records[idx].approved = true
            records[idx].approvedAt = now
            try saveRecordsLocked(records)
            return records[idx]
        }
    }

    public func listPending() -> [ApprovalRecord] {
        let now = Date().timeIntervalSince1970
        let records = (try? withFileLock { try loadRecordsLocked() }) ?? []
        return records.filter { !$0.consumed && now <= $0.expiresAt }
    }

    public func consumeIfValid(
        token: String,
        tool: String,
        args: [String: Any],
        stateBinding: String
    ) throws -> ApprovalRecord {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CUError(.approvalInvalid, "confirm_token cannot be empty.")
        }
        return try withFileLock {
            var records = try loadRecordsLocked()
            guard let idx = records.firstIndex(where: { $0.approvalId == trimmed }) else {
                throw CUError(.approvalInvalid, "Unknown confirm_token '\(trimmed)'.")
            }
            let rec = records[idx]
            if rec.consumed {
                throw CUError(.approvalInvalid, "Approval '\(trimmed)' was already consumed (single-use).")
            }
            let now = Date().timeIntervalSince1970
            if now > rec.expiresAt {
                throw CUError(.approvalInvalid, "Approval '\(trimmed)' has expired.")
            }
            if !rec.approved {
                throw CUError(
                    .approvalInvalid,
                    "Approval '\(trimmed)' has not been approved yet. Run: agy-cu --cli approve \(trimmed)",
                    details: ["approval_id": trimmed, "approval_command": "agy-cu --cli approve \(trimmed)"]
                )
            }
            if rec.tool != tool {
                throw CUError(.approvalInvalid, "Approval '\(trimmed)' was issued for tool '\(rec.tool)', not '\(tool)'.")
            }
            let actualHash = Self.canonicalArgsHash(tool: tool, args: args)
            if rec.canonicalArgsHash != actualHash {
                throw CUError(.approvalInvalid, "Approval '\(trimmed)' does not match the exact arguments supplied.")
            }
            if rec.stateBinding != stateBinding {
                throw CUError(
                    .approvalInvalid,
                    "Approval '\(trimmed)' state binding drifted since it was issued (screen or URL changed).",
                    details: ["expected_state_binding": rec.stateBinding, "actual_state_binding": stateBinding]
                )
            }
            records[idx].consumed = true
            try saveRecordsLocked(records)
            return records[idx]
        }
    }
}

/// Bounded in-memory idempotency ledger preventing double-dispatches and blind retries
/// after uncertain failures (NOCA "Reconciliation Instead of Replay").
public final class IdempotencyLedger: @unchecked Sendable {
    public enum ReserveOutcome {
        case acquired
        case replay(payload: [String: Any], isError: Bool, dispatchStatus: DispatchStatus)
        case uncertainDuplicate(String)
        case conflict(String)
    }

    private struct Entry {
        let key: String
        let tool: String
        let bodyHash: String
        var inFlight: Bool
        var payload: [String: Any]?
        var isError: Bool
        var dispatchStatus: DispatchStatus?
        var createdAt: Date
        var expiresAt: Date
    }

    public let capacity: Int
    public let ttlSec: TimeInterval
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var order: [String] = []

    public init(capacity: Int = 256, ttlSec: TimeInterval = 600) {
        self.capacity = max(1, capacity)
        self.ttlSec = max(0, ttlSec)
    }

    public func reserve(key: String, tool: String, args: [String: Any]) -> ReserveOutcome {
        let now = Date()
        let bodyHash = ExactApprovalStore.canonicalArgsHash(tool: tool, args: args)
        lock.lock()
        defer { lock.unlock() }
        pruneLocked(now: now)

        if let existing = entries[key] {
            if existing.tool != tool || existing.bodyHash != bodyHash {
                return .conflict("Idempotency key '\(key)' was already used for a different tool or argument payload.")
            }
            if existing.inFlight || existing.dispatchStatus == .uncertain {
                return .uncertainDuplicate(
                    "Idempotency key '\(key)' has an in-flight or uncertain prior dispatch. Observe fresh state before acting with a new key."
                )
            }
            if existing.dispatchStatus == .dispatched, let payload = existing.payload {
                return .replay(payload: payload, isError: existing.isError, dispatchStatus: .dispatched)
            }
            // Prior attempt settled as `.notDispatched` (e.g. CONFIRM_REQUIRED or WINDOW_OCCLUDED): allow clean retry.
            var updated = existing
            updated.inFlight = true
            updated.payload = nil
            updated.isError = false
            updated.dispatchStatus = nil
            updated.expiresAt = now.addingTimeInterval(ttlSec)
            entries[key] = updated
            return .acquired
        }

        if order.count >= capacity, let evicted = order.first {
            order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        entries[key] = Entry(
            key: key,
            tool: tool,
            bodyHash: bodyHash,
            inFlight: true,
            payload: nil,
            isError: false,
            dispatchStatus: nil,
            createdAt: now,
            expiresAt: now.addingTimeInterval(ttlSec)
        )
        order.append(key)
        return .acquired
    }

    public func settle(key: String, payload: [String: Any], isError: Bool, dispatchStatus: DispatchStatus) {
        let now = Date()
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[key] else { return }
        entry.inFlight = false
        entry.payload = payload
        entry.isError = isError
        entry.dispatchStatus = dispatchStatus
        entry.expiresAt = now.addingTimeInterval(ttlSec)
        entries[key] = entry
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        order.removeAll()
        lock.unlock()
    }

    private func pruneLocked(now: Date) {
        let expiredKeys = entries.compactMap { $0.value.expiresAt < now ? $0.key : nil }
        guard !expiredKeys.isEmpty else { return }
        let expiredSet = Set(expiredKeys)
        for k in expiredKeys { entries.removeValue(forKey: k) }
        order.removeAll { expiredSet.contains($0) }
    }
}

/// Bounded in-memory retention store for AX snapshots enabling zero-IPC progressive reads
/// (`search`, `expand`, `inspect`, `read_text`) with explicit 4-state field availability.
public final class RetainedAXStore: @unchecked Sendable {
    public struct RetainedEntry {
        public let snapshotId: String
        public let snapshot: AXSnapshot
        public let createdAt: Date
        public let expiresAt: Date
    }

    public let capacity: Int
    public let ttlSec: TimeInterval
    private let lock = NSLock()
    private var entries: [String: RetainedEntry] = [:]
    private var order: [String] = []

    public init(capacity: Int = 8, ttlSec: TimeInterval = 30.0) {
        self.capacity = max(1, capacity)
        self.ttlSec = max(0, ttlSec)
    }

    @discardableResult
    public func store(_ snapshot: AXSnapshot) -> String {
        let now = Date()
        let snapId = "snap_\(snapshot.epoch)_\(UUID().uuidString.prefix(8).lowercased())"
        let entry = RetainedEntry(
            snapshotId: snapId,
            snapshot: snapshot,
            createdAt: now,
            expiresAt: now.addingTimeInterval(ttlSec)
        )
        lock.lock()
        defer { lock.unlock() }
        pruneLocked(now: now)
        while order.count >= capacity, let oldest = order.first {
            order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
        entries[snapId] = entry
        order.append(snapId)
        return snapId
    }

    public func lookup(snapshotId: String?) -> RetainedEntry? {
        let now = Date()
        lock.lock()
        defer { lock.unlock() }
        pruneLocked(now: now)
        if let id = snapshotId?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            return entries[id]
        }
        guard let latestId = order.last else { return nil }
        return entries[latestId]
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        order.removeAll()
        lock.unlock()
    }

    private func pruneLocked(now: Date) {
        let expiredKeys = entries.compactMap { $0.value.expiresAt <= now ? $0.key : nil }
        guard !expiredKeys.isEmpty else { return }
        let expiredSet = Set(expiredKeys)
        for k in expiredKeys { entries.removeValue(forKey: k) }
        order.removeAll { expiredSet.contains($0) }
    }

    public static func search(
        in snap: AXSnapshot,
        query: String,
        roleFilter: String? = nil,
        offset: Int = 0,
        limit: Int = 20
    ) -> [String: Any] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rf = roleFilter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rfShort = rf.map { $0.hasPrefix("ax") ? String($0.dropFirst(2)) : $0 }
        let safeOffset = max(0, offset)
        let safeLimit = max(1, min(200, limit))

        var scored: [(rank: Int, node: AXNodeInfo)] = []
        for node in snap.nodes {
            if let rf, !rf.isEmpty, let rfShort {
                let nr = node.role.lowercased()
                let nrShort = nr.hasPrefix("ax") ? String(nr.dropFirst(2)) : nr
                if nr != rf && nrShort != rfShort { continue }
            }
            if q.isEmpty {
                scored.append((rank: 3, node: node))
                continue
            }
            let best = node.bestLabel.lowercased()
            let title = node.title.lowercased()
            let desc = node.descriptionText.lowercased()
            let val = node.isSecret ? "" : node.valueText.lowercased()
            let role = node.role.lowercased()
            let subrole = (node.subrole ?? "").lowercased()
            let path = node.pathTag.lowercased()

            let rank: Int?
            if best == q || title == q || desc == q {
                rank = 0
            } else if best.hasPrefix(q) || title.hasPrefix(q) || desc.hasPrefix(q) {
                rank = 1
            } else if title.contains(q) || desc.contains(q) || val.contains(q) || role.contains(q) || subrole.contains(q) || path.contains(q) {
                rank = 2
            } else {
                rank = nil
            }
            if let rank {
                scored.append((rank: rank, node: node))
            }
        }
        scored.sort {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            return $0.node.pathTag < $1.node.pathTag
        }

        let total = scored.count
        let pageSlice: [(rank: Int, node: AXNodeInfo)] = safeOffset < total
            ? Array(scored[safeOffset..<min(total, safeOffset + safeLimit)])
            : []

        let refByPath = Dictionary(snap.nodes.map { ($0.pathTag, $0.ref) }, uniquingKeysWith: { first, _ in first })
        let matches: [[String: Any]] = pageSlice.map { item in
            let ancestors = ancestorPaths(for: item.node.pathTag)
            let ancestorRefs = ancestors.compactMap { refByPath[$0] }
            var dict = item.node.toDict()
            dict["compact"] = item.node.compactLine
            dict["match_rank"] = item.rank
            dict["ancestor_paths"] = ancestors
            dict["ancestor_refs"] = ancestorRefs
            return dict
        }

        return [
            "query": query,
            "role_filter": roleFilter ?? "",
            "matches": matches,
            "total_matches": total,
            "offset": safeOffset,
            "limit": safeLimit,
            "complete": (safeOffset + pageSlice.count) >= total
        ]
    }

    public static func expand(
        in snap: AXSnapshot,
        ref: String,
        depth: Int = 2,
        limit: Int = 100
    ) throws -> [String: Any] {
        guard let root = snap.nodes.first(where: { $0.ref == ref }) else {
            throw CUError(.staleRef, "Unknown ref '\(ref)' in retained snapshot epoch \(snap.epoch).")
        }
        let maxDepth = max(1, min(10, depth))
        let safeLimit = max(1, min(200, limit))
        let prefix = root.pathTag + "."
        let rootSegments = root.pathTag.split(separator: ".").count

        var descendants: [[String: Any]] = []
        var totalDescendants = 0
        for node in snap.nodes where node.pathTag.hasPrefix(prefix) {
            let segs = node.pathTag.split(separator: ".").count
            let relDepth = segs - rootSegments
            if relDepth >= 1 && relDepth <= maxDepth {
                totalDescendants += 1
                if descendants.count < safeLimit {
                    var d = node.toDict()
                    d["compact"] = node.compactLine
                    d["relative_depth"] = relDepth
                    descendants.append(d)
                }
            }
        }
        return [
            "root_ref": root.ref,
            "root_path": root.pathTag,
            "depth": maxDepth,
            "children": descendants,
            "count": descendants.count,
            "total_descendants": totalDescendants,
            "truncated": totalDescendants > descendants.count
        ]
    }

    public static func inspect(in snap: AXSnapshot, ref: String) throws -> [String: Any] {
        guard let node = snap.nodes.first(where: { $0.ref == ref }) else {
            throw CUError(.staleRef, "Unknown ref '\(ref)' in retained snapshot epoch \(snap.epoch).")
        }
        let availability: [String: String] = [
            "title": node.title.isEmpty ? FieldAvailability.notSupported.rawValue : FieldAvailability.present.rawValue,
            "description": node.descriptionText.isEmpty ? FieldAvailability.notSupported.rawValue : FieldAvailability.present.rawValue,
            "value": node.valueAvailability.rawValue,
            "shortcut": node.isSecret
                ? FieldAvailability.redacted.rawValue
                : (node.shortcut.isEmpty ? FieldAvailability.notSupported.rawValue : FieldAvailability.present.rawValue),
            "actions": node.actions.isEmpty ? FieldAvailability.notSupported.rawValue : FieldAvailability.present.rawValue
        ]
        var dict = node.toDict()
        dict["compact"] = node.compactLine
        dict["field_availability"] = availability
        return [
            "node": dict,
            "field_availability": availability
        ]
    }

    public static func readText(
        in snap: AXSnapshot,
        ref: String,
        offset: Int = 0,
        length: Int = 4096
    ) throws -> [String: Any] {
        guard let node = snap.nodes.first(where: { $0.ref == ref }) else {
            throw CUError(.staleRef, "Unknown ref '\(ref)' in retained snapshot epoch \(snap.epoch).")
        }
        if node.isSecret {
            throw CUError(.secretFieldBlocked, "Refusing to read text from secret/password element \(node.ref) (\(node.bestLabel)).")
        }
        let sourceText: String
        if !node.valueText.isEmpty {
            sourceText = node.valueText
        } else if !node.title.isEmpty {
            sourceText = node.title
        } else {
            sourceText = node.descriptionText
        }
        let safeOffset = max(0, offset)
        let safeLength = max(1, min(65_536, length))
        let totalLen = sourceText.count
        let slice: String
        let eof: Bool
        if safeOffset >= totalLen {
            slice = ""
            eof = true
        } else {
            let startIdx = sourceText.index(sourceText.startIndex, offsetBy: safeOffset)
            let endOffset = min(totalLen, safeOffset + safeLength)
            let endIdx = sourceText.index(sourceText.startIndex, offsetBy: endOffset)
            slice = String(sourceText[startIdx..<endIdx])
            eof = endOffset >= totalLen
        }
        return [
            "ref": node.ref,
            "text": slice,
            "offset": safeOffset,
            "length": slice.count,
            "total_length": totalLen,
            "eof": eof,
            "value_status": node.valueAvailability.rawValue
        ]
    }

    private static func ancestorPaths(for pathTag: String) -> [String] {
        let parts = pathTag.split(separator: ".").map(String.init)
        guard parts.count > 1 else { return [] }
        var out: [String] = []
        var cur = parts[0]
        out.append(cur)
        for i in 1..<(parts.count - 1) {
            cur += ".\(parts[i])"
            out.append(cur)
        }
        return out
    }
}
