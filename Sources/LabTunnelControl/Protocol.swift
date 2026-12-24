import Foundation

public struct TunnelFields: Codable, Equatable, Sendable {
    public var name: String?
    public var host: String?
    public var remotePort: Int?
    public var localPort: Int?
    public var scheme: String?
    public var group: String?
    public var connectOnLaunch: Bool?
    public var useFreePortIfBusy: Bool?
    public var remoteHost: String?

    public init(
        name: String? = nil, host: String? = nil, remotePort: Int? = nil, localPort: Int? = nil,
        scheme: String? = nil, group: String? = nil, connectOnLaunch: Bool? = nil,
        useFreePortIfBusy: Bool? = nil, remoteHost: String? = nil
    ) {
        self.name = name
        self.host = host
        self.remotePort = remotePort
        self.localPort = localPort
        self.scheme = scheme
        self.group = group
        self.connectOnLaunch = connectOnLaunch
        self.useFreePortIfBusy = useFreePortIfBusy
        self.remoteHost = remoteHost
    }

    public var isEmpty: Bool { self == TunnelFields() }
}

public struct ControlRequest: Codable, Equatable, Sendable {
    public var command: String
    public var targets: [String]
    public var group: String?
    public var all: Bool
    public var fields: TunnelFields
    public var connect: Bool
    public var timeout: Double?

    public init(
        command: String, targets: [String] = [], group: String? = nil, all: Bool = false,
        fields: TunnelFields = TunnelFields(), connect: Bool = false, timeout: Double? = nil
    ) {
        self.command = command
        self.targets = targets
        self.group = group
        self.all = all
        self.fields = fields
        self.connect = connect
        self.timeout = timeout
    }
}

public struct TrafficStatus: Codable, Equatable, Sendable {
    public var up: Int
    public var down: Int
    public var upRate: Double
    public var downRate: Double

    public init(up: Int = 0, down: Int = 0, upRate: Double = 0, downRate: Double = 0) {
        self.up = up
        self.down = down
        self.upRate = upRate
        self.downRate = downRate
    }

    private enum CodingKeys: String, CodingKey { case up, down, upRate, downRate }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(up, forKey: .up)
        try c.encode(down, forKey: .down)
        try c.encode(upRate.isFinite ? upRate : 0, forKey: .upRate)
        try c.encode(downRate.isFinite ? downRate : 0, forKey: .downRate)
    }
}

public struct TunnelStatus: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var host: String
    public var remotePort: Int
    public var localPort: Int
    public var scheme: String
    public var group: String
    public var connectOnLaunch: Bool
    public var useFreePortIfBusy: Bool
    public var state: String
    public var error: String?
    public var activeLocalPort: Int?
    public var url: String?
    public var remote: String
    public var traffic: TrafficStatus
    public var remoteHost: String?
    public var uptimeSeconds: Int?

    public init(
        id: String, name: String, host: String, remotePort: Int, localPort: Int, scheme: String,
        group: String, connectOnLaunch: Bool, useFreePortIfBusy: Bool, state: String,
        error: String? = nil, activeLocalPort: Int? = nil, url: String? = nil,
        remote: String = "unknown", traffic: TrafficStatus = TrafficStatus(),
        remoteHost: String? = nil, uptimeSeconds: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.remotePort = remotePort
        self.localPort = localPort
        self.scheme = scheme
        self.group = group
        self.connectOnLaunch = connectOnLaunch
        self.useFreePortIfBusy = useFreePortIfBusy
        self.state = state
        self.error = error
        self.activeLocalPort = activeLocalPort
        self.url = url
        self.remote = remote
        self.traffic = traffic
        self.remoteHost = remoteHost
        self.uptimeSeconds = uptimeSeconds
    }
}

public struct ControlResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var error: String?
    public var code: String?
    public var tunnels: [TunnelStatus]
    public var hosts: [String]?
    public var version: String?

    public init(
        ok: Bool, error: String? = nil, code: String? = nil, tunnels: [TunnelStatus] = [],
        hosts: [String]? = nil, version: String? = nil
    ) {
        self.ok = ok
        self.error = error
        self.code = code
        self.tunnels = tunnels
        self.hosts = hosts
        self.version = version
    }

    public static func success(_ tunnels: [TunnelStatus] = []) -> ControlResponse {
        ControlResponse(ok: true, tunnels: tunnels)
    }

    public static func failure(_ code: String, _ message: String) -> ControlResponse {
        ControlResponse(ok: false, error: message, code: code)
    }
}

public enum ControlPaths {
    public static var defaultDirectoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LabTunnel", isDirectory: true)
    }

    /// Must stay under the 104-byte `sun_path` limit.
    public static var defaultSocketURL: URL {
        defaultDirectoryURL.appendingPathComponent("control.sock", isDirectory: false)
    }

    public static var defaultLockURL: URL {
        defaultDirectoryURL.appendingPathComponent("instance.lock", isDirectory: false)
    }

    public static let appBundleIdentifier = "dev.messerschmidt.labtunnel"
}

public enum ByteFormat {
    private static let lock = NSLock()
    private static nonisolated(unsafe) let formatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .binary
        return f
    }()

    public static func bytes(_ count: Int) -> String {
        let clamped = max(0, count)
        return clamped < 1024 ? "\(clamped) B" : lock.withLock { formatter.string(fromByteCount: Int64(clamped)) }
    }

    public static func clampedRate(_ rate: Double) -> Int {
        guard rate.isFinite, rate > 0 else { return 0 }
        return Int(min(rate, Double(Int.max / 2)))
    }
}
