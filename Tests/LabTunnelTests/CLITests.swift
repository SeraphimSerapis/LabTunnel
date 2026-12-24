import Foundation
import LabTunnelControl
import XCTest
@testable import LabTunnel
@testable import LabTunnelCLI

final class CLITests: XCTestCase {
    private func request(_ args: [String]) throws -> (ControlRequest, Options) {
        guard case .request(let r, let o) = try Parsing.parse(args) else {
            XCTFail("expected request for \(args)")
            return (ControlRequest(command: ""), Options())
        }
        return (r, o)
    }

    private static func status(
        id: String = "11111111-1111-1111-1111-111111111111", name: String = "web",
        scheme: String = "http", state: String = "connected", error: String? = nil,
        remote: String = "listening", url: String? = "http://127.0.0.1:3000"
    ) -> TunnelStatus {
        TunnelStatus(
            id: id, name: name, host: "homelab", remotePort: 3000, localPort: 3000,
            scheme: scheme, group: "", connectOnLaunch: false, useFreePortIfBusy: false,
            state: state, error: error, activeLocalPort: state == "idle" || state == "failed" ? nil : 3000,
            url: state == "connected" ? url : nil, remote: remote
        )
    }

    // MARK: Parsing

    func testParsingAllCommandsFlagsDoubleDashAndRejectsBadValues() throws {
        let (add, addOpts) = try request([
            "add", "--name", "Grafana", "--host", "homelab", "--remote-host", "10.0.0.5", "--remote-port", "3000",
            "--local-port=4000", "--scheme", "HTTPS", "--group", "Media", "--connect-on-launch", "--free-port", "--connect", "--json",
        ])
        XCTAssertEqual(add.fields, TunnelFields(name: "Grafana", host: "homelab", remotePort: 3000, localPort: 4000,
                                                scheme: "https", group: "Media", connectOnLaunch: true,
                                                useFreePortIfBusy: true, remoteHost: "10.0.0.5"))
        XCTAssertTrue(add.connect && addOpts.json && add.fields.changesConnection)

        let (upd, _) = try request(["update", "s1ui", "--local-port", "8080", "--no-free-port"])
        XCTAssertEqual(upd.targets, ["s1ui"]); XCTAssertEqual(upd.fields.useFreePortIfBusy, false)

        let (list, _) = try request(["list", "--group", "G"])
        XCTAssertEqual(list.group, "G"); XCTAssertNil(list.fields.group)

        let (conn, connOpts) = try request(["connect", "--group", "AI", "--no-wait", "--timeout", "5"])
        XCTAssertEqual(conn.group, "AI"); XCTAssertFalse(connOpts.wait); XCTAssertEqual(connOpts.timeout, 5)

        XCTAssertEqual(try request(["status", "--", "-h"]).0.targets, ["-h"])
        XCTAssertEqual(try request(["connect", "--", "--help"]).0.targets, ["--help"])
        XCTAssertEqual(try Parsing.parse(["open", "web", "--no-connect", "--timeout", "7.5", "--json"]),
                       .open(target: "web", connectIfIdle: false, options: Options(json: true, wait: true, timeout: 7.5)))
        XCTAssertEqual(try Parsing.parse([]), .help)
        XCTAssertEqual(try Parsing.parse(["add", "--help"]), .help)
        XCTAssertEqual(try Parsing.parse(["setup"]), .setup)
        XCTAssertEqual(try Parsing.parse(["-v"]), .version(json: false))
        XCTAssertEqual(try Parsing.parse(["doctor", "--json"]), .doctor(json: true))
        XCTAssertEqual(try request(["recheck", "--group", "AI", "--json"]).0.command, "recheck")
        XCTAssertEqual(try request(["hosts", "--json"]).0.command, "hosts")

        let invalidArgs: [[String]] = [
            ["frobnicate"], ["list", "--bogus"], ["list", "--host", "h"], ["list", "--all"], ["list", "--no-wait"],
            ["list", "extra"], ["add", "--name", "x"], ["add", "stray", "--name", "x", "--host", "h", "--remote-port", "1"],
            ["add", "--all", "--name", "x", "--host", "h", "--remote-port", "1"],
            ["update", "a"], ["update", "a", "b", "--host", "h"], ["remove"], ["remove", "a", "--group", "G"],
            ["connect"], ["connect", "x", "--connect"], ["connect", "a", "--all"], ["connect", "--group", "G", "--all"],
            ["disconnect", "--json"], ["disconnect", "a", "--timeout", "5"],
            ["open"], ["open", "a", "b"], ["open", "web", "--no-wait"], ["open", "--all"],
            ["recheck"], ["recheck", "web", "--no-wait"], ["hosts", "extra"], ["hosts", "--all"],
            ["setup", "extra"], ["version", "extra"], ["doctor", "--bogus"],
            ["add", "--remote-port", "70000"], ["add", "--remote-port", "abc"], ["add", "--scheme", "ftp"], ["add", "--name"],
            ["connect", "x", "--timeout", "0"], ["connect", "x", "--timeout", "inf"],
            ["connect", "x", "--timeout", "nan"], ["connect", "x", "--timeout", "1e30"],
            ["list", "--json=false"], ["connect", "--all=true"], ["connect", "x", "--no-wait=false"],
        ]
        for bad in invalidArgs {
            XCTAssertThrowsError(try Parsing.parse(bad), "Expected UsageError for \(bad)")
        }
    }

