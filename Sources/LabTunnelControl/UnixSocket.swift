import Darwin
import Foundation

public enum UnixSocket {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
        init(_ description: String) { self.description = description }
    }

    private static func fail(_ op: String, fd: Int32 = -1, unlinkPath: String? = nil) -> Failure {
        let msg = String(cString: strerror(errno))
        if fd >= 0 { close(fd) }
        if let unlinkPath { unlink(unlinkPath) }
        return Failure("\(op): \(msg)")
    }

    static func withUnixAddress<T>(path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) throws -> T {
        guard !path.isEmpty, !path.utf8.contains(0) else {
            throw Failure("Socket path is invalid.")
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            throw Failure("Socket path is too long: \(path)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            bytes.withUnsafeBytes { dst.baseAddress!.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return try withUnsafePointer(to: &addr) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    public static func configure(_ fd: Int32, timeoutSeconds: Int) {
        var timeout = timeval(tv_sec: max(0, timeoutSeconds), tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    public static func listen(path: String) throws -> Int32 {
        try withUnixAddress(path: path) { addr, len in
            unlink(path)
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw fail("socket") }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            guard bind(fd, addr, len) == 0 else { throw fail("bind \(path)", fd: fd) }
            guard chmod(path, 0o600) == 0 else { throw fail("chmod \(path)", fd: fd, unlinkPath: path) }
            guard Darwin.listen(fd, 16) == 0 else { throw fail("listen", fd: fd, unlinkPath: path) }
            return fd
        }
    }

    public static func connect(path: String, timeoutSeconds: Int = 10) throws -> Int32 {
        try withUnixAddress(path: path) { addr, len in
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw fail("socket") }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            configure(fd, timeoutSeconds: timeoutSeconds)
            guard Darwin.connect(fd, addr, len) == 0 else { throw fail("connect \(path)", fd: fd) }
            return fd
        }
    }

    public static func readLine(_ fd: Int32, maxBytes: Int = 1 << 20) -> Data? {
        guard maxBytes > 0 else { return nil }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while data.count <= maxBytes {
            var count: Int
            repeat { count = read(fd, &chunk, chunk.count) } while count < 0 && errno == EINTR
            if count < 0 { return nil }
            if count == 0 { return data.isEmpty ? nil : data }
            let remaining = maxBytes - data.count
            if let nl = chunk[..<count].firstIndex(of: 0x0A) {
                guard nl <= remaining else { return nil }
                data.append(chunk, count: nl)
                return data
            }
            guard count <= remaining else { return nil }
            data.append(chunk, count: count)
        }
        return nil
    }

    @discardableResult
    public static func writeLine(_ fd: Int32, _ payload: Data) -> Bool {
        var bytes = payload
        bytes.append(0x0A)
        var offset = 0
        return bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return true }
            while offset < buffer.count {
                let n = write(fd, base + offset, buffer.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
    }
}

public final class InstanceLock: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32
    private init(fd: Int32) { self.fd = fd }
    deinit { release() }

    public static func acquire(at url: URL) -> InstanceLock? {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return nil
        }
        return InstanceLock(fd: fd)
    }

    public func release() {
        let current = lock.withLock {
            let v = fd
            fd = -1
            return v
        }
        guard current >= 0 else { return }
        flock(current, LOCK_UN)
        close(current)
    }
}

public struct ControlClient: Sendable {
    public enum Failure: Error, CustomStringConvertible {
        case unreachable(String)
        case badResponse(String)

        public var description: String {
            switch self {
            case .unreachable(let reason): "LabTunnel is not reachable: \(reason)"
            case .badResponse(let reason): "Unexpected reply from LabTunnel: \(reason)"
            }
        }
    }

    public let socketURL: URL
    public init(socketURL: URL = ControlPaths.defaultSocketURL) { self.socketURL = socketURL }

    public func send(_ request: ControlRequest, timeoutSeconds: Int = 10) throws -> ControlResponse {
        let payload = try JSONEncoder().encode(request)
        let fd: Int32
        do { fd = try UnixSocket.connect(path: socketURL.path, timeoutSeconds: timeoutSeconds) }
        catch { throw Failure.unreachable("\(error)") }
        defer { close(fd) }
        guard UnixSocket.writeLine(fd, payload), let line = UnixSocket.readLine(fd) else {
            throw Failure.badResponse("no reply")
        }
        do { return try JSONDecoder().decode(ControlResponse.self, from: line) }
        catch { throw Failure.badResponse("\(error)") }
    }

    public func isRunning() -> Bool {
        (try? send(ControlRequest(command: "ping"), timeoutSeconds: 1))?.ok == true
    }
}
