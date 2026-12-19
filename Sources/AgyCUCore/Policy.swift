import AppKit
import Darwin
import Foundation

@_silgen_name("proc_pidpath")
private func agy_proc_pidpath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer, _ buffersize: UInt32) -> Int32

/// Policy decision tier for scoped rules (inspired by `google-gemini/gemini-cli`).
public enum PolicyDecision: String, Codable, Sendable {
    case allow
    case ask
    case deny
}

/// Optional rule scoping `allow` / `ask` / `deny` by bundle ID, domain, action, or risk tier.
/// Immutable hard-denylist blocks ALWAYS supersede any `allow` rule.
public struct PolicyRule: Codable, Sendable {
    public var bundleId: String?
    public var domain: String?
    public var action: String?
    public var riskTier: String?
    public var decision: PolicyDecision
    public var reason: String?

    public init(
        bundleId: String? = nil,
        domain: String? = nil,
        action: String? = nil,
        riskTier: String? = nil,
        decision: PolicyDecision,
        reason: String? = nil
    ) {
        self.bundleId = bundleId
        self.domain = domain
        self.action = action
        self.riskTier = riskTier
        self.decision = decision
        self.reason = reason
    }
}

/// User-optional policy file loaded from `~/.config/agy-cu/policy.json`.
public struct UserPolicyConfig: Codable, Sendable {
    public var allowedBundleIds: [String]?
    public var extraDeniedBundleIds: [String]?
    public var rules: [PolicyRule]?

    public init(allowedBundleIds: [String]? = nil, extraDeniedBundleIds: [String]? = nil, rules: [PolicyRule]? = nil) {
        self.allowedBundleIds = allowedBundleIds
        self.extraDeniedBundleIds = extraDeniedBundleIds
        self.rules = rules
    }
}

/// Non-overridable safety policy enforced before every target lookup, observation, and actuation.
public final class SecurityPolicy: @unchecked Sendable {
    public static let defaultPolicyPath = (NSHomeDirectory() as NSString)
        .appendingPathComponent(".config/agy-cu/policy.json")

    /// Host & terminal subset of `hardDeniedBundleIds` (blocked to prevent self-control and shell escape).
    private static let hostOrTerminalBundleIds: Set<String> = [
        "com.superlogical.rex",
        "com.google.antigravity",
        "com.anthropic.claudefordesktop",
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "dev.warp.warp-stable",
        "dev.warp.warp",
        "com.mitchellh.ghostty",
        "org.alacritty",
        "io.alacritty",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "org.tabby",
        "com.apple.screensharing"
    ]

    /// Hard-denied bundle IDs (cannot be overridden by policy.json or model arguments).
    public static let hardDeniedBundleIds: Set<String> = [
        // Host & terminals (prevents self-modification / shell escape)
        "com.superlogical.rex",
        "com.google.antigravity",
        "com.anthropic.claudefordesktop",
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "dev.warp.warp-stable",
        "dev.warp.warp",
        "com.mitchellh.ghostty",
        "org.alacritty",
        "io.alacritty",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "org.tabby",
        "com.apple.screensharing",
        // Automation & scripting hosts
        "com.apple.scripteditor2",
        "com.apple.automator",
        "com.apple.shortcuts",
        "com.apple.shortcuts.events",
        // Credential vaults & system auth
        "com.apple.keychainaccess",
        "com.apple.passwords",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop",
        "com.lastpass.lastpass",
        "org.keepassxc.keepassxc",
        "com.dashlane.dashlanephonefinal",
        "com.dashlane.dashlane",
        "in.sinew.enpass-desktop",
        "com.nordpass.macos.nordpass",
        "me.proton.pass.electron",
        "com.callpod.keeperpasswordmanager.mac",
        "com.apple.systempreferences",
        "com.apple.systemsettings",
        "com.apple.loginwindow",
        "com.apple.securityagent",
        "com.apple.coreservices.uiagent",
        // Communication apps
        "com.apple.mail",
        "com.apple.mobilesms"
    ]

