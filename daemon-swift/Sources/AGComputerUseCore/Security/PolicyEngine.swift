import Foundation

public struct PolicyDocument: Codable, Sendable {
    public struct Rules: Codable, Sendable {
        public var deny: [String]
        public var view_only: [String]
        public var ask: [String]
        public var allow: [String]

        public init(
            deny: [String] = [],
            view_only: [String] = [],
            ask: [String] = [],
            allow: [String] = []
        ) {
            self.deny = deny
            self.view_only = view_only
            self.ask = ask
            self.allow = allow
        }

        private enum CodingKeys: String, CodingKey {
            case deny, view_only, ask, allow
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.deny = try c.decodeIfPresent([String].self, forKey: .deny) ?? []
            self.view_only = try c.decodeIfPresent([String].self, forKey: .view_only) ?? []
            self.ask = try c.decodeIfPresent([String].self, forKey: .ask) ?? []
            self.allow = try c.decodeIfPresent([String].self, forKey: .allow) ?? []
        }
    }

    public var version: Int
    public var default_tier: PolicyTier
    public var require_ask_for_foreground: Bool
    public var rules: Rules

    public init(
        version: Int = 1,
        defaultTier: PolicyTier = .ask,
        requireAskForForeground: Bool = true,
        rules: Rules
    ) {
        self.version = version
        self.default_tier = defaultTier
        self.require_ask_for_foreground = requireAskForForeground
        self.rules = rules
    }

    private enum CodingKeys: String, CodingKey {
        case version, default_tier, require_ask_for_foreground, rules
    }

    /// Tolerates omitted optional keys (matching JS/TS PolicyGuard defaults), while still failing
    /// closed on invalid JSON, unknown tier values, or wrong field types.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        self.default_tier = try c.decodeIfPresent(PolicyTier.self, forKey: .default_tier) ?? .ask
        self.require_ask_for_foreground = try c.decodeIfPresent(Bool.self, forKey: .require_ask_for_foreground) ?? true
        self.rules = try c.decodeIfPresent(Rules.self, forKey: .rules) ?? Rules()
    }

    public static let defaultPolicy = PolicyDocument(
        version: 1,
        defaultTier: .ask,
        requireAskForForeground: true,
        rules: Rules(
            deny: [
                "com.google.antigravity*",
                "com.1password.*",
                "com.agilebits.onepassword*",
                "com.bitwarden.desktop",
                "com.dashlane.*",
                "org.keepassxc.keepassxc",
                "com.apple.Passbook",
                "com.apple.Finance"
            ],
            view_only: [
                "com.apple.Safari",
                "com.google.Chrome",
                "com.google.Chrome.canary",
                "company.thebrowser.Browser",
                "org.mozilla.firefox",
                "com.brave.Browser",
                "com.microsoft.edgemac"
            ],
            ask: [
                "com.apple.Terminal",
                "com.googlecode.iterm2",
                "dev.warp.Warp-Stable",
                "net.kovidgoyal.kitty",
                "com.mitchellh.ghostty",
                "com.microsoft.VSCode",
                "com.todesktop.230313mzl4w4u92",
                "com.apple.dt.Xcode",
                "com.tinyspeck.slackmacgap",
                "com.apple.mail"
            ],
            allow: [
                "com.apple.Notes",
                "com.apple.calculator",
                "com.apple.TextEdit",
                "com.apple.Preview",
                "com.apple.iCal",
                "com.apple.reminders"
            ]
        )
    )
}

