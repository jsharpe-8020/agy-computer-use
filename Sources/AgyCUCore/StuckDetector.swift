import Foundation

/// Thread-safe server-side loop detector inspired by OpenHands' StuckDetector.
/// Catches repeated no-op actions, repeated identical errors, and A↔B state ping-pongs
/// in 0 model tokens before runaway LLM loops burn time or quota.
public final class StuckDetector: @unchecked Sendable {
    public struct Event: Sendable {
        public let tool: String
        public let targetKey: String
        public let preStateHash: String
        public let postStateHash: String
        public let errorCode: String?
    }

    public enum Verdict: Sendable {
        case ok
        case warn(reason: String, count: Int, hint: String)
        case block(reason: String, count: Int, hint: String)
    }

    public let capacity: Int
    public let warnThreshold: Int
    public let blockThreshold: Int
    public let deadEndStorePath: String?

    private let lock = NSLock()
    private var ring: [Event] = []
    private var deadEnds: [String: (reason: String, expiresAt: Date)] = [:]

    public static var defaultDeadEndPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".cache/agy-cu/dead_ends.json")
    }

    public init(
        capacity: Int = 16,
        warnThreshold: Int = 3,
        blockThreshold: Int? = nil,
        deadEndStorePath: String? = nil
    ) {
        self.capacity = max(6, capacity)
        self.warnThreshold = max(2, warnThreshold)
        self.deadEndStorePath = deadEndStorePath
        if let blockThreshold {
            self.blockThreshold = blockThreshold
        } else if let raw = ProcessInfo.processInfo.environment["AGY_CU_STUCK_LIMIT"],
                  let parsed = Int(raw) {
            self.blockThreshold = parsed
        } else {
            self.blockThreshold = 4
        }
        if let path = deadEndStorePath {
            loadDeadEnds(from: path)
        }
    }

    public static func deadEndKey(bundleId: String, stateHash: String, tool: String, targetKey: String) -> String {
        "\(bundleId.lowercased())::\(stateHash)::\(tool)::\(targetKey)"
    }

    /// Persist a blocked dead end (24h TTL) so future sessions skip known-broken selectors.
    public func recordDeadEnd(bundleId: String, stateHash: String, tool: String, targetKey: String, reason: String) {
        guard !bundleId.isEmpty, !stateHash.isEmpty else { return }
        let key = Self.deadEndKey(bundleId: bundleId, stateHash: stateHash, tool: tool, targetKey: targetKey)
        let expiry = Date().addingTimeInterval(86_400)
        lock.lock()
        deadEnds[key] = (reason: reason, expiresAt: expiry)
        persistDeadEndsLocked()
        lock.unlock()
    }

    public func lookupDeadEnd(bundleId: String, stateHash: String, tool: String, targetKey: String) -> String? {
        let key = Self.deadEndKey(bundleId: bundleId, stateHash: stateHash, tool: tool, targetKey: targetKey)
        let now = Date()
        lock.lock()
        defer { lock.unlock() }
        guard let entry = deadEnds[key] else { return nil }
        if entry.expiresAt < now {
            deadEnds.removeValue(forKey: key)
            return nil
        }
        return entry.reason
    }

    public func clearDeadEnd(bundleId: String, stateHash: String, tool: String, targetKey: String) {
        let key = Self.deadEndKey(bundleId: bundleId, stateHash: stateHash, tool: tool, targetKey: targetKey)
        lock.lock()
        if deadEnds.removeValue(forKey: key) != nil {
            persistDeadEndsLocked()
        }
        lock.unlock()
    }

    private func loadDeadEnds(from path: String) {
        guard let data = FileManager.default.contents(atPath: path),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else { return }
        let now = Date().timeIntervalSince1970
        for (k, v) in raw {
            if let reason = v["reason"] as? String,
               let exp = v["expires_at"] as? Double, exp > now {
                deadEnds[k] = (reason: reason, expiresAt: Date(timeIntervalSince1970: exp))
            }
        }
    }

    private func persistDeadEndsLocked() {
        guard let path = deadEndStorePath else { return }
        let parent = (path as NSString).deletingLastPathComponent
        if !parent.isEmpty {
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var dict: [String: [String: Any]] = [:]
        let now = Date()
        for (k, v) in deadEnds where v.expiresAt > now {
            dict[k] = ["reason": v.reason, "expires_at": v.expiresAt.timeIntervalSince1970]
        }
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: path), options: [.atomic])
            _ = Darwin.chmod(path, 0o600)
        }
    }

    public func reset() {
        lock.lock()
        ring.removeAll()
        lock.unlock()
    }

    public func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return ring.count
    }

    /// Record a completed mutating or failing tool call and evaluate loop patterns.
    public func record(
        tool: String,
        targetKey: String,
        preStateHash: String,
        postStateHash: String,
        errorCode: String? = nil
    ) -> Verdict {
        guard blockThreshold != 0 else { return .ok }
        let ev = Event(
            tool: tool,
            targetKey: targetKey,
            preStateHash: preStateHash,
            postStateHash: postStateHash,
            errorCode: errorCode
        )

        lock.lock()
        ring.append(ev)
        if ring.count > capacity {
            ring.removeFirst(ring.count - capacity)
        }
        let snapshot = ring
        lock.unlock()

        return evaluate(snapshot)
    }

    private func evaluate(_ events: [Event]) -> Verdict {
        guard let last = events.last else { return .ok }

        // 1. Repeated identical error on the same tool+target
        if let err = last.errorCode, !err.isEmpty {
            var streak = 0
            for ev in events.reversed() {
                if ev.tool == last.tool && ev.targetKey == last.targetKey && ev.errorCode == err {
                    streak += 1
                } else {
                    break
                }
            }
            if streak >= blockThreshold {
                return .block(
                    reason: "repeat_error",
                    count: streak,
                    hint: "Repeated error '\(err)' \(streak)x on \(last.tool)(\(last.targetKey)). Re-observe via cu_observe, switch to ax_action/cu_chrome, or call cu_scope to refresh state."
                )
            }
            if streak >= warnThreshold {
                return .warn(
                    reason: "repeat_error",
                    count: streak,
                    hint: "Error '\(err)' repeated \(streak)x on \(last.tool)(\(last.targetKey)). Consider inspecting current state before retrying."
                )
            }
            return .ok
        }

        // 2. Repeated no-op mutation (preStateHash == postStateHash, non-empty)
        if !last.preStateHash.isEmpty && last.preStateHash == last.postStateHash {
            var streak = 0
            for ev in events.reversed() {
                if ev.errorCode == nil &&
                   ev.tool == last.tool &&
                   ev.targetKey == last.targetKey &&
                   !ev.preStateHash.isEmpty &&
                   ev.preStateHash == last.preStateHash &&
                   ev.postStateHash == last.postStateHash {
                    streak += 1
                } else {
                    break
                }
            }
            if streak >= blockThreshold {
                return .block(
                    reason: "repeat_noop",
                    count: streak,
                    hint: "No-op loop: \(last.tool)(\(last.targetKey)) left UI state_hash '\(last.preStateHash.prefix(12))' unchanged \(streak)x. Try a different target, ax_action, relative coordinate, or cu_chrome."
                )
            }
            if streak >= warnThreshold {
                return .warn(
                    reason: "repeat_noop",
                    count: streak,
                    hint: "\(last.tool)(\(last.targetKey)) produced no state_hash change \(streak)x."
                )
            }
        }

        // 3. Alternating A <-> B ping-pong across 6 consecutive successful mutations
        if events.count >= 6 {
            let tail = Array(events.suffix(6))
            if tail.allSatisfy({ $0.errorCode == nil && !$0.preStateHash.isEmpty && !$0.postStateHash.isEmpty }) {
                let sA = tail[0].postStateHash
                let sB = tail[1].postStateHash
                if sA != sB &&
                   tail[0].preStateHash == sB && tail[0].postStateHash == sA &&
                   tail[1].preStateHash == sA && tail[1].postStateHash == sB &&
                   tail[2].preStateHash == sB && tail[2].postStateHash == sA &&
                   tail[3].preStateHash == sA && tail[3].postStateHash == sB &&
                   tail[4].preStateHash == sB && tail[4].postStateHash == sA &&
                   tail[5].preStateHash == sA && tail[5].postStateHash == sB {
                    return .block(
                        reason: "ping_pong",
                        count: 6,
                        hint: "Detected alternating state ping-pong (\(sA.prefix(8)) <-> \(sB.prefix(8))) across 6 actions. Pause and re-plan with cu_observe or cu_chrome."
                    )
                }
            }
        }

        return .ok
    }
}
