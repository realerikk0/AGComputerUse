import Darwin
import Dispatch
import Foundation

public enum UnixSocketServerError: Error, Sendable {
    case socketPathTooLong(String)
    case socketCreationFailed(errno: Int32)
    case bindFailed(errno: Int32, path: String)
    case listenFailed(errno: Int32)
}

public actor ActivityTracker {
    private var inFlightCount: Int = 0
    private var lastActivity: Date = Date()

    public init() {}

    public func beginRequest() {
        inFlightCount += 1
        lastActivity = Date()
    }

    public func endRequest() {
        inFlightCount = max(0, inFlightCount - 1)
        lastActivity = Date()
    }

    public func recordConnectionEvent() {
        lastActivity = Date()
    }

    public func isIdle(exceeding timeoutSeconds: TimeInterval) -> Bool {
        inFlightCount == 0 && Date().timeIntervalSince(lastActivity) >= timeoutSeconds
    }
}

/// Concurrent `AF_UNIX` `SOCK_STREAM` NDJSON server.
/// Safely unlinks stale `daemon.sock` (caller MUST hold `SingletonLock` first!),
/// enforces `0600` permissions + `getpeereid` same-UID verification, extracts `LOCAL_PEERPID`,
/// and dispatches JSON-RPC lines with bounded non-deadlocking writes.
public final class UnixSocketServer: @unchecked Sendable {
    private let socketPath: String
    private let router: RpcRouter
    public let activityTracker = ActivityTracker()

    private let acceptQueue = DispatchQueue(label: "com.agcomputeruse.daemon.socket-accept", qos: .userInitiated)
    private let stateLock = NSLock()
    private var listenFd: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var activeSessions: [UUID: ClientConnectionSession] = [:]
    private var isStopped = false

    public init(socketPath: String, router: RpcRouter) {
        self.socketPath = socketPath
        self.router = router
    }

    public func start() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard listenFd < 0 else { return }

        // Safely remove stale socket file (SingletonLock guarantees no live owner)
        _ = Darwin.unlink(socketPath)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8Path = Array(socketPath.utf8)
        let maxSunPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8Path.count < maxSunPath else {
            throw UnixSocketServerError.socketPathTooLong(socketPath)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw UnixSocketServerError.socketCreationFailed(errno: errno)
        }

        // Prevent SIGPIPE on abrupt client disconnects
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            let rawPtr = UnsafeMutableRawPointer(sunPathPtr).assumingMemoryBound(to: UInt8.self)
            rawPtr.initialize(repeating: 0, count: maxSunPath)
            for (idx, byte) in utf8Path.enumerated() {
                rawPtr[idx] = byte
            }
        }

        let previousUmask = Darwin.umask(0o077)
        let bindResult = withUnsafePointer(to: &addr) { addrPtr in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        _ = Darwin.umask(previousUmask)

        if bindResult != 0 {
            let err = errno
            Darwin.close(fd)
            throw UnixSocketServerError.bindFailed(errno: err, path: socketPath)
        }

        _ = Darwin.chmod(socketPath, mode_t(0o600))

        if Darwin.listen(fd, 32) != 0 {
            let err = errno
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw UnixSocketServerError.listenFailed(errno: err)
        }

        let currentFlags = Darwin.fcntl(fd, F_GETFL, 0)
        _ = Darwin.fcntl(fd, F_SETFL, currentFlags | O_NONBLOCK)

        self.listenFd = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self, fd] in
            self?.acceptPendingClients(listenFd: fd)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        self.acceptSource = source
        source.resume()
    }

    public func stop() {
        stateLock.lock()
        let alreadyStopped = isStopped
        isStopped = true
        let sessionsToClose = Array(activeSessions.values)
        activeSessions.removeAll()
        let source = acceptSource
        acceptSource = nil
        let fdToClose = listenFd
        listenFd = -1
        stateLock.unlock()

        guard !alreadyStopped else { return }
        for s in sessionsToClose {
            s.forceClose()
        }
        if let source {
            source.cancel()
        } else if fdToClose >= 0 {
            Darwin.close(fdToClose)
        }
        _ = Darwin.unlink(socketPath)
    }

    private func isServerStopped() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isStopped
    }

    private func acceptPendingClients(listenFd: Int32) {
        while !isServerStopped() {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.accept(listenFd, saPtr, &clientLen)
                }
            }

            if clientFd < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK {
                    break
                }
                if err == EINTR {
                    continue
                }
                break
            }

            // Defense-in-depth: verify connecting peer has the exact same effective UID as this daemon
            var peerUid: uid_t = 0
            var peerGid: gid_t = 0
            if Darwin.getpeereid(clientFd, &peerUid, &peerGid) != 0 || peerUid != Darwin.geteuid() {
                Darwin.close(clientFd)
                continue
            }

            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            var peerPid: pid_t = -1
            var pidLen = socklen_t(MemoryLayout<pid_t>.size)
            if Darwin.getsockopt(clientFd, SOL_LOCAL, LOCAL_PEERPID, &peerPid, &pidLen) != 0 {
                peerPid = -1
            }

            Task {
                await self.activityTracker.recordConnectionEvent()
            }

            let sessionId = UUID()
            let session = ClientConnectionSession(
                id: sessionId,
                fd: clientFd,
                peerPid: peerPid,
                router: router,
                activityTracker: activityTracker,
                onClose: { [weak self] closedId in
                    guard let self else { return }
                    self.stateLock.lock()
                    self.activeSessions.removeValue(forKey: closedId)
                    self.stateLock.unlock()
                }
            )
            stateLock.lock()
            if isStopped {
                stateLock.unlock()
                session.forceClose()
                break
            }
            activeSessions[sessionId] = session
            stateLock.unlock()
            session.start()
        }
    }
}

