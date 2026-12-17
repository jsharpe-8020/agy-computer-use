import Darwin
import Foundation

/// Semantic locator inside `cu_run` micro-programs (role + label + contains + pathHint).
public struct StepTargetSpec: Codable, Sendable {
    public var role: String?
    public var label: String?
    public var contains: String?
    public var pathHint: String?

    enum CodingKeys: String, CodingKey {
        case role
        case label
        case contains
        case pathHint = "path_hint"
    }

    public init(role: String? = nil, label: String? = nil, contains: String? = nil, pathHint: String? = nil) {
        self.role = role
        self.label = label
        self.contains = contains
        self.pathHint = pathHint
    }
}

/// Post-step invariant predicate checked locally before advancing to the next step.
public struct StepExpectSpec: Codable, Sendable {
    public var text: String?
    public var valueEquals: String?
    public var refExists: String?
    public var refGone: String?
    public var titleContains: String?
    public var timeoutMs: Int?

    enum CodingKeys: String, CodingKey {
        case text
        case valueEquals = "value_equals"
        case refExists = "ref_exists"
        case refGone = "ref_gone"
        case titleContains = "title_contains"
        case timeoutMs = "timeout_ms"
    }

    public init(
        text: String? = nil,
        valueEquals: String? = nil,
        refExists: String? = nil,
        refGone: String? = nil,
        titleContains: String? = nil,
        timeoutMs: Int? = nil
    ) {
        self.text = text
        self.valueEquals = valueEquals
        self.refExists = refExists
        self.refGone = refGone
        self.titleContains = titleContains
        self.timeoutMs = timeoutMs
    }
}

/// One declarative step inside a `cu_run` micro-program.
public struct CompiledStep: Codable, Sendable {
    public var action: String
    public var ref: String?
    public var target: StepTargetSpec?
    public var imageId: String?
    public var x: Double?
    public var y: Double?
    public var button: String?
    public var count: Int?
    public var mods: [String]?
    public var preferAX: Bool?
    public var text: String?
    public var mode: String?
    public var clearFirst: Bool?
    public var combo: String?
    public var `repeat`: Int?
    public var dx: Int?
    public var dy: Int?
    public var expect: StepExpectSpec?

    enum CodingKeys: String, CodingKey {
        case action, ref, target
        case imageId = "image_id"
        case x, y, button, count, mods
        case preferAX = "prefer_ax"
        case text, mode
        case clearFirst = "clear_first"
        case combo, `repeat`, dx, dy, expect
    }

    public init(
        action: String,
        ref: String? = nil,
        target: StepTargetSpec? = nil,
        imageId: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        button: String? = nil,
        count: Int? = nil,
        mods: [String]? = nil,
        preferAX: Bool? = nil,
        text: String? = nil,
        mode: String? = nil,
        clearFirst: Bool? = nil,
        combo: String? = nil,
        repeatCount: Int? = nil,
        dx: Int? = nil,
        dy: Int? = nil,
        expect: StepExpectSpec? = nil
    ) {
        self.action = action
        self.ref = ref
        self.target = target
        self.imageId = imageId
        self.x = x
        self.y = y
        self.button = button
        self.count = count
        self.mods = mods
        self.preferAX = preferAX
        self.text = text
        self.mode = mode
        self.clearFirst = clearFirst
        self.combo = combo
        self.repeat = repeatCount
        self.dx = dx
        self.dy = dy
        self.expect = expect
    }
}

/// Cached verified `cu_run` program keyed by `(bundleId, stateHash, goal)`.
public struct CachedPlanEntry: Codable, Sendable {
    public let bundleId: String
    public let stateHash: String
    public let goal: String
    public var steps: [CompiledStep]
    public var successes: Int
    public var failures: Int
    public var demoted: Bool
    public var lastFailureReason: String?
    public var updatedAt: Date

    public var key: String {
        "\(bundleId.lowercased())::\(stateHash)::\(goal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }
}

/// Speculative verifiable plan cache: amortizes repeat workflows to 0 LLM round-trips
/// and demotes (rather than silently deleting) entries on predicate divergence.
public final class PlanCache: @unchecked Sendable {
    public static let defaultCachePath = (NSHomeDirectory() as NSString)
        .appendingPathComponent(".cache/agy-cu/plan_cache.json")

    private let lock = NSLock()
    private let filePath: String?
    private var entries: [String: CachedPlanEntry] = [:]

    public init(filePath: String? = nil) {
        self.filePath = filePath
        if let path = filePath,
           let data = FileManager.default.contents(atPath: path),
           let decoded = try? JSONDecoder().decode([String: CachedPlanEntry].self, from: data) {
            self.entries = decoded
        }
    }

    public static func makeKey(bundleId: String, stateHash: String, goal: String) -> String {
        "\(bundleId.lowercased())::\(stateHash)::\(goal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }

    /// Return a non-demoted cached plan if `(bundleId, stateHash, goal)` matches exactly.
    public func lookup(bundleId: String, stateHash: String, goal: String) -> CachedPlanEntry? {
        let key = PlanCache.makeKey(bundleId: bundleId, stateHash: stateHash, goal: goal)
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key], !entry.demoted else {
            return nil
        }
        return entry
    }

    /// Inspect raw entry (including demoted entries) for diagnostics and testing.
    public func inspectEntry(bundleId: String, stateHash: String, goal: String) -> CachedPlanEntry? {
        let key = PlanCache.makeKey(bundleId: bundleId, stateHash: stateHash, goal: goal)
        lock.lock()
        defer { lock.unlock() }
        return entries[key]
    }

    /// Store or promote a verified compiled micro-program.
    /// A previously demoted entry is only re-promoted if the program includes verified `expect` predicates.
    public func recordSuccess(bundleId: String, stateHash: String, goal: String, steps: [CompiledStep]) {
        let cleanGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanGoal.isEmpty, !steps.isEmpty else { return }
        let key = PlanCache.makeKey(bundleId: bundleId, stateHash: stateHash, goal: cleanGoal)
        let hasPostcondition = steps.contains { $0.expect != nil }

        lock.lock()
        if var existing = entries[key] {
            if existing.demoted && !hasPostcondition {
                // Keep demoted until a verified postcondition run proves the plan is healthy again
                lock.unlock()
                return
            }
            existing.steps = steps
            existing.successes += 1
            existing.demoted = false
            existing.lastFailureReason = nil
            existing.updatedAt = Date()
            entries[key] = existing
        } else {
            entries[key] = CachedPlanEntry(
                bundleId: bundleId,
                stateHash: stateHash,
                goal: cleanGoal,
                steps: steps,
                successes: 1,
                failures: 0,
                demoted: false,
                lastFailureReason: nil,
                updatedAt: Date()
            )
        }
        persistLocked()
        lock.unlock()
    }

    /// Demote (do not delete) a cached plan when a replay diverges on a post-step predicate.
    public func demote(bundleId: String, stateHash: String, goal: String, reason: String) {
        let key = PlanCache.makeKey(bundleId: bundleId, stateHash: stateHash, goal: goal)
        lock.lock()
        if var existing = entries[key] {
            existing.failures += 1
            existing.demoted = true
            existing.lastFailureReason = reason
            existing.updatedAt = Date()
            entries[key] = existing
            persistLocked()
        }
        lock.unlock()
    }

    public func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    private func persistLocked() {
        guard let path = filePath else { return }
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: URL(fileURLWithPath: path), options: [.atomic])
            _ = Darwin.chmod(path, 0o600)
        }
    }
}
