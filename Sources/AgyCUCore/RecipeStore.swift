import Darwin
import Foundation

/// Verified, parameterized cross-session recipe (inspired by goose Recipes & hermes-agent skills).
/// Stored at `~/.cache/agy-cu/recipes/<bundleId>/<slug>.json` (`0o700` dir, `0o600` file, `O_NOFOLLOW`).
public struct StoredRecipe: Codable, Sendable {
    public let name: String
    public let bundleId: String
    public let kind: String // "cu_run" or "cu_script"
    public var description: String
    public var params: [String]
    public var steps: [CompiledStep]?
    public var code: String?
    public var successes: Int
    public var failures: Int
    public var demoted: Bool
    public var lastFailureReason: String?
    public var updatedAt: Date

    public init(
        name: String,
        bundleId: String,
        kind: String = "cu_run",
        description: String = "",
        params: [String] = [],
        steps: [CompiledStep]? = nil,
        code: String? = nil,
        successes: Int = 1,
        failures: Int = 0,
        demoted: Bool = false,
        lastFailureReason: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.name = name
        self.bundleId = bundleId
        self.kind = kind
        self.description = description
        self.params = params
        self.steps = steps
        self.code = code
        self.successes = successes
        self.failures = failures
        self.demoted = demoted
        self.lastFailureReason = lastFailureReason
        self.updatedAt = updatedAt
    }

    public func toSummaryDict() -> [String: Any] {
        var d: [String: Any] = [
            "name": name,
            "bundle_id": bundleId,
            "kind": kind,
            "description": description,
            "params": params,
            "successes": successes,
            "failures": failures,
            "demoted": demoted
        ]
        if let reason = lastFailureReason { d["last_failure_reason"] = reason }
        return d
    }
}

