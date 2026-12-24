import Foundation
import LabTunnelControl

enum CheckLevel: String, Encodable, Equatable { case ok, warn, fail }
struct DoctorCheck: Encodable, Equatable {
    let name: String
    let level: CheckLevel
    let detail: String
}

struct DoctorReport: Encodable, Equatable {
    let ok: Bool
    let checks: [DoctorCheck]
}

struct VersionReport: Encodable, Equatable {
    let ok: Bool
    let version: String
    let appVersion: String?
}

enum Rendering {
    static func json(_ response: ControlResponse) -> String { jsonValue(response) }

    static func jsonValue<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(value)) ?? Data(), as: UTF8.self)
    }

    static func bytes(_ count: Int) -> String { ByteFormat.bytes(count) }

    static func uptime(_ seconds: Int) -> String {
        let s = max(0, seconds), d = s / 86_400, h = (s % 86_400) / 3_600, m = (s % 3_600) / 60, sec = s % 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m \(sec)s" }
        return "\(sec)s"
    }

    static func remoteTarget(_ t: TunnelStatus) -> String {
        if let rh = t.remoteHost, !rh.isEmpty, rh != "127.0.0.1" { return "\(t.host) -> \(rh):\(t.remotePort)" }
        return "\(t.host):\(t.remotePort)"
    }

    static func local(_ t: TunnelStatus) -> String { "127.0.0.1:\(t.activeLocalPort ?? t.localPort)" }

    static func stateText(_ t: TunnelStatus) -> String {
        if t.state == "connected" && t.remote == "notListening" { return "connected (remote port closed)" }
        if let error = t.error, t.state == "failed" { return "failed: \(error)" }
        return t.state
    }

    static func table(_ tunnels: [TunnelStatus]) -> String {
        guard !tunnels.isEmpty else { return "No tunnels." }
        let header = ["NAME", "TARGET", "LOCAL", "TYPE", "GROUP", "STATE"]
        let rows = tunnels.map { [$0.name, remoteTarget($0), local($0), $0.scheme, $0.group.isEmpty ? "-" : $0.group, stateText($0)] }
        let allRows = [header] + rows
        let widths = header.indices.map { col in allRows.map { $0[col].count }.max() ?? 0 }
        return allRows.map { row in
            zip(row, widths).map { cell, width in cell + String(repeating: " ", count: max(0, width - cell.count)) }
                .joined(separator: "  ").trimmingCharacters(in: .whitespaces)
        }.joined(separator: "\n")
    }

    static func detail(_ t: TunnelStatus) -> String {
        var lines = [
            "name:      \(t.name)", "id:        \(t.id)", "target:    \(remoteTarget(t))",
            "local:     \(local(t))", "type:      \(t.scheme)", "group:     \(t.group.isEmpty ? "-" : t.group)",
            "state:     \(stateText(t))",
        ]
        if let url = t.url { lines.append("url:       \(url)") }
        if t.state == "connected" {
            lines.append("remote:    \(t.remote)")
            if let uptimeSeconds = t.uptimeSeconds { lines.append("uptime:    \(uptime(uptimeSeconds))") }
            let upRate = ByteFormat.clampedRate(t.traffic.upRate)
            let downRate = ByteFormat.clampedRate(t.traffic.downRate)
            let rate = upRate >= 1 || downRate >= 1
            let up = rate ? "\(bytes(t.traffic.up)) (\(bytes(upRate))/s)" : bytes(t.traffic.up)
            let down = rate ? "\(bytes(t.traffic.down)) (\(bytes(downRate))/s)" : bytes(t.traffic.down)
            lines.append("traffic:   up \(up), down \(down)")
        }
        return lines.joined(separator: "\n")
    }

    static func summary(verb: String, _ t: TunnelStatus) -> String { "\(verb) \(t.name) (\(remoteTarget(t)) -> \(local(t)))" }

    static func connectResult(_ t: TunnelStatus) -> String {
        switch t.state {
        case "connected":
            return "connected \(t.name) \(t.url ?? local(t))"
                + (t.remote == "notListening" ? " (warning: nothing is listening on the remote port)" : "")
        case "failed": return "failed \(t.name): \(t.error ?? "unknown error")"
        default: return "\(t.state) \(t.name)"
        }
    }

    static func hosts(_ hosts: [String]) -> String { hosts.isEmpty ? "No hosts found in ~/.ssh/config." : hosts.joined(separator: "\n") }
    static func doctor(_ report: DoctorReport) -> String { report.checks.map { "[\($0.level.rawValue)] \($0.name): \($0.detail)" }.joined(separator: "\n") }
}