    // MARK: Rendering & Bundle

    func testRenderingAndEnclosingBundle() {
        XCTAssertNil(CLI.enclosingAppBundle(executable: URL(fileURLWithPath: "/usr/local/bin/labtunnel-cli")))
        XCTAssertEqual(CLI.enclosingAppBundle(executable: URL(fileURLWithPath: "/Applications/LabTunnel.app/Contents/Helpers/labtunnel"))?.path,
                       "/Applications/LabTunnel.app")

        XCTAssertEqual(Rendering.uptime(45), "45s")
        XCTAssertEqual(Rendering.uptime(725), "12m 5s")
        XCTAssertEqual(Rendering.uptime(8040), "2h 14m")
        XCTAssertEqual(Rendering.uptime(90_000), "1d 1h")
        XCTAssertEqual(Rendering.table([]), "No tunnels.")
        XCTAssertEqual(Rendering.hosts([]), "No hosts found in ~/.ssh/config.")
        XCTAssertEqual(Rendering.hosts(["a", "b"]), "a\nb")

        let forwarded = TunnelStatus(
            id: "1", name: "db", host: "bastion", remotePort: 5432, localPort: 15432, scheme: "tcp",
            group: "Infra", connectOnLaunch: false, useFreePortIfBusy: false, state: "connected",
            activeLocalPort: 15432, remote: "notListening",
            traffic: TrafficStatus(up: 1536, down: 4096, upRate: 120, downRate: 2048),
            remoteHost: "10.0.0.5", uptimeSeconds: 725
        )
        XCTAssertTrue(Rendering.table([forwarded]).contains("bastion -> 10.0.0.5:5432"))
        XCTAssertEqual(Rendering.summary(verb: "added", forwarded), "added db (bastion -> 10.0.0.5:5432 -> 127.0.0.1:15432)")
        XCTAssertTrue(Rendering.connectResult(forwarded).contains("warning"))
        XCTAssertTrue(Rendering.detail(forwarded).contains("120 B/s"))

        let report = DoctorReport(ok: false, checks: [DoctorCheck(name: "app", level: .ok, detail: "Running.")])
        XCTAssertEqual(Rendering.doctor(report), "[ok] app: Running.")

        // CLI.usage separates connect (which accepts --no-wait/--timeout) from disconnect|recheck.
        XCTAssertTrue(CLI.usage.contains("labtunnel connect TUNNEL... | --group G | --all [--no-wait] [--timeout SECONDS] [--json]"))
        XCTAssertTrue(CLI.usage.contains("labtunnel disconnect|recheck TUNNEL... | --group G | --all [--json]"))

        // Rendering.table preserves multi-UTF16-unit emoji names and Rendering.detail clamps non-finite/huge rates.
        let extreme = TunnelStatus(
            id: "2", name: "🚀🔥🎉", host: "box", remotePort: 80, localPort: 8080, scheme: "http",
            group: "", connectOnLaunch: false, useFreePortIfBusy: false, state: "connected",
            activeLocalPort: 8080, url: "http://127.0.0.1:8080", remote: "listening",
            traffic: TrafficStatus(up: -5, down: 2048, upRate: .nan, downRate: .infinity), uptimeSeconds: -10
        )
        XCTAssertTrue(Rendering.table([extreme]).contains("🚀🔥🎉"))
        let extremeDetail = Rendering.detail(extreme)
        XCTAssertTrue(extremeDetail.contains("up 0 B, down 2 KB"))
        XCTAssertTrue(extremeDetail.contains("uptime:    0s"))
    }

