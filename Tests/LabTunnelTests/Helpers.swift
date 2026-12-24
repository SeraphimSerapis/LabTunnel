import Darwin
import Foundation
import LabTunnelControl
import XCTest

func makeFakeSSH(script: String = "#!/bin/sh\nexec sleep 30\n", owner: XCTestCase? = nil) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("fake-ssh-\(UUID().uuidString)")
    try script.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    owner?.addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
}

func temporaryStoreURL(owner: XCTestCase? = nil) -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lt-\(UUID())")
    owner?.addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return dir.appendingPathComponent("tunnels.json")
}

/// Unix socket paths are capped at 104 bytes, which `$TMPDIR` can exceed.
func shortSocketURL(_ prefix: String = "lt") -> URL {
    URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString.prefix(8)).sock")
}

func freeLocalPort() -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(fd, $0, len); _ = getsockname(fd, $0, &len) }
    }
    return Int(UInt16(bigEndian: addr.sin_port))
}

func makeIPv4Listener(address: String = "127.0.0.1") -> (fd: Int32, port: Int) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr(address)
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(fd, $0, len); listen(fd, 4); _ = getsockname(fd, $0, &len) }
    }
    return (fd, Int(UInt16(bigEndian: addr.sin_port)))
}

func makeIPv6Listener(address: in6_addr) -> (fd: Int32, port: Int) {
    let fd = socket(AF_INET6, SOCK_STREAM, 0)
    var v6only: Int32 = 1
    setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in6()
    addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    addr.sin6_family = sa_family_t(AF_INET6)
    addr.sin6_addr = address
    var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
    withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(fd, $0, len); listen(fd, 4); _ = getsockname(fd, $0, &len) }
    }
    return (fd, Int(UInt16(bigEndian: addr.sin6_port)))
}

func serveOnce(_ listener: Int32, _ behavior: @escaping @Sendable (Int32) -> Void) {
    DispatchQueue.global().async {
        let client = accept(listener, nil, nil)
        if client >= 0 { behavior(client) }
    }
}

func makeFakeBundleAndHome(helper: Bool = true, version: String? = nil) throws -> (root: URL, bundle: URL, otherBundle: URL, home: URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lt-bundle-\(UUID())")
    let bundle = root.appendingPathComponent("LabTunnel.app")
    let other = root.appendingPathComponent("Other.app")
    let home = root.appendingPathComponent("home")
    let fm = FileManager.default
    for (idx, b) in [bundle, other].enumerated() {
        try fm.createDirectory(at: b.appendingPathComponent("Contents/Helpers"), withIntermediateDirectories: true)
        try fm.createDirectory(at: b.appendingPathComponent("Contents/Resources/skill"), withIntermediateDirectories: true)
        if helper || idx == 1 {
            let h = AgentSetup.helperURL(in: b)
            try "#!/bin/sh\n".write(to: h, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: h.path)
        }
        try "skill v1".write(to: AgentSetup.skillSourceURL(in: b), atomically: true, encoding: .utf8)
    }
    if let version {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>\(version)</string></dict></plist>
        """
        try plist.write(to: bundle.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
    }
    try fm.createDirectory(at: home, withIntermediateDirectories: true)
    return (root, bundle, other, home)
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withValue<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&value) } }
}

final class MockControlServer: @unchecked Sendable {
    let socketURL: URL
    private let fd: Int32
    private let source: DispatchSourceRead
    private let queue = DispatchQueue(label: "test.mock.control", attributes: .concurrent)

    init(handler: @escaping @Sendable (ControlRequest) -> ControlResponse) throws {
        socketURL = shortSocketURL("lt-mock")
        fd = try UnixSocket.listen(path: socketURL.path)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "test.mock.accept"))
        let serverFD = fd, workQueue = queue
        source.setEventHandler {
            let client = accept(serverFD, nil, nil)
            guard client >= 0 else { return }
            workQueue.async {
                defer { close(client) }
                UnixSocket.configure(client, timeoutSeconds: 5)
                guard let line = UnixSocket.readLine(client) else { return }
                let resp = (try? JSONDecoder().decode(ControlRequest.self, from: line)).map(handler)
                    ?? .failure("usage", "bad json")
                if let payload = try? JSONEncoder().encode(resp) { UnixSocket.writeLine(client, payload) }
            }
        }
        source.setCancelHandler { close(serverFD) }
        source.resume()
        self.source = source
    }

    func stop() { source.cancel(); unlink(socketURL.path) }
}
