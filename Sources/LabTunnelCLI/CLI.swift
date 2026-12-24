import Darwin
import Foundation
import LabTunnelControl

enum ExitCode {
    static let ok: Int32 = 0, failure: Int32 = 1, usage: Int32 = 2
    static let notFound: Int32 = 3, unreachable: Int32 = 4, connectFailed: Int32 = 5
}

enum CLI {
    enum SSHAgentStatus: Equatable { case loaded(Int), noKeys, noAgent, error(Int32) }

    static let usage = """
    labtunnel: manage the SSH tunnels of the LabTunnel menu bar app.

    Usage:
      labtunnel list [--group G] [--json]
      labtunnel status [TUNNEL...] [--group G] [--json]
      labtunnel add --name N --host H --remote-port P [--local-port P] [--remote-host ADDR]
                    [--scheme http|https|tcp] [--group G] [--connect-on-launch] [--free-port]
                    [--connect] [--no-wait] [--timeout SECONDS] [--json]
      labtunnel update TUNNEL [--name N] [--host H] [--remote-port P] [--local-port P]
                    [--remote-host ADDR] [--scheme S] [--group G] [--[no-]connect-on-launch]
                    [--[no-]free-port] [--no-wait] [--timeout SECONDS] [--json]
      labtunnel remove TUNNEL... [--json]
      labtunnel connect TUNNEL... | --group G | --all [--no-wait] [--timeout SECONDS] [--json]
      labtunnel disconnect|recheck TUNNEL... | --group G | --all [--json]
      labtunnel open TUNNEL [--no-connect] [--timeout SECONDS] [--json]
      labtunnel hosts|doctor|version [--json]
      labtunnel setup                  Install the CLI link and the agent skill for this user

    TUNNEL is a name (case-insensitive), id, or id prefix >= 4 chars. Use `--` before `-` names.
    Local port defaults to remote port; --remote-host defaults to 127.0.0.1.
    `connect` and `open` wait until settled (default timeout 20s).
    With --json, output is {ok, tunnels[]} (`hosts` adds hosts[], `version` uses {ok, version,
    appVersion}, `doctor` uses {ok, checks[]}). On failure, ok is false with error and code.
    Exit codes: 0 ok, 1 error, 2 usage, 3 not found/ambiguous, 4 app unreachable, 5 connect failed/timeout.
    """

    static func run(
        arguments: [String],
        client: ControlClient = ControlClient(),
        openURL: (String) -> Bool = { runProcess("/usr/bin/open", arguments: [$0]) },
        output: (String) -> Void = { print($0) },
        errorOutput: (String) -> Void = { FileHandle.standardError.write(Data("labtunnel: \($0)\n".utf8)) }
    ) -> Int32 {
        let invocation: Invocation
        do {
            invocation = try Parsing.parse(arguments)
        } catch let error as UsageError {
            if arguments.prefix(while: { $0 != "--" }).contains("--json") {
                output(Rendering.json(.failure("usage", error.message)))
            } else {
                errorOutput("\(error.message) Run 'labtunnel help' for usage.")
            }
            return ExitCode.usage
        } catch {
            errorOutput("\(error)")
            return ExitCode.usage
        }

        switch invocation {
        case .help:
            output(usage)
            return ExitCode.ok
        case .setup:
            return runSetup(output: output, errorOutput: errorOutput)
        case .version(let json):
            return runVersion(json: json, client: client, output: output)
        case .doctor(let json):
            return runDoctor(json: json, client: client, output: output)
        case .open(let target, let connectIfIdle, let options):
            return withRunningApp(options: options, client: client, output: output, errorOutput: errorOutput) {
                try runOpen(target: target, connectIfIdle: connectIfIdle, options: options,
                            client: client, openURL: openURL, output: output, errorOutput: errorOutput)
            }
        case .request(let request, let options):
            return withRunningApp(options: options, client: client, output: output, errorOutput: errorOutput) {
                var response = try client.send(request)
                let started = response.ok && startsConnection(request, response)
                var timedOut = false
                if started, options.wait {
                    (response, timedOut) = try waitForConnections(response, options: options, client: client)
                } else if request.command == "recheck", response.ok {
                    response = try waitForRecheck(response, client: client)
                }
                return report(response, for: request, options: options, connecting: started,
                              timedOut: timedOut, output: output, errorOutput: errorOutput)
            }
        }
    }