    // MARK: CLI behavior & JSON failure contract

    func testWaitOpenRecheckDoctorVersionAndJSONFailures() throws {
        // 1. waitForConnections: server wait, timeout, and legacy fallback.
        let cmds = Locked([String]())
        let server1 = try MockControlServer { req in
            cmds.withValue { $0.append(req.command) }
            switch req.command {
            case "wait": return ControlResponse(ok: true, tunnels: [Self.status()])
            default: return .failure("internal", "unexpected \(req.command)")
            }
        }
        defer { server1.stop() }
        let (wRes, wTimedOut) = try CLI.waitForConnections(ControlResponse(ok: true, tunnels: [Self.status(state: "connecting", url: nil)]),
                                                           options: Options(timeout: 5), client: ControlClient(socketURL: server1.socketURL))
        XCTAssertFalse(wTimedOut); XCTAssertEqual(wRes.tunnels.first?.state, "connected"); XCTAssertEqual(cmds.withValue { $0 }, ["wait"])

        // waitForConnections must clamp extreme/non-finite timeouts instead of trapping Int(ceil(...)).
        for rawTimeout in [Double.nan, .infinity, -.infinity, 1e300, -5.0] {
            let (clampedRes, clampedTimedOut) = try CLI.waitForConnections(
                ControlResponse(ok: true, tunnels: [Self.status(state: "connecting", url: nil)]),
                options: Options(timeout: rawTimeout),
                client: ControlClient(socketURL: server1.socketURL)
            )
            XCTAssertFalse(clampedTimedOut)
            XCTAssertEqual(clampedRes.tunnels.first?.state, "connected")
        }

        let legacyServer = try MockControlServer { req in
            req.command == "wait" ? .failure("usage", "Unknown command 'wait'.")
                : ControlResponse(ok: true, tunnels: [Self.status(state: "connected", remote: "unknown")])
        }
        defer { legacyServer.stop() }
        let (legRes, legTimeout) = try CLI.waitForConnections(ControlResponse(ok: true, tunnels: [Self.status(state: "connecting", url: nil)]),
                                                              options: Options(timeout: 0.05), client: ControlClient(socketURL: legacyServer.socketURL))
        XCTAssertFalse(legTimeout); XCTAssertEqual(legRes.tunnels.first?.state, "connected")

        // 2. JSON failure contract: UsageError --json, connect failure --json, timeout --json.
        var outLines: [String] = []
        XCTAssertEqual(CLI.run(arguments: ["add", "--name", "x", "--json"], output: { outLines.append($0) }, errorOutput: { _ in }), ExitCode.usage)
        let usageResp = try JSONDecoder().decode(ControlResponse.self, from: Data(outLines.last!.utf8))
        XCTAssertFalse(usageResp.ok); XCTAssertEqual(usageResp.code, "usage")

        let failMode = Locked("fail")
        let openURLs = Locked([String]())
        let failServer = try MockControlServer { req in
            switch req.command {
            case "ping": return .success()
            case "status": return ControlResponse(ok: true, tunnels: [Self.status(state: "idle", url: nil)])
            case "connect": return ControlResponse(ok: true, tunnels: [Self.status(state: "connecting", url: nil)])
            case "wait":
                return failMode.withValue { mode in
                    if mode == "timeout" {
                        return ControlResponse(ok: true, error: "Timed out", code: "timeout", tunnels: [Self.status(state: "connecting", url: nil)])
                    } else if mode == "ok" {
                        return ControlResponse(ok: true, tunnels: [Self.status()])
                    } else if mode == "tcp" {
                        return ControlResponse(ok: true, tunnels: [Self.status(name: "db", scheme: "tcp", state: "connected", url: nil)])
                    } else {
                        return ControlResponse(ok: true, tunnels: [Self.status(state: "failed", error: "Permission denied", url: nil)])
                    }
                }
            case "recheck": return ControlResponse(ok: true, tunnels: [Self.status(state: "connected", remote: "unknown")])
            case "hosts": return ControlResponse(ok: true, hosts: ["homelab"])
            case "list": return ControlResponse(ok: true, tunnels: [Self.status()])
            case "version": return ControlResponse(ok: true, version: "1.4.2")
            default: return .failure("usage", "unknown")
            }
        }
        defer { failServer.stop() }
        let client = ControlClient(socketURL: failServer.socketURL)

        outLines.removeAll()
        XCTAssertEqual(CLI.run(arguments: ["connect", "web", "--json"], client: client, output: { outLines.append($0) }, errorOutput: { _ in }), ExitCode.connectFailed)
        let connFailJSON = try JSONDecoder().decode(ControlResponse.self, from: Data(outLines.last!.utf8))
        XCTAssertFalse(connFailJSON.ok); XCTAssertEqual(connFailJSON.code, "connect_failed")
        XCTAssertTrue(connFailJSON.error?.contains("Permission denied") == true)

        failMode.withValue { $0 = "timeout" }
        outLines.removeAll()
        XCTAssertEqual(CLI.run(arguments: ["connect", "web", "--json"], client: client, output: { outLines.append($0) }, errorOutput: { _ in }), ExitCode.connectFailed)
        let timeoutJSON = try JSONDecoder().decode(ControlResponse.self, from: Data(outLines.last!.utf8))
        XCTAssertFalse(timeoutJSON.ok); XCTAssertEqual(timeoutJSON.code, "timeout")

        XCTAssertEqual(CLI.run(arguments: ["open", "web", "--no-connect"], client: client, openURL: { _ in false }, output: { _ in }, errorOutput: { _ in }), ExitCode.connectFailed)
        failMode.withValue { $0 = "tcp" }
        XCTAssertEqual(CLI.run(arguments: ["open", "web"], client: client, openURL: { _ in false }, output: { _ in }, errorOutput: { _ in }), ExitCode.usage)
        failMode.withValue { $0 = "ok" }
        XCTAssertEqual(CLI.run(arguments: ["open", "web"], client: client, openURL: { u in openURLs.withValue { $0.append(u) }; return true }, output: { _ in }, errorOutput: { _ in }), ExitCode.ok)
        XCTAssertEqual(openURLs.withValue { $0 }, ["http://127.0.0.1:3000"])

        XCTAssertEqual(CLI.run(arguments: ["recheck", "web", "--json"], client: client, output: { _ in }, errorOutput: { _ in }), ExitCode.ok)
        XCTAssertEqual(CLI.run(arguments: ["hosts"], client: client, output: { _ in }, errorOutput: { _ in }), ExitCode.ok)

        // 3. Doctor and version checks.
        let (root, bundle, _, home) = try makeFakeBundleAndHome(version: "1.4.2")
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try AgentSetup.install(appBundle: bundle, home: home)
        let fakeSSH = root.appendingPathComponent("ssh")
        try "#!/bin/sh\n".write(to: fakeSSH, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSSH.path)

        let env = ["PATH": "\(home.appendingPathComponent(".local/bin").path):/usr/bin"]
        let healthy = CLI.collectDoctorReport(client: client, appBundle: bundle, home: home, environment: env, sshPath: fakeSSH.path, sshAgentProbe: { .loaded(2) })
        XCTAssertTrue(healthy.ok && healthy.checks.allSatisfy { $0.level == .ok })

        // Non-0600 socket mode emits a warning without force-unwrap issues.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: failServer.socketURL.path)
        let looseSocket = CLI.collectDoctorReport(client: client, appBundle: bundle, home: home, environment: env, sshPath: fakeSSH.path, sshAgentProbe: { .loaded(1) })
        XCTAssertEqual(looseSocket.checks.first(where: { $0.name == "app" })?.level, .warn)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: failServer.socketURL.path)

