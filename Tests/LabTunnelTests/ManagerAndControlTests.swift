import Darwin
import Foundation
import LabTunnelControl
import XCTest
@testable import LabTunnel

@MainActor
final class ManagerAndControlTests: XCTestCase {
    private func makeLiveManager(storeURL: URL = temporaryStoreURL(), sshScript: String? = nil) throws -> TunnelManager {
        let ssh = try sshScript.map { try makeFakeSSH(script: $0) } ?? makeFakeSSH()
        let manager = TunnelManager(storeURL: storeURL, sshExecutable: ssh, monitorNetwork: false)
        addTeardownBlock { @MainActor in manager.disconnectAll() }
        return manager
    }

    // MARK: TunnelManager

    func testManagerSectionsPersistenceAndEdits() throws {
        let store = temporaryStoreURL()
        let m = try makeLiveManager(storeURL: store)
        let t1 = Tunnel(name: "one", host: "a", remotePort: 1, localPort: freeLocalPort(), group: "media")
        let t2 = Tunnel(name: "two", host: "a", remotePort: 2, localPort: freeLocalPort(), group: "Dev")
        let t3 = Tunnel(name: "three", host: "a", remotePort: 3, localPort: freeLocalPort(), group: "MEDIA")
        let t4 = Tunnel(name: "four", host: "a", remotePort: 4, localPort: freeLocalPort())
        [t1, t2, t3, t4].forEach(m.save)

        XCTAssertEqual(m.knownGroups, ["Dev", "media"])
        XCTAssertEqual(m.sections.map(\.name), ["", "Dev", "media"])
        XCTAssertEqual(m.sections[2].tunnels.map(\.name), ["one", "three"])
        XCTAssertTrue(m.isNameTaken(" ONE ", except: nil))
        XCTAssertFalse(m.isNameTaken("ONE", except: t1.id))

        m.setGroup("MEDIA", connected: true)
        XCTAssertEqual([m.state(of: t1), m.state(of: t2), m.state(of: t3)], [.connecting, .idle, .connecting])
        m.setGroup("Media", connected: false)
        XCTAssertEqual(m.activeCount, 0)

        m.connect(t1)
        var moved = t1; moved.localPort = freeLocalPort()
        m.save(moved)
        XCTAssertEqual(m.state(of: moved), .connecting)
        XCTAssertEqual(m.localPort(of: moved), moved.localPort)

        var idle = t4; idle.localPort = freeLocalPort(); m.save(idle)
        XCTAssertEqual(m.state(of: idle), .idle)

        let reloaded = TunnelManager(storeURL: store, monitorNetwork: false)
        XCTAssertEqual(reloaded.tunnels.count, 4)
    }

    func testWaitForSettlementAndDisconnectAll() async throws {
        let store = temporaryStoreURL()
        let pidURL = store.deletingLastPathComponent().appendingPathComponent("ssh-pids.json")
        let m = try makeLiveManager(storeURL: store)
        let t = Tunnel(name: "web", host: "box", remotePort: 80, localPort: freeLocalPort())
        m.save(t)

        let idleWait = await m.waitForSettlement(ids: [t.id], timeout: 1.0)
        XCTAssertFalse(idleWait)

        m.connect(t)
        let shortWait = await m.waitForSettlement(ids: [t.id], timeout: 0.1)
        XCTAssertTrue(shortWait)

        let clock = ContinuousClock(), start = clock.now
        let disconnector = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            m.disconnect(t)
        }
        let wokenWait = await m.waitForSettlement(ids: [t.id], timeout: 5.0)
        _ = await disconnector.value
        XCTAssertFalse(wokenWait)
        XCTAssertLessThan(clock.now - start, .seconds(2))

        // Deliberate disconnect must leave state idle even after processExited finishes asynchronously.
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(m.state(of: t), .idle)