    private static func withRunningApp(
        options: Options, client: ControlClient, output: (String) -> Void,
        errorOutput: (String) -> Void, _ body: () throws -> Int32
    ) -> Int32 {
        do {
            try ensureAppRunning(client)
            return try body()
        } catch let error as ControlClient.Failure {
            return emitFailure(.failure("unreachable", error.description), json: options.json,
                               exit: ExitCode.unreachable, output: output, errorOutput: errorOutput)
        } catch {
            return emitFailure(.failure("internal", "\(error)"), json: options.json,
                               exit: ExitCode.failure, output: output, errorOutput: errorOutput)
        }
    }

    private static func runOpen(
        target: String, connectIfIdle: Bool, options: Options, client: ControlClient,
        openURL: (String) -> Bool, output: (String) -> Void, errorOutput: (String) -> Void
    ) throws -> Int32 {
        var response = try client.send(ControlRequest(command: "status", targets: [target]))
        guard response.ok else { return reportFailure(response, json: options.json, output: output, errorOutput: errorOutput) }
        guard var tunnel = response.tunnels.first else {
            return emitFailure(.failure("not_found", "No tunnel named or with id '\(target)'."),
                               json: options.json, exit: ExitCode.notFound, output: output, errorOutput: errorOutput)
        }

        var timedOut = false
        if (tunnel.state == "idle" || tunnel.state == "failed") && connectIfIdle {
            response = try client.send(ControlRequest(command: "connect", targets: [tunnel.id]))
            guard response.ok else { return reportFailure(response, json: options.json, output: output, errorOutput: errorOutput) }
            if options.wait {
                (response, timedOut) = try waitForConnections(response, options: options, client: client)
                guard response.ok else { return reportFailure(response, json: options.json, output: output, errorOutput: errorOutput) }
            }
            tunnel = response.tunnels.first ?? tunnel
        } else if (tunnel.state == "connecting" || tunnel.state == "reconnecting"), options.wait {
            (response, timedOut) = try waitForConnections(response, options: options, client: client)
            guard response.ok else { return reportFailure(response, json: options.json, output: output, errorOutput: errorOutput) }
            tunnel = response.tunnels.first ?? tunnel
        }

        if timedOut || tunnel.state != "connected" {
            let code = timedOut ? "timeout" : "connect_failed"
            let message = timedOut ? "Timed out waiting for the tunnel to connect."
                : (tunnel.state == "failed" ? Rendering.connectResult(tunnel) : "Tunnel '\(tunnel.name)' is \(tunnel.state) and cannot be opened.")
            var shown = response
            shown.ok = false
            shown.code = code
            shown.error = message
            return emitFailure(shown, json: options.json, exit: ExitCode.connectFailed, output: output, errorOutput: errorOutput)
        }
        guard tunnel.scheme != "tcp", let url = tunnel.url else {
            var shown = response
            shown.ok = false
            shown.code = "usage"
            shown.error = "\(tunnel.name) is a \(tunnel.scheme) tunnel and has no browser URL. Connect to \(Rendering.local(tunnel))."
            return emitFailure(shown, json: options.json, exit: ExitCode.usage, output: output, errorOutput: errorOutput)
        }
        guard openURL(url) else {
            return emitFailure(.failure("internal", "Failed to open \(url)."), json: options.json,
                               exit: ExitCode.failure, output: output, errorOutput: errorOutput)
        }
        output(options.json ? Rendering.json(response) : url)
        return ExitCode.ok
    }

    private static func startsConnection(_ request: ControlRequest, _ response: ControlResponse) -> Bool {
        switch request.command {
        case "connect": true
        case "add": request.connect
        case "update": request.fields.changesConnection && response.tunnels.contains { $0.state == "connecting" || $0.state == "failed" }
        default: false
        }
    }

    private static func emitFailure(
        _ response: ControlResponse, json: Bool, exit: Int32,
        output: (String) -> Void, errorOutput: (String) -> Void
    ) -> Int32 {
        if json {
            output(Rendering.json(response))
        } else {
            errorOutput(response.error ?? "Request failed.")
        }
        return exit
    }

    private static func reportFailure(
        _ response: ControlResponse, json: Bool, output: (String) -> Void, errorOutput: (String) -> Void
    ) -> Int32 {
        let exit: Int32 = switch response.code {
        case "not_found", "ambiguous": ExitCode.notFound
        case "usage", "invalid", "exists": ExitCode.usage
        default: ExitCode.failure
        }
        return emitFailure(response, json: json, exit: exit, output: output, errorOutput: errorOutput)
    }