        // Duplicate tunnel IDs in wait response must not trap waitForRecheck.
        let dupServer = try MockControlServer { req in
            switch req.command {
            case "ping": return .success()
            case "recheck": return ControlResponse(ok: true, tunnels: [Self.status(state: "connected", remote: "unknown")])
            case "wait": return ControlResponse(ok: true, tunnels: [Self.status(remote: "listening"), Self.status(remote: "notListening")])
            default: return .failure("usage", "unexpected")
            }
        }
        defer { dupServer.stop() }
        XCTAssertEqual(CLI.run(arguments: ["recheck", "web", "--json"], client: ControlClient(socketURL: dupServer.socketURL),
                               output: { _ in }, errorOutput: { _ in }), ExitCode.ok)
        XCTAssertEqual(CLI.runVersion(json: false, client: client, appBundle: bundle, output: { _ in }), ExitCode.ok)
        XCTAssertEqual(CLI.runDoctor(json: true, client: client, appBundle: bundle, home: home, environment: env,
                                     sshPath: root.appendingPathComponent("missing").path, sshAgentProbe: { .noAgent }, output: { _ in }), ExitCode.failure)
    }

    @MainActor
    func testCosmeticUpdateSucceedsAndReconnectFailureReturnsExit5() async throws {
        let socket = shortSocketURL("lt-cli")
        let manager = TunnelManager(storeURL: temporaryStoreURL(owner: self), sshExecutable: try makeFakeSSH(owner: self), monitorNetwork: false)
        let server = ControlServer(manager: manager, socketURL: socket)
        try server.start()
        defer { server.stop(); manager.disconnectAll() }
        let handler = ControlHandler(manager: manager), client = ControlClient(socketURL: socket)

        let busy = makeIPv4Listener(); defer { close(busy.fd) }
        _ = handler.handle(ControlRequest(command: "add", fields: TunnelFields(name: "web", host: "box", remotePort: 80, localPort: busy.port)))
        _ = handler.handle(ControlRequest(command: "connect", targets: ["web"]))
        let renameExit = await Task.detached { CLI.run(arguments: ["update", "web", "--name", "site"], client: client, output: { _ in }, errorOutput: { _ in }) }.value
        XCTAssertEqual(renameExit, ExitCode.ok)

        _ = handler.handle(ControlRequest(command: "add", fields: TunnelFields(name: "live", host: "box", remotePort: 80, localPort: freeLocalPort()), connect: true))
        let failMoveExit = await Task.detached { CLI.run(arguments: ["update", "live", "--local-port", String(busy.port)], client: client, output: { _ in }, errorOutput: { _ in }) }.value
        XCTAssertEqual(failMoveExit, ExitCode.connectFailed)
    }
}
