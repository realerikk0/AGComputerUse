import AppKit
import Darwin
import Dispatch
import Foundation

@MainActor
public final class DaemonRuntime {
    private let paths: RuntimePaths
    private let singletonLock: SingletonLock
    private var socketServer: UnixSocketServer?
    private var statusBarController: StatusBarController?
    private var signalSources: [DispatchSourceSignal] = []
    private var idleWatchTask: Task<Void, Never>?
    private let idleTimeoutSeconds: TimeInterval
    private let enableMenuBar: Bool
    private var shuttingDown = false

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        let resolvedPaths = RuntimePaths(environment: environment)
        self.paths = resolvedPaths
        self.singletonLock = SingletonLock(lockPath: resolvedPaths.daemonLockPath)
        if let customIdle = environment["AG_CU_IDLE_TIMEOUT_SECONDS"],
           let parsed = Double(customIdle), parsed > 0 {
            self.idleTimeoutSeconds = parsed
        } else {
            self.idleTimeoutSeconds = DaemonConstants.defaultIdleTimeoutSeconds
        }
        self.enableMenuBar = (environment["AG_CU_NO_MENUBAR"] != "1")
    }

    /// Acquires `daemon.lock` before binding `daemon.sock`.
    /// Returns `nil` when started successfully, or a non-nil process exit code if startup should exit immediately
    /// (e.g., `DaemonExitCode.alreadyRunning = 42` when another healthy instance already owns `daemon.lock`).
    public func start() -> Int32? {
        do {
            try paths.ensureDirectoriesExist()
        } catch {
            FileHandle.standardError.write(
                Data("[AGComputerUseDaemon] Failed to initialize runtime directories: \(error)\n".utf8)
            )
            return DaemonExitCode.startupFailure
        }

        do {
            try singletonLock.acquire()
        } catch SingletonLockError.alreadyRunning(let ownerPid) {
            let pidNote = ownerPid.map { " (owner pid=\($0))" } ?? ""
            FileHandle.standardError.write(
                Data("[AGComputerUseDaemon] Another instance already holds daemon.lock\(pidNote); exiting cleanly with code \(DaemonExitCode.alreadyRunning).\n".utf8)
            )
            return DaemonExitCode.alreadyRunning
        } catch {
            FileHandle.standardError.write(
                Data("[AGComputerUseDaemon] Failed to acquire daemon.lock: \(error)\n".utf8)
            )
            return DaemonExitCode.startupFailure
        }

        // Initialize SkyLight/HIServices dynamic bridge eagerly so health_check is instant
        _ = SkyLightBridge.shared

        if enableMenuBar {
            let bar = StatusBarController { [weak self] in
                Task { @MainActor in
                    self?.shutdown(exitCode: DaemonExitCode.clean)
                }
            }
            bar.install()
            self.statusBarController = bar
        }

        let policyEngine = PolicyEngine(policyFileURL: paths.policyFileURL)
        let router = RpcRouter(
            paths: paths,
            policyEngine: policyEngine,
            onStatusChange: { [weak self] activeTarget, paused in
                Task { @MainActor in
                    self?.statusBarController?.updateActivity(targetApp: activeTarget, paused: paused)
                }
            }
        )

        let server = UnixSocketServer(socketPath: paths.socketPath, router: router)
        do {
            try server.start()
        } catch {
            FileHandle.standardError.write(
                Data("[AGComputerUseDaemon] Failed to bind Unix socket at \(paths.socketPath): \(error)\n".utf8)
            )
            singletonLock.release()
            return DaemonExitCode.startupFailure
        }
        self.socketServer = server

        installSignalHandlers()
        startIdleMonitor(server: server)

        FileHandle.standardError.write(
            Data("[AGComputerUseDaemon] Ready pid=\(ProcessInfo.processInfo.processIdentifier) socket=\(paths.socketPath)\n".utf8)
        )
        return nil
    }

    public func shutdown(exitCode: Int32) {
        guard !shuttingDown else { return }
        shuttingDown = true

        idleWatchTask?.cancel()
        idleWatchTask = nil

        for src in signalSources {
            src.cancel()
        }
        signalSources.removeAll()

        socketServer?.stop()
        socketServer = nil
        singletonLock.release()

        Darwin.exit(exitCode)
    }

    private func installSignalHandlers() {
        Darwin.signal(SIGINT, SIG_IGN)
        Darwin.signal(SIGTERM, SIG_IGN)

        for sig in [SIGINT, SIGTERM] {
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.shutdown(exitCode: DaemonExitCode.clean)
                }
            }
            src.resume()
            signalSources.append(src)
        }
    }

    private func startIdleMonitor(server: UnixSocketServer) {
        let timeout = self.idleTimeoutSeconds
        idleWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(min(15.0, max(1.0, timeout / 4.0))))
                if Task.isCancelled { break }
                if await server.activityTracker.isIdle(exceeding: timeout) {
                    FileHandle.standardError.write(
                        Data("[AGComputerUseDaemon] Idle timeout (\(timeout.clampedInt(min: 1, max: 86_400))s) reached; shutting down cleanly.\n".utf8)
                    )
                    self?.shutdown(exitCode: DaemonExitCode.clean)
                    break
                }
            }
        }
    }
}