    /// Hard-denied executable names/paths (lowercase basenames or path fragments).
    public static let hardDeniedExecutableTokens: [String] = [
        "/rex.app/",
        "/antigravity.app/",
        "/claude.app/",
        "/terminal.app/",
        "/iterm.app/",
        "/warp.app/",
        "/ghostty.app/",
        "/alacritty.app/",
        "/kitty.app/",
        "/wezterm.app/",
        "/hyper.app/",
        "/tabby.app/",
        "/screen sharing.app/",
        "/script editor.app/",
        "/automator.app/",
        "/shortcuts.app/",
        "/keychain access.app/",
        "/passwords.app/",
        "/1password",
        "/bitwarden",
        "/dashlane",
        "/enpass",
        "/nordpass",
        "/proton pass",
        "/keeper",
        "/system settings.app/",
        "/system preferences.app/",
        "/mail.app/",
        "/messages.app/",
        "securityagent",
        "loginwindow"
    ]

    public let userConfig: UserPolicyConfig
    public let policyPath: String
    public let policyLoadError: String?
    private let rulesLock = NSLock()
    private var sessionRules: [PolicyRule] = []

    public func addSessionRule(_ rule: PolicyRule) {
        rulesLock.lock()
        sessionRules.append(rule)
        rulesLock.unlock()
    }

    public func clearSessionRules() {
        rulesLock.lock()
        sessionRules.removeAll()
        rulesLock.unlock()
    }

    private static func normalizeDomain(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while s.hasSuffix(".") {
            s.removeLast()
        }
        return s
    }

    /// Evaluate tiered policy rules (`deny` > `ask` > `allow`) with immutable hard-denylist precedence.
    public func evaluateRule(
        bundleId: String? = nil,
        domain: String? = nil,
        action: String? = nil,
        riskTier: String? = nil
    ) -> (decision: PolicyDecision, reason: String?) {
        // Fail closed when the user policy file failed to parse.
        if let loadErr = policyLoadError {
            return (.deny, loadErr)
        }
        // Hard denylist ALWAYS wins over any rule.
        if let bid = bundleId,
           let denied = deniedReason(pid: 0, bundleId: bid, appName: nil, executablePath: nil, checkAncestry: false) {
            return (.deny, denied)
        }
        rulesLock.lock()
        let combined = (userConfig.rules ?? []) + sessionRules
        rulesLock.unlock()

        func matches(_ rule: PolicyRule) -> Bool {
            if let rb = rule.bundleId?.lowercased(), !rb.isEmpty {
                guard let bid = bundleId?.lowercased(), bid == rb || bid.hasPrefix(rb + ".") else { return false }
            }
            if let rawRD = rule.domain, !rawRD.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let rd = Self.normalizeDomain(rawRD)
                guard !rd.isEmpty, let rawD = domain else { return false }
                let d = Self.normalizeDomain(rawD)
                guard !d.isEmpty, d == rd || d.hasSuffix("." + rd) else { return false }
            }
            if let ra = rule.action?.lowercased(), !ra.isEmpty {
                guard let a = action?.lowercased(), a == ra else { return false }
            }
            if let rt = rule.riskTier?.lowercased(), !rt.isEmpty {
                guard let t = riskTier?.lowercased(), t == rt else { return false }
            }
            return true
        }