        m.connectAll(); XCTAssertEqual(m.activeCount, 1)
        m.disconnectAll(); XCTAssertEqual(m.activeCount, 0)
        XCTAssertEqual(try JSONDecoder().decode([Int32].self, from: Data(contentsOf: pidURL)), [])
    }

    func testReconnectAndLiveStderrNotListeningDetection() async throws {
        let script = """
        #!/bin/sh
        port=""; prev=""
        for arg in "$@"; do
          if [ "$prev" = "-L" ]; then rest="${arg#127.0.0.1:}"; port="${rest%%:*}"; break; fi
          prev="$arg"
        done
        (sleep 0.35; echo "channel 0: open failed: connect failed: Connection refused" >&2) &
        exec /usr/bin/nc -l 127.0.0.1 "$port"
        """
        let m = try makeLiveManager(sshScript: script)
        let port = freeLocalPort()
        let t = Tunnel(name: "live", host: "box", remotePort: 80, localPort: port)
        m.save(t); m.connect(t)

        let settledTimedOut = await m.waitForSettlement(ids: [t.id], timeout: 5.0)
        XCTAssertFalse(settledTimedOut)
        XCTAssertEqual(m.state(of: t), .connected)
        XCTAssertNotNil(m.uptimeSeconds(of: t))

        let deadline1 = ContinuousClock().now + .seconds(2)
        while m.remoteStatus(of: t) != .notListening && ContinuousClock().now < deadline1 {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(m.remoteStatus(of: t), .notListening)

        // Connect and close to make nc exit and trigger auto-reconnect.
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port)).bigEndian; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        close(fd)

        let deadline2 = ContinuousClock().now + .seconds(3)
        while m.state(of: t) != .reconnecting && ContinuousClock().now < deadline2 {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(m.state(of: t), .reconnecting)
        try? await Task.sleep(for: .milliseconds(1150))
        XCTAssertNotEqual(m.state(of: t), .connecting)
    }

    // MARK: ControlHandler

    func testControlHandlerCRUDResolutionAndSharpSSConsistency() throws {
        let m = try makeLiveManager()
        let h = ControlHandler(manager: m)

        let added = h.handle(ControlRequest(command: "add", fields: TunnelFields(name: " Straße ", host: "homelab", remotePort: 3000, remoteHost: " 10.0.0.5 ")))
        XCTAssertTrue(added.ok)
        XCTAssertEqual(added.tunnels[0].name, "Straße")
        XCTAssertEqual(added.tunnels[0].localPort, 3000)
        XCTAssertEqual(added.tunnels[0].remoteHost, "10.0.0.5")

        // Counterexample I7 fix: canonical lowercased keys agree across isNameTaken and resolve.
        XCTAssertEqual(h.handle(ControlRequest(command: "add", fields: TunnelFields(name: "straße", host: "h", remotePort: 1))).code, "exists")
        XCTAssertEqual(h.handle(ControlRequest(command: "status", targets: ["straße"])).tunnels.first?.name, "Straße")
        XCTAssertEqual(h.handle(ControlRequest(command: "status", targets: ["STRASSE"])).code, "not_found")
        XCTAssertTrue(h.handle(ControlRequest(command: "add", fields: TunnelFields(name: "STRASSE", host: "h", remotePort: 1))).ok)
        XCTAssertEqual(h.handle(ControlRequest(command: "status", targets: ["STRASSE"])).tunnels.first?.name, "STRASSE")
        _ = h.handle(ControlRequest(command: "remove", targets: ["STRASSE"]))

        XCTAssertEqual(h.handle(ControlRequest(command: "add", fields: TunnelFields(name: "x", host: "-oProxyCommand=y", remotePort: 1))).code, "invalid")
        XCTAssertEqual(h.handle(ControlRequest(command: "add", fields: TunnelFields(name: "y", host: "h", remotePort: 1, scheme: "ftp"))).code, "invalid")
        XCTAssertEqual(h.handle(ControlRequest(command: "add", fields: TunnelFields(name: "z"))).code, "usage")

        _ = h.handle(ControlRequest(command: "add", fields: TunnelFields(name: "b", host: "h", remotePort: 2, group: "AI")))
        XCTAssertEqual(h.handle(ControlRequest(command: "list", group: "ai")).tunnels.map(\.name), ["b"])
        XCTAssertEqual(h.handle(ControlRequest(command: "list", targets: ["b"], group: "ai")).code, "usage")

        let id = m.tunnels[0].id.uuidString
        for token in [id, id.lowercased(), String(id.prefix(8))] {
            XCTAssertEqual(h.handle(ControlRequest(command: "status", targets: [token])).tunnels.first?.name, "Straße")
        }
        XCTAssertEqual(h.handle(ControlRequest(command: "status", targets: [String(id.prefix(3))])).code, "not_found")

        XCTAssertTrue(h.handle(ControlRequest(command: "update", targets: ["b"], fields: TunnelFields(name: "B2", localPort: 8080, group: "", remoteHost: "127.0.0.1"))).ok)
        XCTAssertNil(h.handle(ControlRequest(command: "status", targets: ["B2"])).tunnels.first?.remoteHost)
        XCTAssertEqual(h.handle(ControlRequest(command: "update", targets: ["B2"], fields: TunnelFields(name: "Straße"))).code, "exists")
        XCTAssertEqual(h.handle(ControlRequest(command: "update", targets: ["B2"])).code, "usage")
        XCTAssertEqual(h.handle(ControlRequest(command: "update", targets: ["B2"], fields: TunnelFields(remoteHost: "-bad"))).code, "invalid")

        // Ambiguous duplicate names from older stores.
        m.save(Tunnel(name: "dup", host: "a", remotePort: 1, localPort: 1))
        m.save(Tunnel(name: "dup", host: "b", remotePort: 2, localPort: 2))
        XCTAssertEqual(h.handle(ControlRequest(command: "status", targets: ["dup"])).code, "ambiguous")

        XCTAssertEqual(h.handle(ControlRequest(command: "remove", targets: ["B2", "ghost"])).code, "not_found")
        XCTAssertEqual(m.tunnels.count, 4)
        XCTAssertEqual(h.handle(ControlRequest(command: "remove", targets: ["B2"])).tunnels.map(\.name), ["B2"])

        let busy = makeIPv4Listener(); defer { close(busy.fd) }
        _ = h.handle(ControlRequest(command: "add", fields: TunnelFields(name: "blocked", host: "h", remotePort: 80, localPort: busy.port)))
        XCTAssertEqual(h.handle(ControlRequest(command: "connect", targets: ["blocked"])).tunnels[0].state, "failed")
        XCTAssertEqual(h.handle(ControlRequest(command: "disconnect", targets: ["blocked"])).tunnels[0].state, "idle")
        XCTAssertEqual(h.handle(ControlRequest(command: "connect")).code, "usage")
        XCTAssertEqual(h.handle(ControlRequest(command: "connect", group: "none")).code, "not_found")
        XCTAssertTrue(h.handle(ControlRequest(command: "recheck", targets: ["Straße"])).ok)
        XCTAssertNotNil(h.handle(ControlRequest(command: "hosts")).hosts)
        XCTAssertFalse((h.handle(ControlRequest(command: "version")).version ?? "").isEmpty)
    }

    // MARK: ControlServer

    func testControlServerRoundTripPermissionsStopGuardAndWaitClamp() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lt-perm-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let permSocket = dir.appendingPathComponent("c.sock")
        let permServer = ControlServer(manager: try makeLiveManager(storeURL: dir.appendingPathComponent("tunnels.json")), socketURL: permSocket)
        try permServer.start()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: permSocket.path)[.posixPermissions] as? Int, 0o600)
        permServer.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: permSocket.path))

        // Stale socket replacement + failed duplicate start().stop() must NOT unlink the live socket!
        let socket = shortSocketURL("lt-srv")
        try Data("stale".utf8).write(to: socket)
        let manager = try makeLiveManager()
        let server = ControlServer(manager: manager, socketURL: socket)
        try server.start()
        defer { server.stop() }

        let contender = ControlServer(manager: manager, socketURL: socket)
        XCTAssertThrowsError(try contender.start())
        contender.stop()
        let client = ControlClient(socketURL: socket)
        XCTAssertTrue(client.isRunning(), "contender.stop() must not unlink live server socket")

        let added = try await Task.detached {
            try client.send(ControlRequest(command: "add", fields: TunnelFields(name: "web", host: "box", remotePort: 8080)))
        }.value
        XCTAssertEqual(added.tunnels.first?.localPort, 8080)

        let badJSON: ControlResponse? = await Task.detached {
            guard let fd = try? UnixSocket.connect(path: socket.path, timeoutSeconds: 5) else { return nil }
            defer { close(fd) }
            UnixSocket.writeLine(fd, Data("not json".utf8))
            return UnixSocket.readLine(fd).flatMap { try? JSONDecoder().decode(ControlResponse.self, from: $0) }
        }.value
        XCTAssertEqual(badJSON?.code, "usage")

        // Wait with extreme/negative timeouts must not trap Duration.
        let waitHuge = try await Task.detached { try client.send(ControlRequest(command: "wait", targets: ["web"], timeout: 1e300)) }.value
        XCTAssertTrue(waitHuge.ok)
        let waitNeg = try await Task.detached { try client.send(ControlRequest(command: "wait", targets: ["web"], timeout: -5)) }.value
        XCTAssertTrue(waitNeg.ok)

        _ = ControlHandler(manager: manager).handle(ControlRequest(command: "connect", targets: ["web"]))
        let waitTimeout = try await Task.detached { try client.send(ControlRequest(command: "wait", targets: ["web"], timeout: 0.1)) }.value
        XCTAssertEqual(waitTimeout.code, "timeout")
    }
}