/// Thread-safe policy evaluator enforcing the non-overridable system `deny` floor
/// plus `~/.gemini/config/ag-computer-use-policy.json`.
public actor PolicyEngine {
    /// Non-overridable system/security bundle IDs that can NEVER be inspected or clicked,
    /// preventing privilege escalation or clicking TCC / Touch ID / password / daemon confirmation dialogs.
    public static let hardcodedSystemDenyFloor: Set<String> = [
        "com.agcomputeruse.daemon",
        "com.apple.securityagent",
        "com.apple.coreservicesuiagent",
        "com.apple.coreauthui",
        "com.apple.localauthentication.uiagent",
        "com.apple.loginwindow",
        "com.apple.universalaccessauthwarn",
        "com.apple.usernotificationcenter",
        "com.apple.tccd",
        "com.apple.systempreferences",
        "com.apple.systemsettings",
        "com.apple.keychainaccess",
        "com.apple.passwords"
    ]

    /// Fallback owner-name deny floor for non-LaunchServices system windows whose `bundleId` may be empty.
    public static let hardcodedSystemDenyOwnerNames: Set<String> = [
        "agcomputerusedaemon",
        "securityagent",
        "coreservicesuiagent",
        "coreauthui",
        "localauthenticationuiagent",
        "loginwindow",
        "universalaccessauthwarn",
        "usernotificationcenter",
        "tccd",
        "system settings",
        "system preferences",
        "keychain access",
        "passwords"
    ]

    private let policyFileURL: URL
    private var cachedPolicy: PolicyDocument = .defaultPolicy
    private var lastLoadedMtime: Date?
    private var fileExistsOnDisk: Bool = false

    public init(policyFileURL: URL) {
        self.policyFileURL = policyFileURL
        let (doc, mtime, exists) = Self.loadFromDisk(url: policyFileURL)
        self.cachedPolicy = doc
        self.lastLoadedMtime = mtime
        self.fileExistsOnDisk = exists
    }

    public func reloadIfNeeded() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: policyFileURL.path) else {
            if fileExistsOnDisk {
                cachedPolicy = .defaultPolicy
                lastLoadedMtime = nil
                fileExistsOnDisk = false
            }
            return
        }
        let attrs = try? fm.attributesOfItem(atPath: policyFileURL.path)
        let mtime = attrs?[.modificationDate] as? Date
        if !fileExistsOnDisk || mtime != lastLoadedMtime {
            let (doc, loadedMtime, exists) = Self.loadFromDisk(url: policyFileURL)
            cachedPolicy = doc
            lastLoadedMtime = loadedMtime
            fileExistsOnDisk = exists
        }
    }

    public func isHardcodedSystemDeny(bundleId: String, ownerName: String? = nil) -> Bool {
        let normalizedBundle = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if Self.hardcodedSystemDenyFloor.contains(normalizedBundle) {
            return true
        }
        if let ownerName {
            let normalizedOwner = ownerName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if Self.hardcodedSystemDenyOwnerNames.contains(normalizedOwner) {
                return true
            }
        }
        return false
    }

    public func classify(bundleId: String, ownerName: String? = nil) -> PolicyTier {
        reloadIfNeeded()
        if isHardcodedSystemDeny(bundleId: bundleId, ownerName: ownerName) {
            return .deny
        }
        let trimmed = bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            // Unidentified windows without a LaunchServices bundle ID never silently auto-allow
            return max(cachedPolicy.default_tier, .ask)
        }

        // Precedence: deny > view_only > ask > allow > default_tier
        if Self.matchesAny(bundleId: trimmed, patterns: cachedPolicy.rules.deny) {
            return .deny
        }
        if Self.matchesAny(bundleId: trimmed, patterns: cachedPolicy.rules.view_only) {
            return .viewOnly
        }
        if Self.matchesAny(bundleId: trimmed, patterns: cachedPolicy.rules.ask) {
            return .ask
        }
        if Self.matchesAny(bundleId: trimmed, patterns: cachedPolicy.rules.allow) {
            return .allow
        }
        return cachedPolicy.default_tier
    }

    public func requiresAskForForeground() -> Bool {
        reloadIfNeeded()
        return cachedPolicy.require_ask_for_foreground
    }

    public func summary() -> PolicySummaryDTO {
        reloadIfNeeded()
        return PolicySummaryDTO(
            policyPath: policyFileURL.path,
            policyFileExists: fileExistsOnDisk,
            defaultTier: cachedPolicy.default_tier,
            requireAskForForeground: cachedPolicy.require_ask_for_foreground
        )
    }

    public static func matchesPattern(bundleId: String, pattern: String) -> Bool {
        let target = bundleId.lowercased()
        let pat = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !pat.isEmpty else { return false }
        if pat == "*" { return true }
        if !pat.contains("*") {
            return target == pat
        }
        let escaped = NSRegularExpression.escapedPattern(for: pat)
            .replacingOccurrences(of: "\\*", with: ".*")
        let regexPattern = "^\(escaped)$"
        return target.range(of: regexPattern, options: .regularExpression) != nil
    }

    private static func matchesAny(bundleId: String, patterns: [String]) -> Bool {
        for pat in patterns where matchesPattern(bundleId: bundleId, pattern: pat) {
            return true
        }
        return false
    }

    private static func loadFromDisk(url: URL) -> (PolicyDocument, Date?, Bool) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            return (.defaultPolicy, nil, false)
        }
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let mtime = attrs?[.modificationDate] as? Date
        guard let data = try? Data(contentsOf: url),
              let doc = try? JSONDecoder().decode(PolicyDocument.self, from: data) else {
            // Fail closed if policy file is corrupted or has invalid types/tiers!
            let failClosed = PolicyDocument(
                version: 1,
                defaultTier: .deny,
                requireAskForForeground: true,
                rules: .init()
            )
            return (failClosed, mtime, true)
        }
        return (doc, mtime, true)
    }
}