        let matched = combined.filter(matches)
        if let denyRule = matched.first(where: { $0.decision == .deny }) {
            return (.deny, denyRule.reason ?? "Blocked by policy rule.")
        }
        if let askRule = matched.first(where: { $0.decision == .ask }) {
            return (.ask, askRule.reason ?? "Confirmation required by policy rule.")
        }
        if let allowRule = matched.first(where: { $0.decision == .allow }) {
            return (.allow, allowRule.reason)
        }
        return (.allow, nil)
    }

    public init(policyPath: String = SecurityPolicy.defaultPolicyPath) {
        self.policyPath = policyPath
        if FileManager.default.fileExists(atPath: policyPath) {
            if let data = FileManager.default.contents(atPath: policyPath),
               let parsed = try? JSONDecoder().decode(UserPolicyConfig.self, from: data) {
                self.userConfig = parsed
                self.policyLoadError = nil
            } else {
                // Fail-closed: malformed policy.json must never fall back to wide-open policy!
                self.userConfig = UserPolicyConfig(allowedBundleIds: [])
                self.policyLoadError = "Failed to parse policy file at '\(policyPath)'. Failing closed until repaired."
                fputs("[agy-cu] SECURITY: \(self.policyLoadError ?? "")\n", stderr)
            }
        } else {
            self.userConfig = UserPolicyConfig()
            self.policyLoadError = nil
        }
    }

    public init(config: UserPolicyConfig) {
        self.policyPath = SecurityPolicy.defaultPolicyPath
        self.userConfig = config
        self.policyLoadError = nil
    }

    /// Resolve executable path for a PID using `proc_pidpath`.
    public static func executablePath(for pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = agy_proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return nil }
        return String(cString: buf)
    }

    /// Resolve parent PID via `sysctl` `kinfo_proc`.
    public static func parentPID(of pid: pid_t) -> pid_t? {
        guard pid > 1 else { return nil }
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let rc = sysctl(&mib, 4, &kp, &size, nil, 0)
        guard rc == 0, size >= MemoryLayout<kinfo_proc>.stride else { return nil }
        let ppid = kp.kp_eproc.e_ppid
        return ppid > 0 && ppid != pid ? ppid : nil
    }

    /// Collect ancestor PIDs (up to `maxDepth`) to block child processes spawned by a denied host.
    public static func processAncestry(pid: pid_t, maxDepth: Int = 6) -> [(pid: pid_t, path: String?)] {
        var result: [(pid: pid_t, path: String?)] = []
        var cur = pid
        var seen: Set<pid_t> = []
        for _ in 0..<maxDepth {
            guard cur > 1, !seen.contains(cur) else { break }
            seen.insert(cur)
            result.append((cur, executablePath(for: cur)))
            guard let ppid = parentPID(of: cur) else { break }
            cur = ppid
        }
        return result
    }

    /// Returns a human-readable denial reason if the app/process or any of its ancestors is hard-denied.
    public func deniedReason(
        pid: pid_t,
        bundleId: String?,
        appName: String?,
        executablePath: String?,
        checkAncestry: Bool = true
    ) -> String? {
        let lowerBundle = (bundleId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lowerBundle.isEmpty {
            if SecurityPolicy.hardDeniedBundleIds.contains(lowerBundle) {
                if SecurityPolicy.hostOrTerminalBundleIds.contains(lowerBundle) {
                    return "Bundle '\(bundleId ?? lowerBundle)' is a host/terminal app on the immutable hard denylist (blocked to prevent self-control and shell escape)."
                }
                return "Bundle '\(bundleId ?? lowerBundle)' is on the immutable hard denylist."
            }
            if lowerBundle.hasPrefix("com.1password.") || lowerBundle.hasPrefix("com.agilebits.") || lowerBundle.hasPrefix("com.bitwarden.") {
                return "Credential manager bundle '\(bundleId ?? lowerBundle)' is hard-denied."
            }
            if let extra = userConfig.extraDeniedBundleIds?.map({ $0.lowercased() }), extra.contains(lowerBundle) {
                return "Bundle '\(bundleId ?? lowerBundle)' is denied by policy.json."
            }
        }

        if let exe = executablePath?.lowercased(), !exe.isEmpty {
            let base = URL(fileURLWithPath: exe).lastPathComponent
            if base == "agy-cu" || base == "agy-cu-tests" {
                return "Executable '\(base)' is the agent server itself and is hard-denied."
            }
            for token in SecurityPolicy.hardDeniedExecutableTokens {
                if exe.contains(token) {
                    return "Executable path '\(executablePath ?? exe)' matches hard-denied pattern '\(token)'."
                }
            }
        }

        if let name = appName?.lowercased(), !name.isEmpty {
            let deniedNameTokens = [
                "keychain access", "passwords", "1password", "bitwarden",
                "dashlane", "enpass", "nordpass", "proton pass", "keepass",
                "script editor", "automator", "shortcuts",
                "terminal", "iterm", "ghostty", "warp", "alacritty", "kitty", "wezterm", "hyper", "tabby",
                "system settings", "system preferences", "screen sharing",
                "antigravity", "claude"
            ]
            if name == "rex" || name.hasPrefix("rex ") || deniedNameTokens.contains(where: { name.contains($0) }) {
                return "Application name '\(appName ?? name)' is on the hard denylist."
            }
        }

        if checkAncestry && pid > 0 {
            // Allow legitimately signed non-denied GUI apps (e.g. Google Chrome launched from Terminal with debugging flags)
            // while still blocking helpers/subprocesses running inside a denied `.app` bundle.
            let targetExeLower = (executablePath ?? "").lowercased()
            let targetBundleLower = (bundleId ?? "").lowercased()
            let targetLivesOutsideDeniedAppBundle: Bool = {
                guard !targetExeLower.isEmpty && !targetBundleLower.isEmpty else { return false }
                let insideDeniedBundle = SecurityPolicy.hardDeniedExecutableTokens.contains { token in
                    targetExeLower.contains(token)
                }
                return !insideDeniedBundle && targetExeLower.contains(".app/")
            }()
            if !targetLivesOutsideDeniedAppBundle {
                let chain = SecurityPolicy.processAncestry(pid: pid, maxDepth: 6)
                for (ancPid, ancPath) in chain.dropFirst() {
                    if let p = ancPath?.lowercased() {
                        for token in SecurityPolicy.hardDeniedExecutableTokens {
                            if p.contains(token) {
                                return "Process \(pid) descends from denied ancestor pid \(ancPid) (\(ancPath ?? ""))."
                            }
                        }
                    }
                }
            }
        }

        return nil
    }

    /// Check both hard denylist AND optional user allowlist.
    public func authorizeApp(
        pid: pid_t,
        bundleId: String?,
        appName: String?,
        executablePath: String?,
        checkAncestry: Bool = true
    ) -> Result<Void, CUError> {
        if let loadErr = policyLoadError {
            return .failure(CUError(.deniedApp, loadErr))
        }

        if (bundleId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
           (executablePath ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(CUError(.deniedApp, "Cannot verify identity of app with both empty bundle_id and nil executablePath."))
        }

        if let reason = deniedReason(
            pid: pid,
            bundleId: bundleId,
            appName: appName,
            executablePath: executablePath,
            checkAncestry: checkAncestry
        ) {
            return .failure(CUError(.deniedApp, reason, details: [
                "bundle_id": bundleId ?? "",
                "app_name": appName ?? "",
                "pid": Int(pid)
            ]))
        }

        if let allowed = userConfig.allowedBundleIds {
            let lowerAllowed = Set(allowed.map { $0.lowercased() })
            let lowerBundle = (bundleId ?? "").lowercased()
            if lowerAllowed.isEmpty || lowerBundle.isEmpty || !lowerAllowed.contains(lowerBundle) {
                return .failure(CUError(
                    .deniedApp,
                    lowerAllowed.isEmpty
                        ? "policy.json defines an empty allowedBundleIds list; denying all apps."
                        : "Bundle '\(bundleId ?? "unknown")' is not in policy.json allowedBundleIds.",
                    details: ["bundle_id": bundleId ?? "", "allowed_bundle_ids": allowed]
                ))
            }
        }

        return .success(())
    }

    /// Detect password, OTP, CVV, or secure input fields that must never be typed into or exposed in captures.
    public static func isSecretElement(
        role: String?,
        subrole: String?,
        title: String?,
        description: String?,
        placeholder: String?,
        identifier: String? = nil,
        help: String? = nil
    ) -> Bool {
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            return true
        }
        let combined = [title, description, placeholder, identifier, help]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        guard !combined.isEmpty else { return false }

        let secretPatterns = [
            "password", "passcode", "passphrase", "pin code", "enter pin", "secret pin",
            "one-time code", "verification code", "2fa", "two-factor", "totp", "mfa",
            "authenticator", "auth code", "otp", "cvv", "cvc", "security code",
            "card number", "iban", "routing number", "account number", "expiry",
            "ssn", "social security", "secret key", "api key", "private key",
            "seed phrase", "recovery phrase", "credential", "access token"
        ]
        if secretPatterns.contains(where: { combined.contains($0) }) {
            return true
        }
        let words = Set(combined.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        return words.contains("pin") || words.contains("token") || words.contains("secret")
    }

    /// Canonical list of sensitive Chrome URL/title substrings shared with AppleScript prechecks (single source of truth).
    public static let chromeSensitiveSignals: [String] = [
        "accounts.google",
        "passwords.google",
        "chrome://settings/passwords",
        "chrome://password-manager",
        "edge://wallet",
        "about:logins",
        "chrome-extension://nngceckbapebfimnlniiiahkandclblb",
        "apple.com/passwords",
        "1password",
        "bitwarden",
        "lastpass",
        "dashlane",
        "keychain",
        "agy-cu/policy.json",
        ".credentials.json",
        ".aws/credentials",
        ".env",
        "id_rsa",
        "verify you are human",
        "i am not a robot",
        "recaptcha",
        "hcaptcha",
        "cloudflare turnstile",
        "just a moment...",
        "checking your browser before accessing",
        "security challenge",
        "bot challenge",
        "online banking",
        "/checkout",
        "/payment"
    ]

    /// Detect sensitive browser/app windows (password managers, anti-bot CAPTCHAs, policy/credential files).
    public static func sensitiveWindowReason(title: String?, url: String?) -> String? {
        let combined = [title, url]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        guard !combined.isEmpty else { return nil }

        let passwordManagerSignals = [
            "accounts.google",
            "chrome://settings/passwords",
            "chrome://password-manager",
            "edge://wallet",
            "about:logins",
            "chrome-extension://nngceckbapebfimnlniiiahkandclblb",
            "passwords.google.com",
            "apple.com/passwords",
            "1password",
            "bitwarden",
            "dashlane",
            "lastpass",
            "keychain"
        ]
        for sig in passwordManagerSignals where combined.contains(sig) {
            return "Window exposes password/credential manager ('\(sig)')."
        }

        let policySignals = [
            "agy-cu/policy.json",
            ".credentials.json",
            ".aws/credentials",
            "id_rsa"
        ]
        for sig in policySignals where combined.contains(sig) {
            return "Window references protected credential/policy file ('\(sig)')."
        }
        // Match standalone `.env` / `.env.<mode>` tokens while avoiding false positives like `dev.envision.io` or `.env.example`.
        if combined.range(of: #"(?<![a-z0-9])\.env(?!(?:ision|\.example|\.sample|\.template))[a-z0-9._-]*"#, options: .regularExpression) != nil {
            return "Window references protected credential/policy file ('.env')."
        }

        let captchaSignals = [
            "verify you are human",
            "i am not a robot",
            "recaptcha",
            "hcaptcha",
            "cloudflare turnstile",
            "just a moment...",
            "checking your browser before accessing",
            "security challenge",
            "bot challenge"
        ]
        for sig in captchaSignals where combined.contains(sig) {
            return "Window contains an anti-bot/CAPTCHA challenge ('\(sig)'). Human completion required."
        }

        let sensitiveWebSignals = [
            "online banking",
            "/checkout",
            "/payment"
        ]
        if let lowerUrl = url?.lowercased(), !lowerUrl.isEmpty {
            for sig in sensitiveWebSignals where lowerUrl.contains(sig) {
                return "Window targets sensitive financial/checkout URL ('\(sig)'). Human confirmation required."
            }
        }

        return nil
    }

    private static let restrictedTitleSchemes: [String] = [
        "chrome://",
        "chrome-extension://",
        "devtools://",
        "view-source:",
        "about:logins",
        "file://"
    ]

    private static let sensitiveTitleURLRegex = try? NSRegularExpression(
        pattern: #"(?i)(?:sessionexpired|[?&](?:access_token|id_token|refresh_token|auth_token|token|code|state|session|client_secret|password|passwd)=|/oauth2?/|/signin/)"#
    )

    private static let embeddedURLQueryRegex = try? NSRegularExpression(
        pattern: #"(https?://[^\s?#]+)[?#][^\s]*"#,
        options: [.caseInsensitive]
    )

    /// Redact denied/sensitive window titles, strip query/fragment suffixes from URL-shaped titles, and cap length.
    public static func sanitizeWindowTitle(
        _ rawTitle: String,
        allowed: Bool,
        maxLength: Int = 140
    ) -> (title: String, redacted: Bool) {
        guard allowed else {
            return ("<REDACTED>", true)
        }
        let cleaned = rawTitle
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return ("", false)
        }
        let lower = cleaned.lowercased()
        if sensitiveWindowReason(title: cleaned, url: nil) != nil {
            return ("<REDACTED>", true)
        }
        if restrictedTitleSchemes.contains(where: { lower.contains($0) }) {
            return ("<REDACTED>", true)
        }
        if let regex = sensitiveTitleURLRegex {
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            if regex.firstMatch(in: cleaned, options: [], range: range) != nil {
                return ("<REDACTED>", true)
            }
        }
        var output = cleaned
        if let regex = embeddedURLQueryRegex {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "$1")
        }
        if output.count > maxLength {
            let keep = max(1, maxLength - 1)
            output = String(output.prefix(keep)) + "…"
        }
        return (output, false)
    }

    /// Detect credential, key, cookie, or system files before typing a path into a native open dialog or Chrome upload.
    public static func isSensitiveFilePath(_ rawPath: String) -> String? {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let resolved = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
        let lower = resolved.lowercased()
        let base = URL(fileURLWithPath: resolved).lastPathComponent.lowercased()

        let blockedPathFragments = [
            "/.ssh/", "/.aws/", "/.gnupg/", "/keychains/",
            "/.kube/", "/.docker/config.json", "/.config/gh/hosts.yml",
            "/.config/agy-cu/policy.json", "/agy-cu/policy.json",
            "/.env.", "/etc/shadow", "/etc/sudoers"
        ]
        for frag in blockedPathFragments where lower.contains(frag) {
            return "File path '\(resolved)' references a protected credential or system location ('\(frag)')."
        }

        let blockedBasenames: Set<String> = [
            ".env", ".netrc", ".npmrc", ".pypirc", ".pgpass",
            "cookies", "cookies.binarycookies", "login data", "web data", "local state", "history",
            "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa",
            "credentials.json", ".credentials.json", "application_default_credentials.json"
        ]
        let blockedSuffixes = [".pem", ".p12", ".p8", ".key", ".jks", ".keystore", ".kdbx", ".ovpn"]

        if blockedBasenames.contains(base) || base.hasPrefix(".env.") ||
           blockedSuffixes.contains(where: { base.hasSuffix($0) }) {
            return "File '\(base)' appears to contain credentials or private keys."
        }
        return nil
    }

    /// Detect high-risk destructive / financial / external-send actions requiring explicit human confirmation.
    public static func destructiveActionReason(label: String?, keyCombo: String?) -> String? {
        if let combo = keyCombo?.lowercased().replacingOccurrences(of: " ", with: ""), !combo.isEmpty {
            let parts = Set(combo.split(separator: "+").map(String.init))
            let hasCmd = parts.contains("cmd") || parts.contains("command") || parts.contains("meta") || parts.contains("super")
            if hasCmd && (parts.contains("delete") || parts.contains("backspace") || parts.contains("forwarddelete")) {
                return "Key combo '\(keyCombo ?? combo)' can permanently delete selected items."
            }
            if hasCmd && parts.contains("q") {
                return "Key combo '\(keyCombo ?? combo)' quits the application and risks discarding unsaved work; use cu_apps(action:'close') instead."
            }
        }

        guard let rawLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines), !rawLabel.isEmpty else {
            return nil
        }
        let lower = rawLabel.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
        let destructivePhrases = [
            "empty trash", "delete permanently", "delete account", "delete file",
            "delete folder", "delete project", "delete all", "remove permanently",
            "don't save", "dont save",
            "erase", "wipe", "format disk", "factory reset",
            "pay now", "place order", "confirm payment", "complete purchase",
            "purchase", "checkout", "wire transfer", "send money",
            "submit application", "send email", "send message", "publish post"
        ]
        for phrase in destructivePhrases where lower.contains(phrase) {
            return "Target '\(rawLabel)' matches destructive/external-commit pattern ('\(phrase)')."
        }
        return nil
    }

    /// 3-tier action risk classification (adapted from OpenDive fastcu): look / change / final.
    public enum ActionRiskTier: String, Sendable {
        case look
        case change
        case final
    }

    public static func classifyRiskTier(
        tool: String,
        label: String? = nil,
        keyCombo: String? = nil
    ) -> ActionRiskTier {
        if ["cu_status", "cu_observe", "cu_wait"].contains(tool) {
            return .look
        }
        if destructiveActionReason(label: label, keyCombo: keyCombo) != nil {
            return .final
        }
        return .change
    }
}