private final class ClientConnectionSession: @unchecked Sendable {
    private static let writeTimeoutSeconds: TimeInterval = 2.0

    private let id: UUID
    private let fd: Int32
    private let peerPid: pid_t
    private let router: RpcRouter
    private let activityTracker: ActivityTracker
    private let onClose: @Sendable (UUID) -> Void
    private let ioQueue: DispatchQueue
    private let writeQueue: DispatchQueue
    private let stateLock = NSLock()
    private var readSource: DispatchSourceRead?
    private var receiveBuffer = Data()
    private var closed = false
    private var fdClosed = false

    init(
        id: UUID,
        fd: Int32,
        peerPid: pid_t,
        router: RpcRouter,
        activityTracker: ActivityTracker,
        onClose: @escaping @Sendable (UUID) -> Void
    ) {
        self.id = id
        self.fd = fd
        self.peerPid = peerPid
        self.router = router
        self.activityTracker = activityTracker
        self.onClose = onClose
        self.ioQueue = DispatchQueue(label: "com.agcomputeruse.daemon.client.read.\(fd)", qos: .userInitiated)
        self.writeQueue = DispatchQueue(label: "com.agcomputeruse.daemon.client.write.\(fd)", qos: .userInitiated)
    }

    var isOpen: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return !closed
    }

    func start() {
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.handleReadable()
        }
        // Close the file descriptor strictly AFTER readSource finishes AND all queued writes finish.
        source.setCancelHandler { [self] in
            self.writeQueue.async {
                self.closeFdOnce()
            }
        }

        stateLock.lock()
        if closed {
            stateLock.unlock()
            source.cancel()
            return
        }
        self.readSource = source
        stateLock.unlock()
        source.resume()
    }

    private func closeFdOnce() {
        stateLock.lock()
        let shouldClose = !fdClosed
        fdClosed = true
        stateLock.unlock()
        if shouldClose {
            Darwin.close(fd)
        }
    }

    private func handleReadable() {
        var temp = [UInt8](repeating: 0, count: 65_536)
        while isOpen {
            let bytesRead = Darwin.read(fd, &temp, temp.count)
            if bytesRead > 0 {
                receiveBuffer.append(temp, count: bytesRead)
                if receiveBuffer.count > DaemonConstants.maxJsonRpcFrameBytes {
                    let errResp = JsonRpcResponse.failure(
                        id: .null,
                        error: DaemonRpcError.invalidRequest("Frame exceeds 16 MiB limit.").rpcError
                    )
                    sendResponse(errResp)
                    closeSession()
                    return
                }
                drainCompleteLines()
            } else if bytesRead == 0 {
                closeSession()
                return
            } else {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK {
                    break
                }
                if err == EINTR {
                    continue
                }
                closeSession()
                return
            }
        }
    }

    private func drainCompleteLines() {
        while let newlineIndex = receiveBuffer.firstIndex(of: 0x0A) {
            let lineData = Data(receiveBuffer[receiveBuffer.startIndex..<newlineIndex])
            receiveBuffer.removeSubrange(receiveBuffer.startIndex...newlineIndex)

            let trimmed = lineData.drop { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
            if trimmed.isEmpty { continue }

            let peer = self.peerPid
            let router = self.router
            let tracker = self.activityTracker
            let payload = Data(trimmed)
            Task { [weak self] in
                await tracker.beginRequest()
                let response = await router.handleRawLine(
                    payload,
                    peerPid: peer,
                    isClientConnected: { [weak self] in self?.isOpen ?? false }
                )
                await tracker.endRequest()
                if let response {
                    self?.sendResponse(response)
                }
            }
        }
    }

    /// Enqueues serialized non-blocking writes onto `writeQueue` (never blocking Swift's cooperative
    /// thread pool or holding `stateLock` while waiting for socket writability).
    private func sendResponse(_ response: JsonRpcResponse) {
        let encoder = JSONEncoder()
        guard var payload = try? encoder.encode(response) else { return }
        payload.append(0x0A) // NDJSON newline
        let frame = payload

        writeQueue.async { [weak self] in
            self?.writePayloadBounded(frame)
        }
    }

    private func writePayloadBounded(_ payload: Data) {
        let deadline = Date().addingTimeInterval(Self.writeTimeoutSeconds)
        var shouldCloseOnFailure = false

        payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                guard isOpen else { return }

                let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if written > 0 {
                    offset += written
                    continue
                }

                let err = errno
                if written < 0 && err == EINTR {
                    continue
                }

                if written < 0 && (err == EAGAIN || err == EWOULDBLOCK) {
                    let remainingMs = Int32(max(0.0, deadline.timeIntervalSinceNow * 1000.0))
                    if remainingMs <= 0 {
                        shouldCloseOnFailure = true
                        return
                    }
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = Darwin.poll(&pfd, 1, min(remainingMs, 50))
                    continue
                }

                shouldCloseOnFailure = true
                return
            }
        }

        if shouldCloseOnFailure {
            closeSession()
        }
    }

    func forceClose() {
        closeSession()
    }

    private func closeSession() {
        stateLock.lock()
        let alreadyClosed = closed
        closed = true
        let src = readSource
        readSource = nil
        stateLock.unlock()
        guard !alreadyClosed else { return }
        if let src {
            src.cancel()
        } else {
            // start() had not installed readSource yet; close fd cleanly on writeQueue
            writeQueue.async { [self] in
                self.closeFdOnce()
            }
        }
        onClose(id)
    }
}