/// Persistent store for verified parameterized UI recipes with safe `{{param}}` rendering
/// and automatic demotion on `PREDICATE_FAILED` or runtime failure.
public final class RecipeStore: @unchecked Sendable {
    public static var defaultDir: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".cache/agy-cu/recipes")
    }

    public let rootDir: String
    private let lock = NSLock()

    public init(rootDir: String = RecipeStore.defaultDir) {
        self.rootDir = rootDir
    }

    private static func fnv1aHex(_ raw: String) -> String {
        var hash: UInt32 = 2166136261
        for b in raw.utf8 {
            hash ^= UInt32(b)
            hash = hash &* 16777619
        }
        return String(format: "%08x", hash)
    }

    private static func slugify(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let replaced = lower.replacingOccurrences(of: "[^a-z0-9._-]+", with: "-", options: .regularExpression)
        let trimmed = replaced.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        let base = trimmed.isEmpty ? "recipe" : String(trimmed.prefix(55))
        return "\(base)-\(fnv1aHex(lower))"
    }

    private func recipePath(bundleId: String, name: String) -> String {
        let bDir = (rootDir as NSString).appendingPathComponent(Self.slugify(bundleId))
        return (bDir as NSString).appendingPathComponent("\(Self.slugify(name)).json")
    }

    private func ensureDir(_ dir: String) throws {
        var st = stat()
        if Darwin.lstat(dir, &st) == 0 {
            let mode = st.st_mode & S_IFMT
            if mode == S_IFLNK || mode != S_IFDIR {
                throw CUError(.actionFailed, "Refusing to write recipes through symlink or non-directory at '\(dir)'.")
            }
            _ = Darwin.chmod(dir, 0o700)
            return
        }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if Darwin.lstat(dir, &st) != 0 || (st.st_mode & S_IFMT) != S_IFDIR {
            throw CUError(.actionFailed, "Failed to verify safe recipe directory at '\(dir)'.")
        }
        _ = Darwin.chmod(dir, 0o700)
    }

    public func save(_ recipe: StoredRecipe) throws {
        lock.lock()
        defer { lock.unlock() }
        let path = recipePath(bundleId: recipe.bundleId, name: recipe.name)
        let parent = (path as NSString).deletingLastPathComponent
        try ensureDir(rootDir)
        try ensureDir(parent)
        let data = try JSONEncoder().encode(recipe)
        let fd = Darwin.open(path, O_CREAT | O_WRONLY | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw CUError(.actionFailed, "Failed to write recipe '\(recipe.name)' (errno=\(errno)).")
        }
        defer { _ = Darwin.close(fd) }
        data.withUnsafeBytes { buf in
            var written = 0
            while written < buf.count {
                let n = Darwin.write(fd, buf.baseAddress!.advanced(by: written), buf.count - written)
                if n <= 0 { break }
                written += n
            }
        }
    }

    public func load(bundleId: String, name: String) -> StoredRecipe? {
        lock.lock()
        defer { lock.unlock() }
        let path = recipePath(bundleId: bundleId, name: name)
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(StoredRecipe.self, from: data)
    }

    public func list(bundleId: String? = nil) -> [StoredRecipe] {
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        guard let subdirs = try? fm.contentsOfDirectory(atPath: rootDir) else { return [] }
        let targetSlug = bundleId.map { Self.slugify($0) }
        var out: [StoredRecipe] = []
        for sub in subdirs.sorted() {
            if let ts = targetSlug, sub != ts { continue }
            let subPath = (rootDir as NSString).appendingPathComponent(sub)
            guard let files = try? fm.contentsOfDirectory(atPath: subPath) else { continue }
            for f in files.sorted() where f.hasSuffix(".json") {
                let full = (subPath as NSString).appendingPathComponent(f)
                if let data = fm.contents(atPath: full),
                   let r = try? JSONDecoder().decode(StoredRecipe.self, from: data) {
                    out.append(r)
                }
            }
        }
        return out
    }

    public func recordSuccess(bundleId: String, name: String) {
        guard var recipe = load(bundleId: bundleId, name: name) else { return }
        recipe.successes += 1
        recipe.demoted = false
        recipe.lastFailureReason = nil
        recipe.updatedAt = Date()
        try? save(recipe)
    }

    public func demote(bundleId: String, name: String, reason: String) {
        guard var recipe = load(bundleId: bundleId, name: name) else { return }
        recipe.failures += 1
        recipe.demoted = true
        recipe.lastFailureReason = reason
        recipe.updatedAt = Date()
        try? save(recipe)
    }

    private static let placeholderRegex = try? NSRegularExpression(pattern: "\\{\\{([^{}]+)\\}\\}")

    /// Single-pass `{{param}}` substitution strictly inside safe string fields of `CompiledStep`.
    /// Never re-scans substituted values (prevents double-substitution injection).
    public static func renderSteps(_ steps: [CompiledStep], params: [String: String]) -> [CompiledStep] {
        func subst(_ raw: String?) -> String? {
            guard let s = raw, !params.isEmpty, let rx = placeholderRegex else { return raw }
            let ns = s as NSString
            let matches = rx.matches(in: s, options: [], range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { return s }
            var out = ""
            var cursor = 0
            for m in matches {
                if m.range.location > cursor {
                    out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                }
                let key = ns.substring(with: m.range(at: 1))
                if let val = params[key] {
                    out += val
                } else {
                    out += ns.substring(with: m.range)
                }
                cursor = m.range.location + m.range.length
            }
            if cursor < ns.length {
                out += ns.substring(with: NSRange(location: cursor, length: ns.length - cursor))
            }
            return out
        }
        return steps.map { step in
            var copy = step
            copy.text = subst(step.text)
            if var t = step.target {
                t.label = subst(t.label)
                t.contains = subst(t.contains)
                copy.target = t
            }
            if var ex = step.expect {
                ex.text = subst(ex.text)
                ex.valueEquals = subst(ex.valueEquals)
                ex.titleContains = subst(ex.titleContains)
                copy.expect = ex
            }
            return copy
        }
    }

    /// Wrap a JS recipe with a JSON-encoded `globalThis.params` binding (never raw string interpolation).
    public static func renderScriptCode(_ code: String, params: [String: Any]) -> String {
        let json = JSONCodec.stringify(params, pretty: false)
        return "globalThis.params = \(json);\n\(code)"
    }
}
