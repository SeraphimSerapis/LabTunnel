import Darwin
import Foundation
import LabTunnelControl
import XCTest
@testable import LabTunnel
@testable import LabTunnelCLI

final class ModelAndEngineTests: XCTestCase {
    private func spawnSleeper() throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        addTeardownBlock { if p.isRunning { p.terminate() } }
        return p
    }

    private func waitUntil(_ condition: () -> Bool, seconds: Double = 2.0) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if condition() { return true }; usleep(10_000) }
        return condition()
    }

    // MARK: Tunnel model & invariants

    func testTunnelLegacyDecodeRoundTripAndRoute() throws {
        let legacy = #"{"id":"11111111-1111-1111-1111-111111111111","name":"Old","host":"box","remotePort":80,"localPort":80}"#
        let decodedLegacy = try JSONDecoder().decode(Tunnel.self, from: Data(legacy.utf8))
        XCTAssertEqual(decodedLegacy.scheme, .http)
        XCTAssertEqual(decodedLegacy.group, "")
        XCTAssertFalse(decodedLegacy.connectOnLaunch)
        XCTAssertFalse(decodedLegacy.useFreePortIfBusy)
        XCTAssertEqual(decodedLegacy.remoteHost, "127.0.0.1")

        for rh in ["10.0.0.5", "::1", "fd00::42"] {
            let t = Tunnel(name: "SVC", host: "jump", remotePort: 8080, localPort: 8081, scheme: .https,
                           group: "Infra", connectOnLaunch: true, useFreePortIfBusy: true, remoteHost: rh)
            let roundTrip = try JSONDecoder().decode(Tunnel.self, from: JSONEncoder().encode(t))
            XCTAssertEqual(roundTrip, t)
        }

        var t = Tunnel(name: "A", host: "prometheus", remotePort: 5173, localPort: 5173)
        XCTAssertEqual(t.route(localPort: 65000), "prometheus:5173 → localhost:65000")
        XCTAssertEqual(t.url(localPort: 8080)?.absoluteString, "http://127.0.0.1:8080")
        t.scheme = .https; XCTAssertEqual(t.url(localPort: 8443)?.absoluteString, "https://127.0.0.1:8443")
        t.scheme = .tcp; XCTAssertNil(t.url(localPort: 5432))
        t.remoteHost = "db.internal"
        XCTAssertEqual(t.route(localPort: 15432), "prometheus → db.internal:5173 → localhost:15432")
    }

    func testSSHArgumentsSameConnectionAndPIDRegistryParity() {
        let base = Tunnel(name: "A", host: "jump", remotePort: 80, localPort: 8080, remoteHost: "127.0.0.1")
        for rh in ["127.0.0.1", "10.0.0.5", "fd00::1", "[::1]"] {
            var t = base; t.remoteHost = rh
            let args = t.sshArguments(localPort: 8080)
            XCTAssertTrue(args.contains("-a") && args.contains("-x") && args.contains("BatchMode=yes"))
            XCTAssertEqual(Array(args.suffix(2)), ["--", "jump"])
            XCTAssertTrue(PIDRegistry.isLabTunnelSSHArguments(args), "PIDRegistry must recognize args for \(rh)")
        }
        XCTAssertEqual(Tunnel(name: "B", host: "jump", remotePort: 80, localPort: 8080, remoteHost: "fd00::1")
            .sshArguments(localPort: 8080).first(where: { $0.contains("fd00") }), "127.0.0.1:8080:[fd00::1]:80")

        // Invariant parity: Tunnel.sameConnection <-> TunnelFields.changesConnection across every field.
        let checks: [(TunnelFields, (inout Tunnel) -> Void, Bool)] = [
            (TunnelFields(name: "B"), { $0.name = "B" }, false),
            (TunnelFields(group: "G"), { $0.group = "G" }, false),
            (TunnelFields(scheme: "tcp"), { $0.scheme = .tcp }, false),
            (TunnelFields(connectOnLaunch: true), { $0.connectOnLaunch = true }, false),
            (TunnelFields(host: "other"), { $0.host = "other" }, true),
            (TunnelFields(remoteHost: "10.0.0.2"), { $0.remoteHost = "10.0.0.2" }, true),
            (TunnelFields(remotePort: 81), { $0.remotePort = 81 }, true),
            (TunnelFields(localPort: 8081), { $0.localPort = 8081 }, true),
            (TunnelFields(useFreePortIfBusy: true), { $0.useFreePortIfBusy = true }, true),
        ]
        for (fields, mutate, expectedChange) in checks {
            var modified = base; mutate(&modified)
            XCTAssertEqual(fields.changesConnection, expectedChange)
            XCTAssertEqual(!base.sameConnection(as: modified), expectedChange)
        }
    }

    func testValidationRejectsInjectionAndMalformedRemoteHost() {
        for rh in ["127.0.0.1", "10.0.0.5", "::1", "[fd00::1]", "fe80::1%en0", "db.internal"] {
            XCTAssertNil(Tunnel.validate(name: "A", host: "user@box", remoteHost: rh, remotePort: 80, localPort: 8080), rh)
        }
        let badInputs: [(String, String, String, Int?, Int?)] = [
            (" ", "box", "127.0.0.1", 80, 80), ("\n", "box", "127.0.0.1", 80, 80), ("a\nb", "box", "127.0.0.1", 80, 80),
            ("A", "", "127.0.0.1", 80, 80), ("A", "-oProxyCommand=x", "127.0.0.1", 80, 80),
            ("A", "a b", "127.0.0.1", 80, 80), ("A", "box\0x", "127.0.0.1", 80, 80),
            ("A", "box", "", 80, 80), ("A", "box", "-bad", 80, 80), ("A", "box", "a/b", 80, 80), ("A", "box", "a;b", 80, 80),
            ("A", "box", "[10.0.0.1", 80, 80), ("A", "box", "10.0.0.1:80", 80, 80), ("A", "box", "a]b", 80, 80),
            ("A", "box", "127.0.0.1", 0, 80), ("A", "box", "127.0.0.1", 80, 65536), ("A", "box", "127.0.0.1", nil, 80),
        ]
        for (n, h, rh, rp, lp) in badInputs {
            XCTAssertNotNil(Tunnel.validate(name: n, host: h, remoteHost: rh, remotePort: rp, localPort: lp))
        }
    }

    // MARK: Ports

    func testPortsBindFamiliesTimeWaitAndRemoteProbing() {
        XCTAssertFalse(isLocalPortInUse(0)); XCTAssertFalse(isLocalPortInUse(65536))
        XCTAssertFalse(isProcessListening(pid: getpid(), port: 0))
        XCTAssertNil(probeRemoteListening(localPort: 0)); XCTAssertNil(probeRemoteListening(localPort: 70000))

        let v4Loop = makeIPv4Listener(address: "127.0.0.1")
        XCTAssertTrue(isLocalPortInUse(v4Loop.port))
        XCTAssertTrue(isProcessListening(pid: getpid(), port: v4Loop.port))
        let other = firstFreePort(from: v4Loop.port + 1) ?? 65534
        XCTAssertFalse(isProcessListening(pid: getpid(), port: other))
        XCTAssertFalse(isProcessListening(pid: -1, port: v4Loop.port))
        XCTAssertNotEqual(firstFreePort(from: v4Loop.port, skipping: [v4Loop.port + 1]), v4Loop.port + 1)
        XCTAssertNil(firstFreePort(from: 70000))
        close(v4Loop.fd)

        for listener in [makeIPv4Listener(address: "0.0.0.0"),
                         makeIPv6Listener(address: in6addr_loopback),
                         makeIPv6Listener(address: in6addr_any)] {
            XCTAssertTrue(isLocalPortInUse(listener.port))
            close(listener.fd)
        }

        // TIME_WAIT reuse check + remote probes (closed / silent / server-speaks / local-closed).
        let (lfd, lport) = makeIPv4Listener()
        let cli = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(lport)).bigEndian; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(cli, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        let accepted = accept(lfd, nil, nil)
        XCTAssertGreaterThanOrEqual(accepted, 0)
        if accepted >= 0 { close(accepted) }
        usleep(50_000); close(cli); close(lfd); usleep(50_000)
        XCTAssertFalse(isLocalPortInUse(lport))

        let pClosed = makeIPv4Listener(); serveOnce(pClosed.fd) { close($0) }
        XCTAssertEqual(probeRemoteListening(localPort: pClosed.port, timeoutMs: 400), false); close(pClosed.fd)

        let silentDone = DispatchSemaphore(value: 0)
        let silentExited = DispatchSemaphore(value: 0)
        let pSilent = makeIPv4Listener()
        serveOnce(pSilent.fd) { c in
            _ = silentDone.wait(timeout: .now() + .seconds(5))
            close(c)
            silentExited.signal()
        }
        let silentResult = probeRemoteListening(localPort: pSilent.port, timeoutMs: 250)
        XCTAssertEqual(silentResult, true)
        silentDone.signal()
        if silentResult == true { XCTAssertEqual(silentExited.wait(timeout: .now() + .seconds(2)), .success) }
        close(pSilent.fd)

        let speaksDone = DispatchSemaphore(value: 0)
        let speaksExited = DispatchSemaphore(value: 0)
        let pSpeaks = makeIPv4Listener()
        serveOnce(pSpeaks.fd) { c in
            var b: UInt8 = 65
            send(c, &b, 1, 0)
            _ = speaksDone.wait(timeout: .now() + .seconds(5))
            close(c)
            speaksExited.signal()
        }
        let speaksResult = probeRemoteListening(localPort: pSpeaks.port, timeoutMs: 400)
        XCTAssertEqual(speaksResult, true)
        speaksDone.signal()
        if speaksResult == true { XCTAssertEqual(speaksExited.wait(timeout: .now() + .seconds(2)), .success) }
        close(pSpeaks.fd)

        let pMissing = makeIPv4Listener(); close(pMissing.fd)
        XCTAssertNil(probeRemoteListening(localPort: pMissing.port, timeoutMs: 200))
    }

    // MARK: SSHConfig

    func testSSHConfigDirectivesIncludesAndLiveReload() throws {
        XCTAssertEqual(SSHConfig.hosts(in: "# c\nHost *\nHost olympus tower\nhost=lower\nHost *.x !bad web?\nHost \"my host\" app=prod\n"),
                       ["olympus", "tower", "lower", "my host", "app=prod"])
        XCTAssertEqual(SSHConfig.includePatterns(in: "Include \"conf dir/*.conf\" extra=part.conf\n  include ~/other\n"),
                       ["conf dir/*.conf", "extra=part.conf", "~/other"])

        let home = FileManager.default.temporaryDirectory.appendingPathComponent("lt-ssh-\(UUID())")
        let confDir = home.appendingPathComponent(".ssh/conf dir")
        try FileManager.default.createDirectory(at: confDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        try "Include \"conf dir/*.conf\"\nHost Zeta\n".write(to: home.appendingPathComponent(".ssh/config"), atomically: true, encoding: .utf8)
        try "Include \"~/.ssh/conf dir/../conf dir/one=1.conf\"\nHost beta\n".write(
            to: confDir.appendingPathComponent("one=1.conf"), atomically: true, encoding: .utf8)
        XCTAssertEqual(SSHConfig.loadHosts(home: home), ["beta", "Zeta"])

        // Adding a file is visible immediately (no stale directory cache).
        try "Host alpha\n".write(to: confDir.appendingPathComponent("two.conf"), atomically: true, encoding: .utf8)
        XCTAssertEqual(SSHConfig.loadHosts(home: home), ["alpha", "beta", "Zeta"])
        XCTAssertEqual(SSHConfig.loadHosts(home: FileManager.default.temporaryDirectory.appendingPathComponent("nope-\(UUID())")), [])
    }

    // MARK: Traffic

    func testTrafficParseCounterRestartAndFormatting() {
        XCTAssertEqual(TrafficMonitor.parse("ssh.36789,390,870,")?.pid, 36789)
        XCTAssertEqual(TrafficMonitor.parse("io.tailscale.ip.13965,12,34,")?.down, 34)
        XCTAssertEqual(TrafficMonitor.parse("Google Chrome.2880,100,200,")?.up, 100)
        for bad in [",bytes_in,bytes_out,", ".123,5,6,", "ssh.0,5,6,", "ssh.abc,5,6,", "ssh.1,abc,6,", "ssh.1,5,abc,", "nosuffix,1,2,", ""] {
            XCTAssertNil(TrafficMonitor.parse(bad), bad)
        }

        var c = TrafficCounter()
        c.sample(up: 0, down: 0, at: 10.0)
        c.sample(up: 1000, down: 4000, at: 12.0)
        XCTAssertEqual(c.current, Traffic(up: 1000, down: 4000, upRate: 500, downRate: 2000))

        // Counterexample I6 fix: nettop restarts while ssh stays alive -> pauseRates() avoids double-counting.
        c.pauseRates()
        XCTAssertEqual(c.current, Traffic(up: 1000, down: 4000, upRate: 0, downRate: 0))
        c.sample(up: 1200, down: 4500, at: 15.0)
        XCTAssertEqual(c.current, Traffic(up: 1200, down: 4500, upRate: 0, downRate: 0))

        // ssh exits while nettop was down -> endSession() still preserves session bytes across restart.
        c.pauseRates()
        c.endSession()
        c.sample(up: 50, down: 100, at: 20.0)
        c.sample(up: 150, down: 300, at: 22.0)
        XCTAssertEqual(c.current, Traffic(up: 1350, down: 4800, upRate: 50, downRate: 100))

        c.sample(up: 10, down: 10, at: 23.0)
        XCTAssertEqual(c.current.upRate, 0)

        XCTAssertEqual(TrafficFormat.bytes(0), "0 B")
        XCTAssertEqual(TrafficFormat.summary(Traffic(up: 390, down: 870)), "↑ 390 B  ↓ 870 B")
        XCTAssertTrue(TrafficFormat.summary(Traffic(up: 2048, down: 5 * 1024 * 1024, upRate: 0, downRate: 1024)).contains("/s"))
        XCTAssertFalse(TrafficFormat.summary(Traffic(up: 2048, down: 4096)).contains("/s"))
    }

    func testTrafficCounterOverflowExtremeRatesAndIdleSuppression() throws {
        var c = TrafficCounter()
        c.sample(up: -10, down: -5, at: 1.0)
        XCTAssertEqual(c.current, Traffic(up: 0, down: 0, upRate: 0, downRate: 0))

        c.sample(up: Int.max - 5, down: Int.max - 2, at: 2.0)
        c.endSession()
        c.sample(up: 100, down: 50, at: 3.0)
        XCTAssertEqual(c.current.up, Int.max)
        XCTAssertEqual(c.current.down, Int.max)
        c.endSession()
        c.sample(up: 10, down: 20, at: 4.0)
        XCTAssertEqual(c.current.up, Int.max)
        XCTAssertEqual(c.current.down, Int.max)

        var badTime = TrafficCounter()
        badTime.sample(up: 10, down: 20, at: .nan)
        badTime.sample(up: 20, down: 40, at: .infinity)
        badTime.sample(up: 30, down: 60, at: 5.0)
        badTime.sample(up: 50, down: 80, at: 5.0)
        XCTAssertEqual(badTime.current.upRate, 0)
        XCTAssertEqual(badTime.current.downRate, 0)
        badTime.sample(up: 60, down: 100, at: 4.0)
        XCTAssertEqual(badTime.current.upRate, 0)
        XCTAssertEqual(badTime.current.downRate, 0)

        for extreme in [
            Traffic(up: Int.min, down: -1, upRate: .nan, downRate: .infinity),
            Traffic(up: Int.max, down: Int.max, upRate: -.infinity, downRate: 1e300),
            Traffic(up: 10, down: 20, upRate: -1e300, downRate: Double(Int.max) * 2),
        ] {
            let text = TrafficFormat.summary(extreme)
            XCTAssertFalse(text.isEmpty)
        }
        XCTAssertFalse(TrafficFormat.summary(Traffic(up: 0, down: 0, upRate: .nan, downRate: -.infinity)).contains("/s"))
        XCTAssertTrue(TrafficFormat.summary(Traffic(up: 0, down: 0, upRate: .infinity, downRate: 1e300)).contains("/s"))

        var filter = TrafficStreamFilter()
        XCTAssertTrue(filter.ingest(Data(",bytes_in,bytes_out,\r\nssh.42,10,20,\r\n".utf8)).isEmpty)

        filter.track(pid: 42)
        // Split across a CRLF boundary and include an untracked process.
        XCTAssertTrue(filter.ingest(Data(",bytes_in,bytes_out,\r\nother.99,1,2,\r\nssh.42,10".utf8)).isEmpty)
        let f1 = filter.ingest(Data("0,200,\r\n".utf8))
        XCTAssertEqual(f1.count, 1)
        XCTAssertEqual(f1[0][42]?.up, 100)
        XCTAssertEqual(f1[0][42]?.down, 200)
        XCTAssertNil(f1[0][99])

        let f2 = filter.ingest(Data(",bytes_in,bytes_out,\nssh.42,500,800,\n".utf8))
        XCTAssertEqual(f2.count, 1)
        XCTAssertEqual(f2[0][42]?.up, 500)

        // First unchanged frame emits once so rates decay to 0.
        let f3 = filter.ingest(Data(",bytes_in,bytes_out,\nssh.42,500,800,\n".utf8), at: 12.0)
        XCTAssertEqual(f3.count, 1)
        XCTAssertEqual(f3[0][42]?.up, 500)
        XCTAssertNil(f3[0][42]?.previousTime)

        // Subsequent unchanged frames are suppressed while advancing lastSeenAt.
        XCTAssertTrue(filter.ingest(Data(",bytes_in,bytes_out,\nssh.42,500,800,\n".utf8), at: 13.0).isEmpty)
        XCTAssertTrue(filter.ingest(Data(",bytes_in,bytes_out,\nssh.42,500,800,\n".utf8), at: 611.0).isEmpty)

        // New delta emits immediately with previousTime anchored to the last suppressed idle frame.
        let f6 = filter.ingest(Data(",bytes_in,bytes_out,\nssh.42,600500,800,\n".utf8), at: 612.0)
        XCTAssertEqual(f6.count, 1)
        XCTAssertEqual(f6[0][42]?.up, 600500)
        XCTAssertEqual(f6[0][42]?.previousTime, 611.0)

        // Verify resumed burst rate uses the 1s interval (600,000 B/s), not the 600s idle gap (1,000 B/s).
        var burstCounter = TrafficCounter()
        burstCounter.sample(up: 500, down: 800, at: 12.0)
        let burst = try XCTUnwrap(f6[0][42])
        burstCounter.sample(up: burst.up, down: burst.down, at: 612.0, previousTime: burst.previousTime)
        XCTAssertEqual(burstCounter.current.upRate, 600_000, accuracy: 0.001)

        // After pauseRates() (nettop restart), previousTime must not resurrect stale rate math.
        burstCounter.pauseRates()
        burstCounter.sample(up: 601_000, down: 800, at: 613.0, previousTime: 612.0)
        XCTAssertEqual(burstCounter.current.upRate, 0)

        // Untracking and re-tracking resets idle suppression state.
        filter.untrack(pid: 42)
        XCTAssertTrue(filter.ingest(Data(",bytes_in,bytes_out,\nssh.42,600,800,\n".utf8)).isEmpty)
        filter.track(pid: 42)
        XCTAssertEqual(filter.ingest(Data(",bytes_in,bytes_out,\nssh.42,600,800,\n".utf8)).count, 1)

        // Oversized pending buffer without newline is dropped safely.
        XCTAssertTrue(filter.ingest(Data(repeating: UInt8(ascii: "x"), count: (1 << 20) + 16)).isEmpty)
    }

    // MARK: OutputTail, Watchdog & PIDRegistry

    func testOutputTailDrainsStreamsLinesAndExtractsErrors() throws {
        let tail = OutputTail(limit: 1024)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "i=0; while [ $i -lt 3000 ]; do echo \"ch $i: open failed\" >&2; i=$((i+1)); done; echo 'last line' >&2"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = tail.pipe
        let exp = expectation(description: "chatty exits")
        let out = Locked("")
        p.terminationHandler = { _ in
            let text = tail.text()
            out.withValue { $0 = text }
            exp.fulfill()
        }
        try p.run(); wait(for: [exp], timeout: 10)
        let output = out.withValue { $0 }
        XCTAssertTrue(output.hasSuffix("last line\n")); XCTAssertLessThanOrEqual(output.utf8.count, 1024)

        let lines = Locked([String]())
        let tail2 = OutputTail(limit: 12) { line in lines.withValue { $0.append(line) } }
        let writer = tail2.pipe.fileHandleForWriting
        try writer.write(contentsOf: Data("first\r\nsecond\n123456789012".utf8))
        XCTAssertTrue(waitUntil { lines.withValue { $0 == ["first", "second"] } })
        XCTAssertEqual(tail2.text(waitingUpTo: .milliseconds(50)), "123456789012")
        XCTAssertNil(tail2.pipe.fileHandleForReading.readabilityHandler)
        try? writer.close()

        XCTAssertEqual(OutputTail.extractError(from: "@@@@@@\n@ WARN @\nHost key verification failed.\n"), "Host key verification failed.")
        XCTAssertEqual(OutputTail.extractError(from: "bind: Address already in use\nCould not request local forwarding.\n"), "bind: Address already in use")
        XCTAssertNil(OutputTail.extractError(from: "@@@\n \r\n"))
    }

    func testWatchdogTracksKillsSparesAndResistsDirtyIFS() throws {
        let prevIFS = getenv("IFS").map { String(cString: $0) }
        setenv("IFS", ",", 1)
        defer { if let prevIFS { setenv("IFS", prevIFS, 1) } else { unsetenv("IFS") } }

        let victim = try spawnSleeper(), spared = try spawnSleeper()
        let wd = try Watchdog()
        defer { wd.stop() }
        wd.track(victim.processIdentifier); wd.track(victim.processIdentifier)
        wd.track(spared.processIdentifier); wd.untrack(spared.processIdentifier)
        let bystander = try spawnSleeper()

        wd.simulateAppExit()
        XCTAssertTrue(waitUntil { !victim.isRunning })
        XCTAssertTrue(spared.isRunning && bystander.isRunning)

        let spared2 = try spawnSleeper()
        let wd2 = try Watchdog()
        wd2.track(spared2.processIdentifier)
        wd2.stop(); wd2.waitUntilExit(); wd2.simulateAppExit()
        XCTAssertTrue(spared2.isRunning)
    }

    func testPIDRegistryReapsOnlyOurTunnelsAndSkipsNoOpWrites() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lt-reg-\(UUID())")
        let url = dir.appendingPathComponent("ssh-pids.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        func spawnSSH(_ extra: [String]) throws -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = extra + ["-o", "ProxyCommand=sleep 30", "-o", "BatchMode=yes", "example.invalid"]
            p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try p.run(); addTeardownBlock { if p.isRunning { p.terminate() } }; return p
        }
        let unrelated = try spawnSSH([]), split = try spawnSSH(["-N", "-o", "ControlPath=none", "-L", "127.0.0.1:22998:127.0.0.1:22"]),
            joined = try spawnSSH(["-N", "-o", "ControlPath=none", "-L127.0.0.1:22997:127.0.0.1:22"])
        XCTAssertTrue(waitUntil {
            PIDRegistry.isLabTunnelSSH(split.processIdentifier)
                && PIDRegistry.isLabTunnelSSH(joined.processIdentifier)
                && (PIDRegistry.arguments(of: unrelated.processIdentifier)?.contains("example.invalid") == true)
        })
        XCTAssertTrue(PIDRegistry.isLabTunnelSSH(split.processIdentifier))
        XCTAssertTrue(PIDRegistry.isLabTunnelSSH(joined.processIdentifier))
        XCTAssertFalse(PIDRegistry.isLabTunnelSSH(unrelated.processIdentifier))
        XCTAssertFalse(PIDRegistry.isLabTunnelSSH(getpid()))

        let reg = PIDRegistry(url: url)
        reg.reapOrphans(); XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        reg.remove(99999); XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        reg.add(unrelated.processIdentifier); reg.add(split.processIdentifier); reg.add(split.processIdentifier); reg.add(getpid())
        XCTAssertEqual(try JSONDecoder().decode([Int32].self, from: Data(contentsOf: url)).count, 3)

        reg.reapOrphans(); split.waitUntilExit()
        XCTAssertFalse(split.isRunning); XCTAssertTrue(unrelated.isRunning)
        XCTAssertEqual(try JSONDecoder().decode([Int32].self, from: Data(contentsOf: url)), [])
    }

    // MARK: AgentSetup, UnixSocket, InstanceLock, Protocol

    func testAgentSetupStatusInstallAndBrokenSymlink() throws {
        let (root, bundle, other, home) = try makeFakeBundleAndHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        XCTAssertFalse(AgentSetup.status(appBundle: bundle, home: home).isComplete)
        let installed = try AgentSetup.install(appBundle: bundle, home: home)
        XCTAssertTrue(AgentSetup.status(appBundle: bundle, home: home).isComplete)
        XCTAssertTrue(AgentSetup.status(appBundle: nil, home: home).isComplete)

        try "skill v2".write(to: AgentSetup.skillSourceURL(in: bundle), atomically: true, encoding: .utf8)
        XCTAssertFalse(AgentSetup.status(appBundle: bundle, home: home).skillUpToDate)
        XCTAssertFalse(AgentSetup.status(appBundle: other, home: home).cliMatchesBundle)

        // Broken symlink at SKILL.md must be replaced cleanly.
        try fm.removeItem(at: installed.skillFile)
        try fm.createSymbolicLink(atPath: installed.skillFile.path, withDestinationPath: "/nonexistent/skill")
        let refreshed = try AgentSetup.install(appBundle: bundle, home: home)
        XCTAssertEqual(try String(contentsOf: refreshed.skillFile, encoding: .utf8), "skill v2")

        // Real file at CLI link path must never be overwritten.
        try fm.removeItem(at: installed.cliLink)
        try "mine".write(to: installed.cliLink, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try AgentSetup.install(appBundle: bundle, home: home))
        XCTAssertEqual(try String(contentsOf: installed.cliLink, encoding: .utf8), "mine")

        let (root2, noHelperBundle, _, home2) = try makeFakeBundleAndHome(helper: false)
        defer { try? FileManager.default.removeItem(at: root2) }
        XCTAssertThrowsError(try AgentSetup.install(appBundle: noHelperBundle, home: home2))
        XCTAssertFalse(fm.fileExists(atPath: home2.appendingPathComponent(".local").path))
    }

    func testUnixSocketInstanceLockAndProtocol() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let (r1, w1) = (fds[0], fds[1]); defer { close(r1) }
        UnixSocket.configure(r1, timeoutSeconds: 5)
        let payload = Data(repeating: UInt8(ascii: "x"), count: 128 * 1024)
        DispatchQueue(label: "test.chunked").async {
            for off in stride(from: 0, to: payload.count, by: 1500) {
                let slice = payload[off..<min(off + 1500, payload.count)]
                slice.withUnsafeBytes { _ = Darwin.write(w1, $0.baseAddress!, $0.count) }
                usleep(200)
            }
            var nl: UInt8 = 0x0A; _ = Darwin.write(w1, &nl, 1); close(w1)
        }
        XCTAssertEqual(UnixSocket.readLine(r1), payload)

        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        close(fds[1]); XCTAssertNil(UnixSocket.readLine(fds[0])); close(fds[0])

        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        UnixSocket.configure(fds[0], timeoutSeconds: 1)
        let partial = Data("partial".utf8); partial.withUnsafeBytes { _ = Darwin.write(fds[1], $0.baseAddress!, $0.count) }
        XCTAssertNil(UnixSocket.readLine(fds[0])); close(fds[0]); close(fds[1])

        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let (r4, w4) = (fds[0], fds[1])
        DispatchQueue.global().async { UnixSocket.writeLine(w4, Data(repeating: 65, count: 200)); close(w4) }
        XCTAssertNil(UnixSocket.readLine(r4, maxBytes: 100)); close(r4)

        let lockDir = FileManager.default.temporaryDirectory.appendingPathComponent("lt-lock-\(UUID())")
        let lockURL = lockDir.appendingPathComponent("nested/instance.lock")
        defer { try? FileManager.default.removeItem(at: lockDir) }
        let l1 = InstanceLock.acquire(at: lockURL)
        XCTAssertNotNil(l1); XCTAssertNil(InstanceLock.acquire(at: lockURL))
        l1?.release(); let l2 = InstanceLock.acquire(at: lockURL); XCTAssertNotNil(l2)
        l1?.release(); XCTAssertNil(InstanceLock.acquire(at: lockURL))
        l2?.release(); XCTAssertNotNil(InstanceLock.acquire(at: lockURL))

        let req = try JSONDecoder().decode(ControlRequest.self, from: Data(#"{"command":"connect","targets":["web"],"group":null,"all":false,"fields":{},"connect":false}"#.utf8))
        XCTAssertNil(req.timeout); XCTAssertNil(req.fields.remoteHost)
        XCTAssertTrue(ControlPaths.defaultDirectoryURL.hasDirectoryPath)
        XCTAssertEqual(ControlPaths.defaultSocketURL.deletingLastPathComponent(), ControlPaths.defaultDirectoryURL)
        XCTAssertFalse(ControlClient(socketURL: shortSocketURL("lt-miss")).isRunning())
    }
}
