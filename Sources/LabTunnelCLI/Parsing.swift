import Foundation
import LabTunnelControl

struct UsageError: Error, Equatable { let message: String }

struct Options: Equatable {
    var json = false
    var wait = true
    var timeout = 20.0
}

enum Invocation: Equatable {
    case help, setup
    case version(json: Bool), doctor(json: Bool)
    case open(target: String, connectIfIdle: Bool, options: Options)
    case request(ControlRequest, Options)
}

enum Parsing {
    private static let fieldFlags: Set<String> = [
        "name", "host", "remote-host", "remote-port", "local-port", "scheme",
        "connect-on-launch", "no-connect-on-launch", "free-port", "no-free-port",
    ]
    private static let boolFlags: Set<String> = [
        "json", "all", "no-wait", "no-connect", "connect",
        "connect-on-launch", "no-connect-on-launch", "free-port", "no-free-port",
    ]
    private static let allowedFlags: [String: Set<String>] = [
        "list": ["group", "json"], "status": ["group", "json"],
        "add": fieldFlags.union(["group", "connect", "no-wait", "timeout", "json"]),
        "update": fieldFlags.union(["group", "no-wait", "timeout", "json"]),
        "remove": ["json"], "open": ["no-connect", "timeout", "json"], "hosts": ["json"],
        "connect": ["group", "all", "no-wait", "timeout", "json"],
        "disconnect": ["group", "all", "json"], "recheck": ["group", "all", "json"],
    ]

    static func parse(_ arguments: [String]) throws -> Invocation {
        if arguments.prefix(while: { $0 != "--" }).contains(where: { $0 == "-h" || $0 == "--help" }) { return .help }

        var args = arguments[...]
        guard let command = args.popFirst() else { return .help }
        if command == "help" { return .help }
        if command == "setup" {
            if let extra = args.first { throw UsageError(message: "setup takes no arguments, got '\(extra)'.") }
            return .setup
        }
        if ["version", "--version", "-v"].contains(command) { return .version(json: try parseJSONOnly(args, command: "version")) }
        if command == "doctor" { return .doctor(json: try parseJSONOnly(args, command: "doctor")) }
        guard let commandFlags = allowedFlags[command] else { throw UsageError(message: "Unknown command '\(command)'.") }

        var request = ControlRequest(command: command), options = Options()
        var positionals: [String] = [], group: String?, connectIfIdle = true, stopOptions = false

        while let arg = args.popFirst() {
            if !stopOptions && arg == "--" {
                stopOptions = true
                continue
            }
            if stopOptions || !arg.hasPrefix("--") {
                positionals.append(arg)
                continue
            }

            var name = String(arg.dropFirst(2))
            var inline: String?
            if let eq = name.firstIndex(of: "=") {
                inline = String(name[name.index(after: eq)...])
                name = String(name[..<eq])
            }
            if boolFlags.contains(name), inline != nil { throw UsageError(message: "--\(name) does not take a value.") }
            guard commandFlags.contains(name) else {
                throw UsageError(message: fieldFlags.contains(name) && command != "add" && command != "update"
                    ? "--\(name) only applies to add and update."
                    : "Unknown or unsupported option --\(name) for \(command).")
            }

            func value() throws -> String {
                if let inline { return inline }
                guard let next = args.popFirst() else { throw UsageError(message: "--\(name) needs a value.") }
                return next
            }
            func port() throws -> Int {
                let raw = try value()
                guard let n = Int(raw), (1...65535).contains(n) else {
                    throw UsageError(message: "--\(name) must be a port between 1 and 65535, got '\(raw)'.")
                }
                return n
            }

            switch name {
            case "json": options.json = true
            case "all": request.all = true
            case "no-wait": options.wait = false
            case "no-connect": connectIfIdle = false
            case "connect": request.connect = true
            case "group": group = try value()
            case "timeout":
                guard let s = Double(try value()), s.isFinite, s > 0, s <= 86_400 else {
                    throw UsageError(message: "--timeout must be between 0 and 86400 seconds.")
                }
                options.timeout = s
            case "name": request.fields.name = try value()
            case "host": request.fields.host = try value()
            case "remote-host": request.fields.remoteHost = try value()
            case "remote-port": request.fields.remotePort = try port()
            case "local-port": request.fields.localPort = try port()
            case "scheme":
                let raw = try value().lowercased()
                guard ["http", "https", "tcp"].contains(raw) else { throw UsageError(message: "--scheme must be http, https or tcp.") }
                request.fields.scheme = raw
            case "connect-on-launch": request.fields.connectOnLaunch = true
            case "no-connect-on-launch": request.fields.connectOnLaunch = false
            case "free-port": request.fields.useFreePortIfBusy = true
            case "no-free-port": request.fields.useFreePortIfBusy = false
            default: throw UsageError(message: "Unknown option --\(name).")
            }
        }

        if command == "add" || command == "update" { request.fields.group = group } else { request.group = group }
        let selectorModes = (!positionals.isEmpty ? 1 : 0) + (request.group != nil ? 1 : 0) + (request.all ? 1 : 0)
        if selectorModes > 1 { throw UsageError(message: "Use only one of tunnel targets, --group or --all.") }

        switch command {
        case "add":
            guard positionals.isEmpty else { throw UsageError(message: "add takes options only, got '\(positionals[0])'.") }
            guard request.fields.name != nil, request.fields.host != nil, request.fields.remotePort != nil else {
                throw UsageError(message: "add needs --name, --host and --remote-port.")
            }
        case "update":
            guard positionals.count == 1 else { throw UsageError(message: "update needs exactly one tunnel name or id.") }
            guard !request.fields.isEmpty else { throw UsageError(message: "update needs at least one option to change.") }
            request.targets = positionals
        case "remove":
            guard !positionals.isEmpty else { throw UsageError(message: "remove needs at least one tunnel name or id.") }
            request.targets = positionals
        case "connect", "disconnect", "recheck":
            guard selectorModes == 1 else { throw UsageError(message: "\(command) needs a tunnel name, --group or --all.") }
            request.targets = positionals
        case "open":
            guard positionals.count == 1 else { throw UsageError(message: "open needs exactly one tunnel name or id.") }
            return .open(target: positionals[0], connectIfIdle: connectIfIdle, options: options)
        case "hosts", "list":
            guard positionals.isEmpty else { throw UsageError(message: "\(command) takes options only, got '\(positionals[0])'.") }
        default:
            request.targets = positionals
        }
        return .request(request, options)
    }

    private static func parseJSONOnly(_ args: ArraySlice<String>, command: String) throws -> Bool {
        var json = false
        for arg in args {
            if arg == "--json" { json = true }
            else if arg.hasPrefix("--") { throw UsageError(message: "Unknown option \(arg) for \(command).") }
            else { throw UsageError(message: "\(command) takes no arguments, got '\(arg)'.") }
        }
        return json
    }
}
