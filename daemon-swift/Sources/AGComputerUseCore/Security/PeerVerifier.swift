import Foundation
import Darwin

public struct PeerIdentity: Sendable {
    public let pid: pid_t
    public let executablePath: String?
    public let arguments: [String]
    public let parentPid: pid_t?
    public let parentExecutablePath: String?
    public let isAntigravityLineage: Bool
    public let isAntigravityHookLineage: Bool

    public init(
        pid: pid_t,
        executablePath: String?,
        arguments: [String] = [],
        parentPid: pid_t?,
        parentExecutablePath: String?,
        isAntigravityLineage: Bool,
        isAntigravityHookLineage: Bool = false
    ) {
        self.pid = pid
        self.executablePath = executablePath
        self.arguments = arguments
        self.parentPid = parentPid
        self.parentExecutablePath = parentExecutablePath
        self.isAntigravityLineage = isAntigravityLineage
        self.isAntigravityHookLineage = isAntigravityHookLineage
    }
}

/// Verifies `LOCAL_PEERPID` provenance (including `KERN_PROCARGS2` argv inspection),
/// tracks short-lived `PreToolUse` hook attestation tickets, and manages 15-minute
/// out-of-band background approval leases for `ask`-tier apps.
public actor PeerVerifier {
    private struct LeaseKey: Hashable, Sendable {
        let peerPid: pid_t
        let bundleId: String
    }

    private struct GateTicketKey: Hashable, Sendable {
        let windowId: UInt32
        let toolName: String
        let allowForeground: Bool
    }

    private struct GateTicketEntry: Sendable {
        var remainingUses: Int
        var expiresAt: Date
    }

    private let leaseTTL: TimeInterval
    private let gateTicketTTL: TimeInterval
    private var activeLeases: [LeaseKey: Date] = [:]
    private var gateTickets: [GateTicketKey: GateTicketEntry] = [:]

    public init(leaseTTL: TimeInterval = 900.0, gateTicketTTL: TimeInterval = 120.0) {
        self.leaseTTL = leaseTTL
        self.gateTicketTTL = gateTicketTTL
    }

    public func hasValidLease(peerPid: pid_t, bundleId: String) -> Bool {
        guard peerPid > 0 else { return false }
        let now = Date()
        activeLeases = activeLeases.filter { $0.value > now }
        let key = LeaseKey(peerPid: peerPid, bundleId: bundleId.lowercased())
        if let expiry = activeLeases[key], expiry > now {
            return true
        }
        return false
    }

    public func grantLease(peerPid: pid_t, bundleId: String) {
        guard peerPid > 0 else { return }
        let key = LeaseKey(peerPid: peerPid, bundleId: bundleId.lowercased())
        activeLeases[key] = Date().addingTimeInterval(leaseTTL)
    }

    /// Records a short-lived attestation ticket issued when a verified Antigravity `PreToolUse`
    /// hook (`pre-tool-guard.mjs`) evaluates `(windowId, toolName, allowForeground)`.
    public func recordPreToolGate(windowId: UInt32, toolName: String, allowForeground: Bool) {
        let now = Date()
        purgeExpiredGates(now: now)
        let key = GateTicketKey(windowId: windowId, toolName: toolName, allowForeground: allowForeground)
        let newExpiry = now.addingTimeInterval(gateTicketTTL)
        if var existing = gateTickets[key], existing.expiresAt > now {
            existing.remainingUses = min(existing.remainingUses + 1, 16)
            existing.expiresAt = newExpiry
            gateTickets[key] = existing
        } else {
            gateTickets[key] = GateTicketEntry(remainingUses: 1, expiresAt: newExpiry)
        }
    }

    /// Consumes a matching `PreToolUse` attestation ticket so the verified MCP server
    /// does not trigger a duplicate out-of-band macOS approval dialog after Antigravity's prompt.
    public func consumePreToolGate(windowId: UInt32, toolName: String, allowForeground: Bool) -> Bool {
        let now = Date()
        purgeExpiredGates(now: now)
        let key = GateTicketKey(windowId: windowId, toolName: toolName, allowForeground: allowForeground)
        guard var entry = gateTickets[key], entry.expiresAt > now, entry.remainingUses > 0 else {
            return false
        }
        entry.remainingUses -= 1
        if entry.remainingUses <= 0 {
            gateTickets.removeValue(forKey: key)
        } else {
            gateTickets[key] = entry
        }
        return true
    }

    private func purgeExpiredGates(now: Date) {
        gateTickets = gateTickets.filter { $0.value.expiresAt > now && $0.value.remainingUses > 0 }
    }

    public nonisolated static func inspectPeer(pid: pid_t) -> PeerIdentity {
        guard pid > 0 else {
            return PeerIdentity(
                pid: pid,
                executablePath: nil,
                arguments: [],
                parentPid: nil,
                parentExecutablePath: nil,
                isAntigravityLineage: false,
                isAntigravityHookLineage: false
            )
        }
        let execPath = executablePath(for: pid)
        let args = processArguments(for: pid)
        let ppid = parentPid(for: pid)
        let parentPath = ppid.flatMap { executablePath(for: $0) }
        let grandParentPid = ppid.flatMap { parentPid(for: $0) }
        let grandParentPath = grandParentPid.flatMap { executablePath(for: $0) }

        let isNodeRuntime = (execPath.map { URL(fileURLWithPath: $0).lastPathComponent } == "node")
        let scriptArgs = args.dropFirst()
        let isMcpEntrypoint = scriptArgs.contains { arg in
            arg.hasSuffix("/mcp-server/dist/index.js") || arg.hasSuffix("/ag-computer-use-mcp")
        }
        let isPreToolGuardScript = scriptArgs.contains { arg in
            arg.hasSuffix("/scripts/pre-tool-guard.mjs") || arg == "./scripts/pre-tool-guard.mjs"
        }

        // Antigravity spawns MCP servers directly from its language_server / Antigravity binary
        // (never via an interactive shell like zsh/bash/sh, which blocks run_command spoofing!).
        let directAntigravityParent = isAntigravityBinary(parentPath)
        let isVerifiedMcpServer = isNodeRuntime && isMcpEntrypoint && directAntigravityParent

        // Antigravity invokes hooks via `/bin/sh -c "<command>"`, so the hook's direct parent
        // may be `/bin/sh` whose parent is Antigravity / language_server.
        let hookHasAntigravityHost = directAntigravityParent
            || (isShellBinary(parentPath) && isAntigravityBinary(grandParentPath))
        let isVerifiedHook = isNodeRuntime && isPreToolGuardScript && hookHasAntigravityHost

        return PeerIdentity(
            pid: pid,
            executablePath: execPath,
            arguments: args,
            parentPid: ppid,
            parentExecutablePath: parentPath,
            isAntigravityLineage: isVerifiedMcpServer,
            isAntigravityHookLineage: isVerifiedHook
        )
    }

    private nonisolated static func isAntigravityBinary(_ path: String?) -> Bool {
        guard let raw = path?.lowercased(), !raw.isEmpty else { return false }
        if raw.contains("/antigravity.app/contents/") {
            return true
        }
        // Support Antigravity CLI (`agy`) binaries installed outside an `.app` bundle
        if raw.contains("antigravity") && raw.hasSuffix("/language_server") {
            return true
        }
        return false
    }

    private nonisolated static func isShellBinary(_ path: String?) -> Bool {
        guard let raw = path else { return false }
        let name = URL(fileURLWithPath: raw).lastPathComponent.lowercased()
        return name == "sh" || name == "zsh" || name == "bash"
    }

    public nonisolated static func executablePath(for pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let ret = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard ret > 0 else { return nil }
        let utf8Bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: utf8Bytes, as: UTF8.self)
    }

    /// Reads `argv` for a same-UID local process using `sysctl(CTL_KERN, KERN_PROCARGS2, pid)`.
    public nonisolated static func processArguments(for pid: pid_t) -> [String] {
        guard pid > 0 else { return [] }

        var argmax: Int32 = 0
        var argmaxSize = MemoryLayout<Int32>.size
        var maxMib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&maxMib, UInt32(maxMib.count), &argmax, &argmaxSize, nil, 0) == 0,
              argmax > 0 else {
            return []
        }

        let bufCap = min(Int(argmax), 256 * 1024)
        var buffer = [UInt8](repeating: 0, count: bufCap)
        var size = bufCap
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0,
              size >= MemoryLayout<Int32>.size else {
            return []
        }

        let argc: Int32 = buffer.withUnsafeBytes { raw in
            raw.loadUnaligned(as: Int32.self)
        }
        guard argc > 0, argc <= 512 else { return [] }

        var cursor = MemoryLayout<Int32>.size
        // Skip exec_path C-string
        while cursor < size && buffer[cursor] != 0 {
            cursor += 1
        }
        // Skip trailing NUL padding after exec_path
        while cursor < size && buffer[cursor] == 0 {
            cursor += 1
        }

        var args: [String] = []
        args.reserveCapacity(Int(argc))
        for _ in 0..<argc {
            guard cursor < size else { break }
            let start = cursor
            while cursor < size && buffer[cursor] != 0 {
                cursor += 1
            }
            let slice = buffer[start..<cursor]
            args.append(String(decoding: slice, as: UTF8.self))
            cursor += 1 // skip NUL terminator
        }
        return args
    }

    public nonisolated static func parentPid(for pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let rc = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        guard rc == 0, size > 0 else { return nil }
        let ppid = info.kp_proc.p_oppid != 0 ? info.kp_proc.p_oppid : info.kp_eproc.e_ppid
        return ppid > 0 ? ppid : nil
    }
}
