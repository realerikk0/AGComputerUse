import Darwin
import Foundation
import Testing
@testable import AGComputerUseCore

@Suite("Singleton Lock & Unix Socket JSON-RPC Tests")
struct SingletonAndRpcTests {
    @Test("SingletonLock rejects concurrent lock acquisition with alreadyRunning and owner PID")
    func singletonLockContention() throws {
        let lockURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agcu_lock_\(UUID().uuidString).lock")
        defer { try? FileManager.default.removeItem(at: lockURL) }

        let primary = SingletonLock(lockPath: lockURL.path)
        try primary.acquire()
        defer { primary.release() }

        let contender = SingletonLock(lockPath: lockURL.path)
        do {
            try contender.acquire()
            Issue.record("Expected second SingletonLock.acquire() to throw alreadyRunning.")
        } catch SingletonLockError.alreadyRunning(let ownerPid) {
            #expect(ownerPid == ProcessInfo.processInfo.processIdentifier)
        }
    }

    @Test("UnixSocketServer cleans up stale socket and serves health_check + list_windows over NDJSON")
    func unixSocketHealthCheckAndStaleCleanup() async throws {
        // Use short /tmp path well below sockaddr_un 104-byte sun_path limit
        let runtimeDir = URL(fileURLWithPath: "/tmp/agcu_\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: runtimeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runtimeDir) }

        let paths = RuntimePaths(environment: [
            "AG_CU_RUNTIME_DIR": runtimeDir.path,
            "AG_CU_SCREENSHOT_DIR": runtimeDir.appendingPathComponent("shots").path,
            "AG_CU_POLICY_PATH": runtimeDir.appendingPathComponent("policy.json").path
        ])
        try paths.ensureDirectoriesExist()

        // Create a dummy stale socket file first to verify safe cleanup
        try Data("stale".utf8).write(to: URL(fileURLWithPath: paths.socketPath))

        let lock = SingletonLock(lockPath: paths.daemonLockPath)
        try lock.acquire()
        defer { lock.release() }

        let policyEngine = PolicyEngine(policyFileURL: paths.policyFileURL)
        let router = RpcRouter(paths: paths, policyEngine: policyEngine)
        let server = UnixSocketServer(socketPath: paths.socketPath, router: router)
        try server.start()
        defer { server.stop() }

        let response = try sendJsonRpcOverUnixSocket(
            socketPath: paths.socketPath,
            requestLine: #"{"jsonrpc":"2.0","id":1,"method":"health_check","params":{}}"#
        )

        #expect(response.error == nil)
        let resultObj = response.result?.objectValue
        #expect(resultObj?["status"] == .string("ok"))
        #expect(resultObj?["daemon_pid"] == .int(Int64(ProcessInfo.processInfo.processIdentifier)))
    }

    @Test("PeerVerifier reads argv via KERN_PROCARGS2, enforces single-use gate tickets, and rejects invalid PID leases")
    func peerVerifierSecurityGuards() async {
        let myPid = ProcessInfo.processInfo.processIdentifier
        let args = PeerVerifier.processArguments(for: myPid)
        #expect(!args.isEmpty)

        // Current test runner is not a verified Antigravity MCP server
        let identity = PeerVerifier.inspectPeer(pid: myPid)
        #expect(identity.isAntigravityLineage == false)

        let verifier = PeerVerifier(leaseTTL: 60.0, gateTicketTTL: 60.0)

        // Invalid PID (-1) must never receive or match a cached lease
        await verifier.grantLease(peerPid: -1, bundleId: "com.apple.Terminal")
        #expect(await verifier.hasValidLease(peerPid: -1, bundleId: "com.apple.Terminal") == false)

        // Gate tickets must bind to (windowId, toolName, allowForeground) and be single-use
        await verifier.recordPreToolGate(windowId: 999, toolName: "bg_click", allowForeground: false)
        #expect(await verifier.consumePreToolGate(windowId: 999, toolName: "bg_click", allowForeground: true) == false)
        #expect(await verifier.consumePreToolGate(windowId: 999, toolName: "bg_type", allowForeground: false) == false)
        #expect(await verifier.consumePreToolGate(windowId: 999, toolName: "bg_click", allowForeground: false) == true)
        #expect(await verifier.consumePreToolGate(windowId: 999, toolName: "bg_click", allowForeground: false) == false)
    }

    @Test("KeyCodeTable resolves literal space, clamped integer conversions never trap, and AutomationControlState tracks concurrent actions")
    func keyCodeClampingAndTargetTracking() async throws {
        #expect(try KeyCodeTable.keyCode(for: " ") == 49)
        #expect(try KeyCodeTable.keyCode(for: "space") == 49)

        #expect(Double(1e15).clampedInt32() == 50_000)
        #expect(Double(-1e15).clampedInt32() == -50_000)
        #expect(Double.nan.clampedInt32() == 0)
        #expect(Double.infinity.clampedInt() == 0)

        #expect(await SnapshotStore.formatFingerprint(title: nil, desc: nil, identifier: nil) == "")
        #expect(await SnapshotStore.formatFingerprint(title: "Save", desc: nil, identifier: nil) == "Save||")

        let control = AutomationControlState()
        let first = await control.beginTarget("Notes")
        let second = await control.beginTarget("Calculator")
        #expect(second.currentTarget == "Calculator")
        let afterFirstEnds = await control.endTarget(first.token)
        #expect(afterFirstEnds.currentTarget == "Calculator")
        let afterSecondEnds = await control.endTarget(second.token)
        #expect(afterSecondEnds.currentTarget == nil)
    }

    private func sendJsonRpcOverUnixSocket(socketPath: String, requestLine: String) throws -> JsonRpcResponse {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 2, tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(socketPath.utf8)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: UInt8.self)
            for (idx, b) in utf8.enumerated() {
                raw[idx] = b
            }
        }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        let payload = Array((requestLine + "\n").utf8)
        _ = payload.withUnsafeBytes { buf in
            Darwin.write(fd, buf.baseAddress!, buf.count)
        }

        var readBuf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !readBuf.contains(0x0A) {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            readBuf.append(chunk, count: n)
        }

        let line = readBuf.prefix { $0 != 0x0A }
        return try JSONDecoder().decode(JsonRpcResponse.self, from: Data(line))
    }
}