    private static func report(
        _ response: ControlResponse, for request: ControlRequest, options: Options,
        connecting: Bool, timedOut: Bool, output: (String) -> Void, errorOutput: (String) -> Void
    ) -> Int32 {
        guard response.ok else { return reportFailure(response, json: options.json, output: output, errorOutput: errorOutput) }
        let failed = connecting ? response.tunnels.first { $0.state == "failed" } : nil
        let exit = (failed != nil || timedOut) ? ExitCode.connectFailed : ExitCode.ok
        if options.json {
            var shown = response
            if exit == ExitCode.connectFailed {
                shown.ok = false
                shown.code = timedOut ? "timeout" : "connect_failed"
                shown.error = timedOut ? "Timed out waiting for the tunnel to connect."
                    : (failed.map(Rendering.connectResult) ?? "Tunnel failed to connect.")
            }
            output(Rendering.json(shown))
            return exit
        }

        switch request.command {
        case "list": output(Rendering.table(response.tunnels))
        case "status", "recheck": output(response.tunnels.count == 1 ? Rendering.detail(response.tunnels[0]) : Rendering.table(response.tunnels))
        case "add": response.tunnels.forEach { output(connecting ? Rendering.connectResult($0) : Rendering.summary(verb: "added", $0)) }
        case "update":
            response.tunnels.forEach {
                let s = $0.state == "idle" ? "" : ($0.state == "failed" ? ", now failed: \($0.error ?? "unknown error")" : ", now \($0.state)")
                output(Rendering.summary(verb: "updated", $0) + s)
            }
        case "remove": response.tunnels.forEach { output("removed \($0.name)") }
        case "connect": response.tunnels.forEach { output(Rendering.connectResult($0)) }
        case "disconnect": response.tunnels.forEach { output("disconnected \($0.name)") }
        case "hosts": output(Rendering.hosts(response.hosts ?? []))
        default: break
        }
        if timedOut { errorOutput("Timed out waiting for the tunnel to connect.") }
        return exit
    }

    static func waitForConnections(_ initial: ControlResponse, options: Options, client: ControlClient) throws -> (ControlResponse, Bool) {
        let ids = initial.tunnels.map(\.id)
        guard !ids.isEmpty else { return (initial, false) }
        let raw = options.timeout
        let timeout = raw.isFinite ? min(max(0.0, raw), 86_400.0) : 20.0
        let waited = try client.send(ControlRequest(command: "wait", targets: ids, timeout: timeout),
                                     timeoutSeconds: max(10, Int(ceil(timeout)) + 10))
        if waited.ok { return (waited, waited.code == "timeout") }
        if waited.code != "usage" { return (waited, false) }

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var settledAt: TimeInterval?
        while true {
            let latest = try client.send(ControlRequest(command: "status", targets: ids))
            guard latest.ok else { return (latest, false) }
            let now = ProcessInfo.processInfo.systemUptime
            let settled = latest.tunnels.allSatisfy { ["connected", "failed", "idle"].contains($0.state) }
            if settled {
                let settledSince = settledAt ?? now
                settledAt = settledSince
                if latest.tunnels.allSatisfy({ $0.state != "connected" || $0.remote != "unknown" }) || (now - settledSince) > 4 {
                    return (latest, false)
                }
            } else { settledAt = nil }
            if now >= deadline { return (latest, !settled) }
            Thread.sleep(forTimeInterval: 0.15)
        }
    }

