import AppKit
import Darwin
import Foundation

@_silgen_name("proc_pidpath")
private func agy_proc_pidpath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer, _ buffersize: UInt32) -> Int32

/// User-optional policy file loaded from `~/.config/agy-cu/policy.json`.
public struct UserPolicyConfig: Codable, Sendable {
    public var allowedBundleIds: [String]?
    public var extraDeniedBundleIds: [String]?

    public init(allowedBundleIds: [String]? = nil, extraDeniedBundleIds: [String]? = nil) {
        self.allowedBundleIds = allowedBundleIds
        self.extraDeniedBundleIds = extraDeniedBundleIds
    }
}

/// Non-overridable safety policy enforced before every target lookup, observation, and actuation.
public final class SecurityPolicy: @unchecked Sendable {
    public static let defaultPolicyPath = (NSHomeDirectory() as NSString)
        .appendingPathComponent(".config/agy-cu/policy.json")

    /// Hard-denied bundle IDs (cannot be overridden by policy.json or model arguments).
    public static let hardDeniedBundleIds: Set<String> = [
        // Host & terminals (prevents self-modification / shell escape)
        "com.superlogical.rex",
        "com.google.antigravity",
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
        "com.apple.systempreferences",
        "com.apple.systemsettings",
        "com.apple.loginwindow",
        "com.apple.securityagent",
        "com.apple.coreservices.uiagent"
    ]

    /// Hard-denied executable names/paths (lowercase basenames or path fragments).
    public static let hardDeniedExecutableTokens: [String] = [
        "/rex.app/",
        "/antigravity.app/",
        "/terminal.app/",
        "/iterm.app/",
        "/warp.app/",
        "/ghostty.app/",
        "/alacritty.app/",
        "/kitty.app/",
        "/wezterm.app/",
        "/script editor.app/",
        "/automator.app/",
        "/shortcuts.app/",
        "/keychain access.app/",
        "/passwords.app/",
        "/1password",
        "/bitwarden",
        "/system settings.app/",
        "/system preferences.app/",
        "securityagent",
        "loginwindow"
    ]

    public let userConfig: UserPolicyConfig
    public let policyPath: String

    public init(policyPath: String = SecurityPolicy.defaultPolicyPath) {
        self.policyPath = policyPath
        if let data = FileManager.default.contents(atPath: policyPath),
           let parsed = try? JSONDecoder().decode(UserPolicyConfig.self, from: data) {
            self.userConfig = parsed
        } else {
            self.userConfig = UserPolicyConfig()
        }
    }

    public init(config: UserPolicyConfig) {
        self.policyPath = SecurityPolicy.defaultPolicyPath
        self.userConfig = config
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
            let deniedNames = ["keychain access", "passwords", "1password", "bitwarden", "script editor", "automator", "terminal", "iterm2", "ghostty", "warp", "rex", "antigravity"]
            if deniedNames.contains(name) {
                return "Application name '\(appName ?? name)' is on the hard denylist."
            }
        }

        if checkAncestry && pid > 0 {
            let chain = SecurityPolicy.processAncestry(pid: pid, maxDepth: 6)
            for (ancPid, ancPath) in chain.dropFirst() {
                if let p = ancPath?.lowercased() {
                    for token in SecurityPolicy.hardDeniedExecutableTokens {
                        // Only block if a GUI terminal/password/host app directly spawned a helper GUI window
                        // Exclude generic launchd (pid 1) which is already skipped by cur > 1.
                        if p.contains(token) {
                            return "Process \(pid) descends from denied ancestor pid \(ancPid) (\(ancPath ?? ""))."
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

        if let allowed = userConfig.allowedBundleIds, !allowed.isEmpty {
            let lowerAllowed = Set(allowed.map { $0.lowercased() })
            let lowerBundle = (bundleId ?? "").lowercased()
            if lowerBundle.isEmpty || !lowerAllowed.contains(lowerBundle) {
                return .failure(CUError(
                    .deniedApp,
                    "Bundle '\(bundleId ?? "unknown")' is not in ~/.config/agy-cu/policy.json allowedBundleIds.",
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
        placeholder: String?
    ) -> Bool {
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            return true
        }
        let combined = [title, description, placeholder]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        guard !combined.isEmpty else { return false }

        let secretPatterns = [
            "password", "passcode", "passphrase", "pin code", "enter pin",
            "one-time code", "verification code", "2fa", "two-factor", "totp",
            "otp", "cvv", "cvc", "security code", "card number",
            "ssn", "social security", "secret key", "api key", "private key",
            "seed phrase", "recovery phrase"
        ]
        return secretPatterns.contains { combined.contains($0) }
    }

    /// Detect sensitive browser/app windows (password managers, anti-bot CAPTCHAs, policy files).
    public static func sensitiveWindowReason(title: String?, url: String?) -> String? {
        let combined = [title, url]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        guard !combined.isEmpty else { return nil }

        let passwordManagerSignals = [
            "chrome://settings/passwords",
            "chrome://password-manager",
            "passwords.google.com",
            "apple.com/passwords",
            "1password",
            "bitwarden",
            "lastpass",
            "keychain"
        ]
        for sig in passwordManagerSignals where combined.contains(sig) {
            return "Window exposes password/credential manager ('\(sig)')."
        }

        let policySignals = [
            "agy-cu/policy.json",
            ".credentials.json"
        ]
        for sig in policySignals where combined.contains(sig) {
            return "Window references protected credential/policy file ('\(sig)')."
        }

        let captchaSignals = [
            "verify you are human",
            "i am not a robot",
            "recaptcha",
            "hcaptcha",
            "cloudflare turnstile",
            "just a moment...",
            "checking your browser before accessing"
        ]
        for sig in captchaSignals where combined.contains(sig) {
            return "Window contains an anti-bot/CAPTCHA challenge ('\(sig)'). Human completion required."
        }

        return nil
    }

    /// Detect high-risk destructive / financial / external-send actions requiring explicit human confirmation.
    public static func destructiveActionReason(label: String?, keyCombo: String?) -> String? {
        if let combo = keyCombo?.lowercased().replacingOccurrences(of: " ", with: ""), !combo.isEmpty {
            let parts = Set(combo.split(separator: "+").map(String.init))
            if (parts.contains("cmd") || parts.contains("command")) &&
                (parts.contains("delete") || parts.contains("backspace") || parts.contains("forwarddelete")) {
                return "Key combo '\(keyCombo ?? combo)' can permanently delete selected items."
            }
        }

        guard let rawLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines), !rawLabel.isEmpty else {
            return nil
        }
        let lower = rawLabel.lowercased()
        let destructivePhrases = [
            "empty trash", "delete permanently", "delete account", "delete file",
            "delete folder", "delete project", "delete all", "remove permanently",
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
}
