import Foundation
import LabTunnelControl

@MainActor
struct ControlHandler {
    let manager: TunnelManager

    private struct Failure: Error {
        let code, message: String
    }

    func handle(_ request: ControlRequest) -> ControlResponse {
        do { return try run(request) } catch { return errorResponse(for: error) }
    }

    func errorResponse(for error: Error) -> ControlResponse {
        (error as? Failure).map { .failure($0.code, $0.message) } ?? .failure("internal", "\(error)")
    }

    func resolvedIDs(for request: ControlRequest) throws -> [UUID] {
        try selection(request, allowEmpty: false).map(\.id)
    }

    func statuses(for ids: [UUID]) -> [TunnelStatus] {
        ids.compactMap { id in manager.tunnels.first { $0.id == id }.map(status) }
    }

    private func run(_ request: ControlRequest) throws -> ControlResponse {
        switch request.command {
        case "ping": return .success([])
        case "list", "status": return .success(try selection(request, allowEmpty: true).map(status))
        case "add": return .success([status(try add(request))])
        case "update": return .success([status(try update(request))])
        case "remove":
            let targets = try selection(request, allowEmpty: false)
            let before = targets.map(status)
            targets.forEach(manager.delete)
            return .success(before)
        case "connect":
            let targets = try selection(request, allowEmpty: false)
            targets.forEach(manager.connect)
            return .success(targets.map(status))
        case "disconnect":
            let targets = try selection(request, allowEmpty: false)
            targets.forEach(manager.disconnect)
            return .success(targets.map(status))
        case "recheck":
            let targets = try selection(request, allowEmpty: false)
            targets.filter { manager.state(of: $0) == .connected }.forEach(manager.recheckRemote)
            return .success(targets.map(status))
        case "hosts": return ControlResponse(ok: true, hosts: SSHConfig.loadHosts())
        case "version":
            return ControlResponse(ok: true, version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")
        default: throw Failure(code: "usage", message: "Unknown command '\(request.command)'.")
        }
    }

    private func add(_ request: ControlRequest) throws -> Tunnel {
        let f = request.fields
        guard let name = f.name, let host = f.host, let remotePort = f.remotePort else {
            throw Failure(code: "usage", message: "add needs a name, a host and a remote port.")
        }
        let localPort = f.localPort ?? remotePort
        let remoteHost = f.remoteHost?.trimmed ?? "127.0.0.1"
        try validate(name: name, host: host, remoteHost: remoteHost, remotePort: remotePort, localPort: localPort)
        try ensureNameIsFree(name, except: nil)

        let tunnel = Tunnel(
            name: name.trimmed, host: host.trimmed, remotePort: remotePort, localPort: localPort,
            scheme: try scheme(f.scheme) ?? .http, group: f.group?.trimmed ?? "",
            connectOnLaunch: f.connectOnLaunch ?? false, useFreePortIfBusy: f.useFreePortIfBusy ?? false,
            remoteHost: remoteHost
        )
        manager.save(tunnel)
        if request.connect { manager.connect(tunnel) }
        return tunnel
    }

    private func update(_ request: ControlRequest) throws -> Tunnel {
        guard request.targets.count == 1 else { throw Failure(code: "usage", message: "update needs exactly one tunnel.") }
        guard !request.fields.isEmpty else { throw Failure(code: "usage", message: "update needs at least one field to change.") }
        let original = try resolve(request.targets[0]), f = request.fields
        var updated = original
        if let v = f.name { updated.name = v.trimmed }
        if let v = f.host { updated.host = v.trimmed }
        if let v = f.remoteHost { updated.remoteHost = v.trimmed }
        if let v = f.remotePort { updated.remotePort = v }
        if let v = f.localPort { updated.localPort = v }
        if let v = try scheme(f.scheme) { updated.scheme = v }
        if let v = f.group { updated.group = v.trimmed }
        if let v = f.connectOnLaunch { updated.connectOnLaunch = v }
        if let v = f.useFreePortIfBusy { updated.useFreePortIfBusy = v }

        try validate(name: updated.name, host: updated.host, remoteHost: updated.remoteHost,
                     remotePort: updated.remotePort, localPort: updated.localPort)
        try ensureNameIsFree(updated.name, except: original.id)
        manager.save(updated)
        return updated
    }

    private func selection(_ request: ControlRequest, allowEmpty: Bool) throws -> [Tunnel] {
        if (!request.targets.isEmpty ? 1 : 0) + (request.group != nil ? 1 : 0) + (request.all ? 1 : 0) > 1 {
            throw Failure(code: "usage", message: "Use only one of tunnel targets, --group or --all.")
        }
        if !request.targets.isEmpty {
            var seen = Set<UUID>()
            return try request.targets.map(resolve).filter { seen.insert($0.id).inserted }
        }
        if let group = request.group {
            let key = Tunnel.normalizedKey(group)
            let members = manager.tunnels.filter { Tunnel.normalizedKey($0.group) == key }
            if members.isEmpty && !allowEmpty { throw Failure(code: "not_found", message: "No tunnels in group '\(group)'.") }
            return members
        }
        if request.all || allowEmpty { return manager.tunnels }
        throw Failure(code: "usage", message: "\(request.command) needs a tunnel name, --group or --all.")
    }

    private func resolve(_ token: String) throws -> Tunnel {
        let raw = token.lowercased()
        if let byID = manager.tunnels.first(where: { $0.id.uuidString.lowercased() == raw }) { return byID }
        let key = Tunnel.normalizedKey(token)
        let byName = manager.tunnels.filter { Tunnel.normalizedKey($0.name) == key }
        if byName.count == 1 { return byName[0] }
        if byName.count > 1 { throw ambiguous(token, byName) }
        if raw.count >= 4 {
            let byPrefix = manager.tunnels.filter { $0.id.uuidString.lowercased().hasPrefix(raw) }
            if byPrefix.count == 1 { return byPrefix[0] }
            if byPrefix.count > 1 { throw ambiguous(token, byPrefix) }
        }
        throw Failure(code: "not_found", message: "No tunnel named or with id '\(token)'.")
    }

    private func ambiguous(_ token: String, _ matches: [Tunnel]) -> Failure {
        Failure(code: "ambiguous", message: "'\(token)' matches several tunnels: \(matches.map { "\($0.name) (\($0.id.uuidString))" }.joined(separator: ", ")). Use an id.")
    }

    private func validate(name: String, host: String, remoteHost: String, remotePort: Int, localPort: Int) throws {
        if let problem = Tunnel.validate(name: name, host: host, remoteHost: remoteHost,
                                         remotePort: remotePort, localPort: localPort) {
            throw Failure(code: "invalid", message: problem)
        }
    }

    private func ensureNameIsFree(_ name: String, except id: UUID?) throws {
        if manager.isNameTaken(name, except: id) {
            throw Failure(code: "exists", message: "A tunnel named '\(name.trimmed)' already exists.")
        }
    }

    private func scheme(_ raw: String?) throws -> Scheme? {
        guard let raw else { return nil }
        guard let scheme = Scheme(rawValue: raw.lowercased()) else {
            throw Failure(code: "invalid", message: "Scheme must be http, https or tcp.")
        }
        return scheme
    }

    func status(_ tunnel: Tunnel) -> TunnelStatus {
        let state = manager.state(of: tunnel), port = manager.localPort(of: tunnel)
        let traffic = manager.traffic[tunnel.id] ?? Traffic()
        return TunnelStatus(
            id: tunnel.id.uuidString, name: tunnel.name, host: tunnel.host,
            remotePort: tunnel.remotePort, localPort: tunnel.localPort, scheme: tunnel.scheme.rawValue,
            group: tunnel.group, connectOnLaunch: tunnel.connectOnLaunch,
            useFreePortIfBusy: tunnel.useFreePortIfBusy, state: state.name, error: state.errorMessage,
            activeLocalPort: state.isActive ? port : nil,
            url: state == .connected ? tunnel.url(localPort: port)?.absoluteString : nil,
            remote: manager.remoteStatus(of: tunnel).rawValue,
            traffic: TrafficStatus(
                up: max(0, traffic.up),
                down: max(0, traffic.down),
                upRate: traffic.upRate.isFinite ? max(0, traffic.upRate) : 0,
                downRate: traffic.downRate.isFinite ? max(0, traffic.downRate) : 0
            ),
            remoteHost: tunnel.remoteHost == "127.0.0.1" ? nil : tunnel.remoteHost,
            uptimeSeconds: manager.uptimeSeconds(of: tunnel)
        )
    }
}

private extension String { var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) } }
