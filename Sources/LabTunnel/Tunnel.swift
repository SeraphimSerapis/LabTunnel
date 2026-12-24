import Darwin
import Foundation

enum Scheme: String, Codable, CaseIterable, Identifiable {
    case http, https, tcp
    var id: String { rawValue }
    var label: String { self == .tcp ? "TCP" : rawValue.uppercased() }
}

/// One saved forward: `127.0.0.1:localPort` -> `host`'s `remoteHost:remotePort`.
struct Tunnel: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var host: String
    var remotePort: Int
    var localPort: Int
    var scheme: Scheme = .http
    var group: String = ""
    var connectOnLaunch = false
    /// When false, fail instead of picking another port (for fixed OAuth redirect URIs).
    var useFreePortIfBusy = false
    var remoteHost: String = "127.0.0.1"

    /// Canonical key for name and group comparisons (avoids locale/sharp-s discrepancies).
    static func normalizedKey(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func url(localPort: Int) -> URL? {
        scheme == .tcp ? nil : URL(string: "\(scheme.rawValue)://127.0.0.1:\(localPort)")
    }

    /// Plain String so SwiftUI `Text` never inserts locale thousands separators into port numbers.
    func route(localPort: Int) -> String {
        remoteHost == "127.0.0.1"
            ? "\(host):\(remotePort) → localhost:\(localPort)"
            : "\(host) → \(remoteHost):\(remotePort) → localhost:\(localPort)"
    }

    func sameConnection(as other: Tunnel) -> Bool {
        host == other.host && remoteHost == other.remoteHost && remotePort == other.remotePort
            && localPort == other.localPort && useFreePortIfBusy == other.useFreePortIfBusy
    }

    /// Arguments for `/usr/bin/ssh`. ControlMaster is disabled so `ssh` never hands the forward
    /// to a shared master and exits before we can manage its lifecycle.
    func sshArguments(localPort: Int) -> [String] {
        let target = remoteHost.contains(":") && !(remoteHost.hasPrefix("[") && remoteHost.hasSuffix("]"))
            ? "[\(remoteHost)]" : remoteHost
        return [
            "-N", "-a", "-x",
            "-o", "BatchMode=yes", "-o", "ControlMaster=no", "-o", "ControlPath=none",
            "-o", "ConnectTimeout=10", "-o", "ExitOnForwardFailure=yes",
            "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
            "-L", "127.0.0.1:\(localPort):\(target):\(remotePort)", "--", host,
        ]
    }

    static func validate(
        name: String, host: String, remoteHost: String = "127.0.0.1", remotePort: Int?, localPort: Int?
    ) -> String? {
        let hasControl: (String) -> Bool = {
            $0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty { return "Name is required." }
        if hasControl(trimmedName) { return "Name contains invalid characters." }

        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedHost.isEmpty || trimmedHost.hasPrefix("-")
            || trimmedHost.contains(where: \.isWhitespace) || hasControl(trimmedHost) {
            return "Host is not a valid SSH destination."
        }

        let target = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if target.isEmpty || target.hasPrefix("-") || hasControl(target)
            || target.contains(where: { $0.isWhitespace || $0 == "/" || $0 == ";" }) {
            return "Remote host is not valid."
        }
        if target.contains("[") || target.contains("]") || target.contains(":") {
            let unbracketed: Substring
            if target.hasPrefix("[") && target.hasSuffix("]") {
                unbracketed = target.dropFirst().dropLast()
            } else if !target.contains("[") && !target.contains("]") {
                unbracketed = target[...]
            } else {
                return "Remote host is not valid."
            }
            let ipPart: Substring
            if let pct = unbracketed.firstIndex(of: "%") {
                let zone = unbracketed[unbracketed.index(after: pct)...]
                guard !zone.isEmpty,
                      !zone.contains(where: { $0 == ":" || $0 == "[" || $0 == "]" || $0 == "%" }) else {
                    return "Remote host is not valid."
                }
                ipPart = unbracketed[..<pct]
            } else {
                ipPart = unbracketed
            }
            var addr6 = in6_addr()
            guard inet_pton(AF_INET6, String(ipPart), &addr6) == 1 else {
                return "Remote host is not valid."
            }
        }

        guard let remotePort, (1...65535).contains(remotePort) else { return "Remote port must be 1-65535." }
        guard let localPort, (1...65535).contains(localPort) else { return "Local port must be 1-65535." }
        return nil
    }
}

extension Tunnel {
    private enum CodingKeys: String, CodingKey {
        case id, name, host, remotePort, localPort, scheme, group, connectOnLaunch, useFreePortIfBusy, remoteHost
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        host = try c.decode(String.self, forKey: .host)
        remotePort = try c.decode(Int.self, forKey: .remotePort)
        localPort = try c.decode(Int.self, forKey: .localPort)
        scheme = try c.decodeIfPresent(Scheme.self, forKey: .scheme) ?? .http
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
        connectOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .connectOnLaunch) ?? false
        useFreePortIfBusy = try c.decodeIfPresent(Bool.self, forKey: .useFreePortIfBusy) ?? false
        remoteHost = try c.decodeIfPresent(String.self, forKey: .remoteHost) ?? "127.0.0.1"
    }
}

enum TunnelState: Equatable {
    case idle, connecting, connected, reconnecting, failed(String)

    var isActive: Bool {
        switch self {
        case .connecting, .connected, .reconnecting: true
        case .idle, .failed: false
        }
    }

    var name: String {
        switch self {
        case .idle: "idle"
        case .connecting: "connecting"
        case .connected: "connected"
        case .reconnecting: "reconnecting"
        case .failed: "failed"
        }
    }

    var errorMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

enum RemoteStatus: String {
    case unknown, listening, notListening
}

struct TunnelSection: Identifiable {
    let name: String
    let tunnels: [Tunnel]
    var id: String { name }
}