    private static func waitForRecheck(_ initial: ControlResponse, client: ControlClient) throws -> ControlResponse {
        let ids = initial.tunnels.filter { $0.state == "connected" }.map(\.id)
        guard !ids.isEmpty,
              let waited = try? client.send(ControlRequest(command: "wait", targets: ids, timeout: 2.0), timeoutSeconds: 10),
              waited.ok else { return initial }
        let byID = Dictionary(waited.tunnels.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var merged = initial
        merged.tunnels = initial.tunnels.map { byID[$0.id] ?? $0 }
        return merged
    }

    private static func ensureAppRunning(_ client: ControlClient) throws {
        if client.isRunning() { return }
        _ = runProcess("/usr/bin/open", arguments: enclosingAppBundle().map { ["-g", $0.path] } ?? ["-g", "-b", ControlPaths.appBundleIdentifier])
        let deadline = ProcessInfo.processInfo.systemUptime + 15.0
        for attempt in 0..<100 where ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: attempt < 4 ? 0.08 : 0.2)
            if client.isRunning() { return }
        }
        throw ControlClient.Failure.unreachable("the app did not start. Open LabTunnel.app manually and retry.")
    }

    @discardableResult
    private static func runProcess(_ path: String, arguments: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        } catch {
            return false
        }
    }

    static func enclosingAppBundle(executable: URL? = Bundle.main.executableURL) -> URL? {
        guard let exe = executable?.resolvingSymlinksInPath() else { return nil }
        let bundle = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return (exe.deletingLastPathComponent().lastPathComponent == "Helpers" && bundle.pathExtension == "app") ? bundle : nil
    }

    static func bundleVersion(in appBundle: URL?) -> String {
        guard let appBundle,
              let data = try? Data(contentsOf: appBundle.appendingPathComponent("Contents/Info.plist")),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = dict["CFBundleShortVersionString"] as? String, !version.isEmpty else { return "0.1.0" }
        return version
    }

    static func isInPATH(_ directory: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        let target = directory.standardizedFileURL.path
        return (environment["PATH"] ?? "").split(separator: ":")
            .map { URL(fileURLWithPath: String($0)).standardizedFileURL.path }.contains(target)
    }

    static func runVersion(json: Bool, client: ControlClient, appBundle: URL? = enclosingAppBundle(),
                           output: (String) -> Void = { print($0) }) -> Int32 {
        let cliVersion = bundleVersion(in: appBundle)
        let appVersion = (try? client.send(ControlRequest(command: "version"), timeoutSeconds: 2))?.version
        if json { output(Rendering.jsonValue(VersionReport(ok: true, version: cliVersion, appVersion: appVersion))) }
        else if let appVersion, appVersion != cliVersion { output("labtunnel \(cliVersion) (app \(appVersion))") }
        else { output("labtunnel \(cliVersion)") }
        return ExitCode.ok
    }

    static func collectDoctorReport(
        client: ControlClient, appBundle: URL? = enclosingAppBundle(),
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        sshPath: String = "/usr/bin/ssh", sshAgentProbe: () -> SSHAgentStatus = querySSHAgent
    ) -> DoctorReport {
        var checks: [DoctorCheck] = []
        let fm = FileManager.default, sock = client.socketURL.path
        var listResponse: ControlResponse?

        do {
            listResponse = try client.send(ControlRequest(command: "list"), timeoutSeconds: 2)
            if let mode = try? fm.attributesOfItem(atPath: sock)[.posixPermissions] as? Int, mode != 0o600 {
                checks.append(DoctorCheck(name: "app", level: .warn,
                                          detail: "Running; control socket \(sock) has mode \(String(mode, radix: 8)), expected 600."))
            } else {
                checks.append(DoctorCheck(name: "app", level: .ok, detail: "Running; control socket \(sock) (0600)."))
            }
        } catch ControlClient.Failure.unreachable {
            checks.append(DoctorCheck(name: "app", level: .warn,
                                      detail: "Not running (\(fm.fileExists(atPath: sock) ? "stale socket" : "no socket") at \(sock))."))
        } catch {
            checks.append(DoctorCheck(name: "app", level: .warn, detail: "\(error)"))
        }

        let setup = AgentSetup.status(appBundle: appBundle, home: home)
        if setup.isComplete {
            checks.append(DoctorCheck(name: "setup", level: .ok, detail: "CLI symlink (\(setup.cliLink.path)) and skill (\(setup.skillFile.path)) are up to date."))
        } else {
            var issues: [String] = []
            if !setup.cliInstalled { issues.append("CLI symlink missing at \(setup.cliLink.path)") }
            else if !setup.cliMatchesBundle { issues.append("CLI symlink points to a different bundle") }
            if !setup.skillInstalled { issues.append("skill missing at \(setup.skillFile.path)") }
            else if !setup.skillUpToDate { issues.append("skill differs from app bundle") }
            checks.append(DoctorCheck(name: "setup", level: .warn, detail: "\(issues.joined(separator: "; ")). Run 'labtunnel setup'."))
        }

        let binDir = setup.cliLink.deletingLastPathComponent()
        let inPATH = isInPATH(binDir, environment: environment)
        checks.append(DoctorCheck(name: "path", level: inPATH ? .ok : .warn,
                                  detail: "\(binDir.standardizedFileURL.path) is \(inPATH ? "in" : "not in") PATH."))

        if !fm.isExecutableFile(atPath: sshPath) {
            checks.append(DoctorCheck(name: "ssh", level: .fail, detail: "\(sshPath) is missing or not executable."))
        } else {
            let (lvl, msg): (CheckLevel, String) = switch sshAgentProbe() {
            case .loaded(let n): (.ok, "\(sshPath) available; ssh-agent has \(n) \(n == 1 ? "key" : "keys") loaded.")
            case .noKeys: (.warn, "\(sshPath) available; ssh-agent has 0 keys loaded.")
            case .noAgent: (.warn, "\(sshPath) available; ssh-agent is not running or reachable.")
            case .error(let s): (.warn, "\(sshPath) available; ssh-add -l exited with status \(s).")
            }
            checks.append(DoctorCheck(name: "ssh", level: lvl, detail: msg))
        }

        if let list = listResponse {
            if list.ok {
                let connected = list.tunnels.filter { $0.state == "connected" }.count
                let failed = list.tunnels.filter { $0.state == "failed" }.map(\.name)
                let closed = list.tunnels.filter { $0.state == "connected" && $0.remote == "notListening" }.map(\.name)
                var parts = ["\(connected)/\(list.tunnels.count) connected"]
                if !failed.isEmpty { parts.append("failed: \(failed.joined(separator: ", "))") }
                if !closed.isEmpty { parts.append("remote closed: \(closed.joined(separator: ", "))") }
                checks.append(DoctorCheck(name: "tunnels", level: failed.isEmpty && closed.isEmpty ? .ok : .warn,
                                          detail: parts.joined(separator: "; ") + "."))
            } else {
                checks.append(DoctorCheck(name: "tunnels", level: .warn, detail: list.error ?? "Could not list tunnels."))
            }
        }
        return DoctorReport(ok: !checks.contains { $0.level == .fail }, checks: checks)
    }

    static func runDoctor(json: Bool, client: ControlClient, appBundle: URL? = enclosingAppBundle(),
                          home: URL = FileManager.default.homeDirectoryForCurrentUser,
                          environment: [String: String] = ProcessInfo.processInfo.environment,
                          sshPath: String = "/usr/bin/ssh", sshAgentProbe: () -> SSHAgentStatus = querySSHAgent,
                          output: (String) -> Void = { print($0) }) -> Int32 {
        let report = collectDoctorReport(client: client, appBundle: appBundle, home: home,
                                         environment: environment, sshPath: sshPath, sshAgentProbe: sshAgentProbe)
        output(json ? Rendering.jsonValue(report) : Rendering.doctor(report))
        return report.ok ? ExitCode.ok : ExitCode.failure
    }

    private static func querySSHAgent() -> SSHAgentStatus {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
        p.arguments = ["-l"]
        p.standardInput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let stdout = Pipe()
        p.standardOutput = stdout
        do { try p.run() } catch { return .error(-1) }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        switch p.terminationStatus {
        case 0: return .loaded(String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count)
        case 1: return .noKeys
        case 2: return .noAgent
        default: return .error(p.terminationStatus)
        }
    }

    private static func runSetup(output: (String) -> Void, errorOutput: (String) -> Void) -> Int32 {
        guard let bundle = enclosingAppBundle() else {
            errorOutput("setup only works from the installed app. Run it as ~/.local/bin/labtunnel or from LabTunnel.app/Contents/Helpers.")
            return ExitCode.failure
        }
        do {
            let installed = try AgentSetup.install(appBundle: bundle)
            output("CLI:   \(installed.cliLink.path)")
            output("Skill: \(installed.skillFile.path)")
            let binDir = installed.cliLink.deletingLastPathComponent()
            if !isInPATH(binDir) { output("Note: \(binDir.path) is not on your PATH. Add it to run `labtunnel` directly.") }
            return ExitCode.ok
        } catch {
            errorOutput("\(error)")
            return ExitCode.failure
        }
    }
}

extension TunnelFields {
    var changesConnection: Bool {
        host != nil || remoteHost != nil || remotePort != nil || localPort != nil || useFreePortIfBusy != nil
    }
}
