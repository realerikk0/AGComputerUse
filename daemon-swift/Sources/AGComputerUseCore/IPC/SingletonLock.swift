import Foundation
import Darwin

@_silgen_name("flock")
private func c_flock(_ fd: Int32, _ operation: Int32) -> Int32

public enum SingletonLockError: Error, Sendable {
    case alreadyRunning(existingPid: Int32?)
    case openFailed(errno: Int32, path: String)
    case lockFailed(errno: Int32, path: String)
}

/// Exclusive `flock(2)` guard held for the entire lifetime of `AGComputerUseDaemon`.
/// Guarantees that at most one daemon binds `daemon.sock` and cleans up stale sockets safely.
public final class SingletonLock: @unchecked Sendable {
    private let lockPath: String
    private var fd: Int32 = -1
    private let lock = NSLock()

    public init(lockPath: String) {
        self.lockPath = lockPath
    }

    public func acquire() throws {
        lock.lock()
        defer { lock.unlock() }

        guard fd < 0 else { return }

        let openedFd = Darwin.open(lockPath, O_CREAT | O_RDWR, mode_t(0o600))
        if openedFd < 0 {
            throw SingletonLockError.openFailed(errno: errno, path: lockPath)
        }

        if c_flock(openedFd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            let existingPid = Self.readOwnerPid(fd: openedFd)
            Darwin.close(openedFd)
            if err == EWOULDBLOCK || err == EAGAIN {
                throw SingletonLockError.alreadyRunning(existingPid: existingPid)
            }
            throw SingletonLockError.lockFailed(errno: err, path: lockPath)
        }

        // We own the exclusive kernel lock. Truncate and record our metadata.
        _ = Darwin.ftruncate(openedFd, 0)
        _ = Darwin.lseek(openedFd, 0, SEEK_SET)
        let meta: [String: String] = [
            "pid": String(ProcessInfo.processInfo.processIdentifier),
            "version": DaemonConstants.version,
            "started_at": ISO8601DateFormatter().string(from: Date())
        ]
        if let json = try? JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys]) {
            json.withUnsafeBytes { rawBuf in
                if let base = rawBuf.baseAddress {
                    _ = Darwin.write(openedFd, base, rawBuf.count)
                }
            }
        }
        _ = Darwin.fsync(openedFd)
        self.fd = openedFd
    }

    public func release() {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 else { return }
        _ = c_flock(fd, LOCK_UN)
        Darwin.close(fd)
        fd = -1
    }

    deinit {
        release()
    }

    private static func readOwnerPid(fd: Int32) -> Int32? {
        _ = Darwin.lseek(fd, 0, SEEK_SET)
        var buf = [UInt8](repeating: 0, count: 512)
        let n = Darwin.read(fd, &buf, buf.count)
        guard n > 0 else { return nil }
        let data = Data(buf.prefix(n))
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let pidStr = obj["pid"] as? String, let pid = Int32(pidStr) {
            return pid
        }
        if let pidNum = obj["pid"] as? Int {
            return Int32(pidNum)
        }
        return nil
    }
}
