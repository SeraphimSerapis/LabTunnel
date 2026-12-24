import Darwin
import Foundation
import XCTest
@testable import LabTunnel
@testable import LabTunnelCLI
@testable import LabTunnelControl

/// Deterministic seeded PRNG (SplitMix64) for reproducible, fast fuzzing.
private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { self.state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(_ upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(next() % UInt64(upperBound))
    }

    mutating func nextBool() -> Bool { (next() & 1) == 1 }

    mutating func pick<T>(_ array: [T]) -> T { array[nextInt(array.count)] }

    mutating func bytes(count: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        for i in 0..<count { out[i] = UInt8(truncatingIfNeeded: next()) }
        return out
    }

    mutating func string(maxLength: Int, alphabet: [String]) -> String {
        let len = nextInt(maxLength + 1)
        var s = ""
        for _ in 0..<len { s += pick(alphabet) }
        return s
    }
}

final class FuzzTests: XCTestCase {
    private static let hostTokens = [
        "a", "b", "0", "1", ".", "-", "_", ":", "[", "]", "%", "/", ";", " ", "\t", "\n", "\r", "\0",
        "127.0.0.1", "::1", "fe80::1", "en0", "box", "user@", "Straße", "straße", "🚀", "🔥", "👨‍👩‍👧‍👦",
        "\u{0007}", "\u{007F}", "\u{2028}",
    ]

    // MARK: 1. Tunnel validation, sshArguments, JSON decoding

    func testFuzzTunnelValidateSSHArgumentsAndJSON() {
        // Verified IPv6 zone / bracket bypass regressions.
        let badRemoteHosts = [
            "[::1%en]0]", "[::1%[en0]", "[::1%en0%1]", "::1%en0:80", "[::1%]", "[%en0]",
            "[[::1]]", "[::1]extra", "::1]", "[::1", "fe80::1%en]0", "fe80::1%[en0",
            "fe80::1%en0%2", "[::1%en0:1]", "[]", "[::1%en0\0]",
        ]
        for rh in badRemoteHosts {
            XCTAssertNotNil(Tunnel.validate(name: "svc", host: "box", remoteHost: rh, remotePort: 80, localPort: 8080),
                            "Must reject malformed remoteHost: \(rh.debugDescription)")
        }
        for validRH in ["::1", "[::1]", "fe80::1%en0", "[fe80::1%en0]", "2001:db8::1", "[2001:db8::1]"] {
            XCTAssertNil(Tunnel.validate(name: "svc", host: "box", remoteHost: validRH, remotePort: 80, localPort: 8080),
                         "Must accept valid IPv6 remoteHost: \(validRH)")
        }

        var rng = SplitMix64(seed: 0x4C616254756E6E65)
        let ports: [Int?] = [nil, Int.min, -1, 0, 1, 22, 80, 443, 8080, 65535, 65536, Int.max]

        for _ in 0..<500 {
            let name = rng.string(maxLength: 8, alphabet: Self.hostTokens)
            let host = rng.string(maxLength: 8, alphabet: Self.hostTokens)
            let remoteHost = rng.string(maxLength: 8, alphabet: Self.hostTokens)
            let rp = rng.pick(ports)
            let lp = rng.pick(ports)

            if Tunnel.validate(name: name, host: host, remoteHost: remoteHost, remotePort: rp, localPort: lp) == nil {
                guard let rp, let lp else {
                    XCTFail("validate accepted nil port")
                    continue
                }
                XCTAssertTrue((1...65535).contains(rp))
                XCTAssertTrue((1...65535).contains(lp))

                let t = Tunnel(
                    name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                    host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                    remotePort: rp, localPort: lp,
                    remoteHost: remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
                )
                let args = t.sshArguments(localPort: lp)
                XCTAssertTrue(PIDRegistry.isLabTunnelSSHArguments(args))
                XCTAssertEqual(Array(args.suffix(2)), ["--", t.host])
                if let lIdx = args.firstIndex(of: "-L"), lIdx + 1 < args.count {
                    let forward = args[lIdx + 1]
                    XCTAssertTrue(forward.hasPrefix("127.0.0.1:\(lp):"))
                    XCTAssertTrue(forward.hasSuffix(":\(rp)"))
                    let openCount = forward.filter { $0 == "[" }.count
                    let closeCount = forward.filter { $0 == "]" }.count
                    XCTAssertEqual(openCount, closeCount)
                    XCTAssertLessThanOrEqual(openCount, 1)
                } else {
                    XCTFail("sshArguments missing -L spec")
                }
            }
        }

        // Seeded Tunnel JSON decoding fuzzing.
        let jsonFragments = [
            "{", "}", "[", "]", ":", ",", "\"id\"", "\"name\"", "\"host\"", "\"remotePort\"", "\"localPort\"",
            "\"scheme\"", "\"group\"", "\"connectOnLaunch\"", "\"useFreePortIfBusy\"", "\"remoteHost\"",
            "\"11111111-1111-1111-1111-111111111111\"", "\"http\"", "\"https\"", "\"tcp\"", "\"ftp\"",
            "null", "true", "false", "0", "-1", "80", "999999999999999999999", "\"🚀\"", "\"\\u0000\"",
        ]
        let decoder = JSONDecoder()
        for _ in 0..<250 {
            if rng.nextBool() {
                let raw = rng.bytes(count: rng.nextInt(128))
                _ = try? decoder.decode(Tunnel.self, from: Data(raw))
            } else {
                let text = rng.string(maxLength: 20, alphabet: jsonFragments)
                _ = try? decoder.decode(Tunnel.self, from: Data(text.utf8))
            }
        }
    }

    // MARK: 2. SSHConfig parsing & filesystem hardening

    func testFuzzSSHConfigParsingAndFilesystem() throws {
        var rng = SplitMix64(seed: 0x535348436F6E6669)
        let tokens = [
            "Host", "host", "HOST", "Include", "include", "INCLUDE", "#", " ", "\t", "=", "\"",
            "\n", "\r\n", "*", "?", "!", "\0", "alpha", "beta-1", "~/x", "conf/*.conf", "🚀", "Straße",
        ]
        for _ in 0..<300 {
            let text = rng.string(maxLength: 40, alphabet: tokens)
            for h in SSHConfig.hosts(in: text) {
                XCTAssertFalse(h.isEmpty)
                XCTAssertFalse(h.contains("*"))
                XCTAssertFalse(h.contains("?"))
                XCTAssertFalse(h.hasPrefix("!"))
                XCTAssertFalse(h.utf8.contains(0))
            }
            for pat in SSHConfig.includePatterns(in: text) {
                XCTAssertFalse(pat.isEmpty)
                XCTAssertFalse(pat.utf8.contains(0))
            }
        }

        // Filesystem adversarial cases: circular includes, symlink loop, FIFO, oversized file, NUL pattern, >256 files.
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("lt-fuzz-ssh-\(UUID())")
        let sshDir = home.appendingPathComponent(".ssh")
        let manyDir = sshDir.appendingPathComponent("many")
        try FileManager.default.createDirectory(at: manyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        // FIFO that would hang indefinitely if read without regular-file check.
        let fifoPath = sshDir.appendingPathComponent("hang.fifo").path
        XCTAssertEqual(mkfifo(fifoPath, 0o600), 0)

        // Circular symlink loop.
        let loopA = sshDir.appendingPathComponent("loop-a.conf")
        let loopB = sshDir.appendingPathComponent("loop-b.conf")
        try FileManager.default.createSymbolicLink(at: loopA, withDestinationURL: loopB)
        try FileManager.default.createSymbolicLink(at: loopB, withDestinationURL: loopA)

        // Circular regular-file include.
        let cycleA = sshDir.appendingPathComponent("cycle-a.conf")
        let cycleB = sshDir.appendingPathComponent("cycle-b.conf")
        try "Include cycle-b.conf\nHost from-cycle-a\n".write(to: cycleA, atomically: true, encoding: .utf8)
        try "Include cycle-a.conf\nHost from-cycle-b\n".write(to: cycleB, atomically: true, encoding: .utf8)

        // Oversized (> 2 MB) file that must be skipped without OOM.
        let huge = sshDir.appendingPathComponent("huge.conf")
        let hugeBody = Data("Host from-huge\n".utf8) + Data(repeating: UInt8(ascii: "#"), count: 2 * 1024 * 1024 + 64)
        try hugeBody.write(to: huge)

        // Directory matched by glob.
        let subdir = sshDir.appendingPathComponent("subdir.conf")
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)

        // Valid symlink to regular file.
        let targetFile = sshDir.appendingPathComponent("real-target.conf")
        try "Host from-symlink\n".write(to: targetFile, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: sshDir.appendingPathComponent("sym.conf"), withDestinationURL: targetFile)

        // Main config referencing all adversarial targets.
        let config = """
        Include ""
        Include "bad\0path"
        Include hang.fifo
        Include loop-a.conf
        Include cycle-a.conf
        Include huge.conf
        Include subdir.conf
        Include sym.conf
        Include config
        Host root-host
        """
        try config.write(to: sshDir.appendingPathComponent("config"), atomically: true, encoding: .utf8)

        let loaded = SSHConfig.loadHosts(home: home)
        XCTAssertTrue(loaded.contains("root-host"))
        XCTAssertTrue(loaded.contains("from-cycle-a"))
        XCTAssertTrue(loaded.contains("from-cycle-b"))
        XCTAssertTrue(loaded.contains("from-symlink"))
        XCTAssertFalse(loaded.contains("from-huge"), "Oversized config (>2 MB) must be skipped")

        // Cap max visited files (256): create 270 small files and verify bounding.
        for i in 0..<270 {
            let name = String(format: "f%03d.conf", i)
            try "Host h\(i)\n".write(to: manyDir.appendingPathComponent(name), atomically: false, encoding: .utf8)
        }
        try "Include many/*.conf\n".write(to: sshDir.appendingPathComponent("config"), atomically: false, encoding: .utf8)
        let capped = SSHConfig.loadHosts(home: home)
        XCTAssertEqual(capped.count, 255)

        // Overlong (> PATH_MAX) include pattern must be ignored safely.
        let overlong = String(repeating: "a/", count: Int(PATH_MAX))
        try "Include \(overlong)*.conf\nHost still-ok\n".write(
            to: sshDir.appendingPathComponent("config"), atomically: false, encoding: .utf8)
        XCTAssertEqual(SSHConfig.loadHosts(home: home), ["still-ok"])
    }

    // MARK: 3. PIDRegistry parseProcArgs2, isLabTunnelSSHArguments & SSD write skipping

    func testFuzzPIDRegistryProcArgsAndSSDWriteSkipping() throws {
        // Boundary and adversarial buffers.
        for len in 0...4 {
            XCTAssertNil(PIDRegistry.parseProcArgs2([UInt8](repeating: 0, count: len)))
        }

        func makeProcArgs(argc: Int32, body: [UInt8]) -> [UInt8] {
            var a = argc
            var buf = withUnsafeBytes(of: &a) { Array($0) }
            buf.append(contentsOf: body)
            return buf
        }

        XCTAssertNil(PIDRegistry.parseProcArgs2(makeProcArgs(argc: -1, body: [0x61, 0])))
        XCTAssertNil(PIDRegistry.parseProcArgs2(makeProcArgs(argc: Int32.min, body: [0x61, 0])))

        // Huge argc with tiny buffer must not OOM or hang.
        let hugeArgcBuf = makeProcArgs(argc: Int32.max, body: Array("/usr/bin/ssh\0\0\0-N\0".utf8))
        let parsedHuge = PIDRegistry.parseProcArgs2(hugeArgcBuf)
        XCTAssertEqual(parsedHuge, ["-N"])

        // Well-formed KERN_PROCARGS2 layout.
        let validBody = Array("/usr/bin/ssh\0\0\0/usr/bin/ssh\0-N\0-o\0ControlPath=none\0-L\0127.0.0.1:8080:127.0.0.1:80\0--\0box\0".utf8)
        let validArgs = PIDRegistry.parseProcArgs2(makeProcArgs(argc: 8, body: validBody))
        XCTAssertEqual(validArgs?.count, 8)
        XCTAssertTrue(validArgs.map(PIDRegistry.isLabTunnelSSHArguments) == true)

        // Seeded fuzzing of parseProcArgs2.
        var rng = SplitMix64(seed: 0x5049445265676973)
        let edgeArgcs: [Int32] = [0, 1, 2, 16, -1, Int32.min, Int32.max, 100_000_000]
        for _ in 0..<500 {
            let bodyLen = rng.nextInt(192)
            let buf: [UInt8]
            if rng.nextBool() {
                buf = makeProcArgs(argc: rng.pick(edgeArgcs), body: rng.bytes(count: bodyLen))
            } else {
                buf = rng.bytes(count: bodyLen)
            }
            if let args = PIDRegistry.parseProcArgs2(buf) {
                XCTAssertLessThanOrEqual(args.count, buf.count)
                _ = PIDRegistry.isLabTunnelSSHArguments(args)
            }
        }

        // Seeded fuzzing of isLabTunnelSSHArguments.
        let argPool = [
            "-N", "-o", "ControlPath=none", "-L", "127.0.0.1:8080:127.0.0.1:80",
            "-L127.0.0.1:8080:127.0.0.1:80", "-L0.0.0.0:8080:127.0.0.1:80", "127.0.0.1:",
            "--", "", "ssh", "-N ", "ControlPath=none ", "🚀",
        ]
        for _ in 0..<300 {
            let count = rng.nextInt(10)
            let args = (0..<count).map { _ in rng.pick(argPool) }
            let got = PIDRegistry.isLabTunnelSSHArguments(args)
            let hasN = args.contains("-N")
            let hasCP = args.contains("ControlPath=none")
            let hasL = args.indices.contains { i in
                (args[i] == "-L" && i + 1 < args.count && args[i + 1].hasPrefix("127.0.0.1:"))
                    || args[i].hasPrefix("-L127.0.0.1:")
            }
            XCTAssertEqual(got, hasN && hasCP && hasL)
        }

        // SSD write-skipping invariants for PIDRegistry.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lt-fuzz-pid-\(UUID())")
        let url = dir.appendingPathComponent("ssh-pids.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        let reg = PIDRegistry(url: url)

        // 1. Missing file: neither clear() nor reapOrphans() creates it.
        reg.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        reg.reapOrphans()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        // 2. Non-empty -> clear() writes [], then subsequent clear()/reapOrphans() skip atomic rewrite (inode unchanged).
        reg.add(999_999)
        reg.clear()
        XCTAssertEqual(try JSONDecoder().decode([Int32].self, from: Data(contentsOf: url)), [])

        func inode(of path: String) -> UInt64 {
            var st = stat()
            XCTAssertEqual(stat(path, &st), 0)
            return st.st_ino
        }

        let inoBefore = inode(of: url.path)
        reg.clear()
        XCTAssertEqual(inode(of: url.path), inoBefore, "clear() must skip rewriting already-empty [] file")
        reg.reapOrphans()
        XCTAssertEqual(inode(of: url.path), inoBefore, "reapOrphans() must skip rewriting already-empty [] file")

        // 3. Corrupt JSON must still be healed to [] by both reapOrphans() and clear().
        try Data("{corrupt".utf8).write(to: url)
        reg.reapOrphans()
        XCTAssertEqual(try JSONDecoder().decode([Int32].self, from: Data(contentsOf: url)), [])

        try Data("not-an-array".utf8).write(to: url)
        reg.clear()
        XCTAssertEqual(try JSONDecoder().decode([Int32].self, from: Data(contentsOf: url)), [])
    }

    // MARK: 4. OutputTail & extractError

    func testFuzzOutputTailAndExtractError() {
        // Overflow regression: limit == Int.max must not trap on limit * 2.
        let maxTail = OutputTail(limit: Int.max)
        maxTail.append(Data("hello\r\nworld\n".utf8))
        maxTail.close()
        XCTAssertEqual(maxTail.text(waitingUpTo: .milliseconds(50)), "hello\r\nworld\n")

        // limit == 0 and negative limit must emit lines and keep empty tail.
        let zeroLines = Locked([String]())
        let zeroTail = OutputTail(limit: 0) { line in zeroLines.withValue { $0.append(line) } }
        zeroTail.append(Data("a\r\nb\npartial".utf8))
        zeroTail.close()
        XCTAssertEqual(zeroLines.withValue { $0 }, ["a", "b"])
        XCTAssertEqual(zeroTail.text(waitingUpTo: .milliseconds(50)), "")

        let negTail = OutputTail(limit: -50)
        negTail.append(Data("ignored".utf8))
        negTail.close()
        XCTAssertEqual(negTail.text(waitingUpTo: .milliseconds(50)), "")

        // deinit safety: dropping without close() or text() must not crash or leak handler.
        do {
            let ephemeral = OutputTail(limit: 64)
            ephemeral.append(Data("transient\n".utf8))
        }

        // Seeded binary/invalid UTF-8, split \r\n, huge lines across varying limits.
        var rng = SplitMix64(seed: 0x4F75747075745461)
        let limits = [0, 1, 7, 32, 256, Int.max]
        for _ in 0..<250 {
            let limit = rng.pick(limits)
            let count = Locked(0)
            let tail = OutputTail(limit: limit) { _ in count.withValue { $0 += 1 } }
            let chunks = 1 + rng.nextInt(5)
            for _ in 0..<chunks {
                var raw = rng.bytes(count: rng.nextInt(96))
                if rng.nextBool(), !raw.isEmpty {
                    raw[rng.nextInt(raw.count)] = 0x0D
                    raw.append(0x0A)
                }
                tail.append(Data(raw))
            }
            tail.close()
            let result = tail.text(waitingUpTo: .milliseconds(10))
            if limit == 0 { XCTAssertEqual(result, "") }
        }

        // Huge single line without newlines must stay bounded by limit.
        let hugeLineTail = OutputTail(limit: 128) { _ in }
        hugeLineTail.append(Data(repeating: UInt8(ascii: "A"), count: 65_536))
        hugeLineTail.close()
        XCTAssertEqual(hugeLineTail.text(waitingUpTo: .milliseconds(10)).count, 128)

        // Seeded extractError fuzzing.
        let errParts = [
            "@@@@@@", "@ WARNING @", "", "   ", "\r\n", "\n",
            "Could not request local forwarding.", "Connection closed.",
            "bind: Address already in use", "Permission denied (publickey).",
            "Host key verification failed.", "Could not resolve hostname x",
            "Connection refused", "Connection timed out", "🚀 error",
        ]
        for _ in 0..<300 {
            let text = rng.string(maxLength: 10, alphabet: errParts)
            if let extracted = OutputTail.extractError(from: text) {
                XCTAssertFalse(extracted.isEmpty)
                XCTAssertFalse(extracted.allSatisfy { $0 == "@" })
            }
        }
    }

    // MARK: 5. Parsing.parse

    func testFuzzParsingArgv() {
        var rng = SplitMix64(seed: 0x50617273696E6731)
        let commands = [
            "list", "status", "add", "update", "remove", "connect", "disconnect", "recheck",
            "open", "hosts", "doctor", "version", "--version", "-v", "setup", "help", "-h", "--help",
            "--", "", "unknown", "🚀",
        ]
        let argsPool = [
            "--name", "--host", "--remote-host", "--remote-port", "--local-port", "--scheme", "--group",
            "--timeout", "--json", "--all", "--no-wait", "--no-connect", "--connect",
            "--connect-on-launch", "--no-connect-on-launch", "--free-port", "--no-free-port",
            "--", "-h", "--help", "--=", "--bogus=1", "--json=true", "--timeout=nan", "--timeout=inf",
            "--timeout=-1", "--timeout=86400", "--timeout=86401", "--remote-port=80", "--remote-port=0",
            "--remote-port=65536", "--remote-port=999999999999999999999999", "--scheme=HTTP", "--scheme=ftp",
            "web", "Straße", "🚀", "80", "0", "-1", "nan", "inf", "-inf", "1e300", "1e-300", "5.5", "", "-x", "a\0b",
        ]

        for _ in 0..<600 {
            let len = rng.nextInt(12)
            var argv: [String] = []
            if len > 0 {
                argv.append(rng.pick(commands))
                for _ in 1..<len { argv.append(rng.pick(argsPool)) }
            }
            do {
                let inv = try Parsing.parse(argv)
                switch inv {
                case .open(_, _, let opts):
                    XCTAssertTrue(opts.timeout.isFinite && opts.timeout > 0 && opts.timeout <= 86_400)
                case .request(let req, let opts):
                    XCTAssertTrue(opts.timeout.isFinite && opts.timeout > 0 && opts.timeout <= 86_400)
                    let modes = (!req.targets.isEmpty ? 1 : 0) + (req.group != nil ? 1 : 0) + (req.all ? 1 : 0)
                    XCTAssertLessThanOrEqual(modes, 1)
                    if let rp = req.fields.remotePort { XCTAssertTrue((1...65535).contains(rp)) }
                    if let lp = req.fields.localPort { XCTAssertTrue((1...65535).contains(lp)) }
                    if let s = req.fields.scheme { XCTAssertTrue(["http", "https", "tcp"].contains(s)) }
                case .help, .setup, .version, .doctor:
                    break
                }
            } catch is UsageError {
                // Expected on invalid argv.
            } catch {
                XCTFail("Unexpected non-UsageError from Parsing.parse: \(error)")
            }
        }
    }

    // MARK: 6. Rendering & ByteFormat

    func testFuzzRenderingAndByteFormat() throws {
        // Extreme ByteFormat checks.
        for v in [Int.min, -10_000, -5, -1, 0, 1, 1023, 1024, Int.max] {
            let formatted = ByteFormat.bytes(v)
            XCTAssertFalse(formatted.hasPrefix("-"), "ByteFormat.bytes(\(v)) returned negative: \(formatted)")
        }
        XCTAssertEqual(ByteFormat.bytes(-5), "0 B")
        XCTAssertEqual(ByteFormat.bytes(Int.min), "0 B")

        let extremeRates: [Double] = [
            .nan, .signalingNaN, .infinity, -.infinity, -1e300, -1.0, -0.0, 0.0, 0.4, 0.99,
            1.0, 120.9, Double(Int.max), 1e300, .greatestFiniteMagnitude,
        ]
        for r in extremeRates {
            let clamped = ByteFormat.clampedRate(r)
            XCTAssertGreaterThanOrEqual(clamped, 0)
        }
        XCTAssertEqual(ByteFormat.clampedRate(.nan), 0)
        XCTAssertEqual(ByteFormat.clampedRate(.infinity), 0)
        XCTAssertEqual(ByteFormat.clampedRate(-.infinity), 0)
        XCTAssertEqual(ByteFormat.clampedRate(-1e300), 0)
        XCTAssertEqual(ByteFormat.clampedRate(1e300), Int(Double(Int.max / 2)))

        // Multi-UTF16-unit emoji names must not truncate in Rendering.table.
        let emojiStatus = TunnelStatus(
            id: "1", name: "🚀🔥🎉", host: "box", remotePort: 80, localPort: 8080,
            scheme: "http", group: "👨‍👩‍👧‍👦", connectOnLaunch: false, useFreePortIfBusy: false,
            state: "connected", activeLocalPort: 8080, url: "http://127.0.0.1:8080",
            remote: "listening",
            traffic: TrafficStatus(up: -5, down: Int.min, upRate: .nan, downRate: .infinity),
            remoteHost: nil, uptimeSeconds: Int.min
        )
        let table = Rendering.table([emojiStatus])
        XCTAssertTrue(table.contains("🚀🔥🎉"), "Emoji tunnel name must not be truncated: \(table)")
        XCTAssertTrue(table.contains("👨‍👩‍👧‍👦"), "ZWJ emoji group must not be truncated: \(table)")

        let detail = Rendering.detail(emojiStatus)
        XCTAssertTrue(detail.contains("up 0 B, down 0 B"))
        XCTAssertTrue(detail.contains("uptime:    0s"))

        let jsonText = Rendering.json(.success([emojiStatus]))
        let decoded = try JSONDecoder().decode(ControlResponse.self, from: Data(jsonText.utf8))
        XCTAssertTrue(decoded.ok)
        XCTAssertEqual(decoded.tunnels.first?.traffic.upRate, 0)
        XCTAssertEqual(decoded.tunnels.first?.traffic.downRate, 0)

        // Seeded fuzzing of Rendering functions.
        var rng = SplitMix64(seed: 0x52656E646572696E)
        let names = ["web", "🚀", "🚀🔥🎉", "👨‍👩‍👧‍👦", "🇩🇪", "Straße", "a", "very-long-tunnel-name-12345"]
        let states = ["idle", "connecting", "connected", "reconnecting", "failed"]
        let remotes = ["unknown", "listening", "notListening"]
        let counts = [Int.min, -100, -1, 0, 1, 512, 1024, 1_000_000, Int.max]

        for _ in 0..<250 {
            let n = 1 + rng.nextInt(5)
            let tunnels: [TunnelStatus] = (0..<n).map { idx in
                TunnelStatus(
                    id: "\(idx)", name: rng.pick(names), host: rng.pick(names),
                    remotePort: 80, localPort: 8080, scheme: rng.pick(["http", "https", "tcp"]),
                    group: rng.nextBool() ? "" : rng.pick(names),
                    connectOnLaunch: rng.nextBool(), useFreePortIfBusy: rng.nextBool(),
                    state: rng.pick(states), error: rng.nextBool() ? "boom" : nil,
                    activeLocalPort: rng.nextBool() ? 8080 : nil,
                    url: rng.nextBool() ? "http://127.0.0.1:8080" : nil,
                    remote: rng.pick(remotes),
                    traffic: TrafficStatus(
                        up: rng.pick(counts), down: rng.pick(counts),
                        upRate: rng.pick(extremeRates), downRate: rng.pick(extremeRates)
                    ),
                    remoteHost: rng.nextBool() ? "10.0.0.5" : nil,
                    uptimeSeconds: rng.nextBool() ? rng.pick(counts) : nil
                )
            }
            let renderedTable = Rendering.table(tunnels)
            for t in tunnels { XCTAssertTrue(renderedTable.contains(t.name)) }
            for t in tunnels {
                _ = Rendering.detail(t)
                _ = Rendering.summary(verb: "added", t)
                _ = Rendering.connectResult(t)
            }
            let upStr = Rendering.uptime(rng.pick(counts))
            XCTAssertFalse(upStr.hasPrefix("-"))
            let encoded = Rendering.json(.success(tunnels))
            XCTAssertFalse(encoded.isEmpty)
        }
    }

    // MARK: 7. UnixSocket hardening

    func testFuzzUnixSocket() throws {
        // withUnixAddress boundary checks: empty, embedded NUL, exact 103 vs 104 UTF-8 bytes.
        XCTAssertThrowsError(try UnixSocket.withUnixAddress(path: "") { _, _ in 0 })
        XCTAssertThrowsError(try UnixSocket.withUnixAddress(path: "\0") { _, _ in 0 })
        XCTAssertThrowsError(try UnixSocket.withUnixAddress(path: "/tmp/a\0b") { _, _ in 0 })

        let maxPathLen = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1
        let exactOK = "/" + String(repeating: "a", count: maxPathLen - 1)
        let oneTooLong = "/" + String(repeating: "a", count: maxPathLen)
        XCTAssertEqual(try UnixSocket.withUnixAddress(path: exactOK) { _, len in len },
                       socklen_t(MemoryLayout<sockaddr_un>.size))
        XCTAssertThrowsError(try UnixSocket.withUnixAddress(path: oneTooLong) { _, _ in 0 })

        // listen() with embedded NUL must reject BEFORE unlinking the prefix path.
        let sentinel = FileManager.default.temporaryDirectory.appendingPathComponent("lt-nul-\(UUID())")
        try Data("keep".utf8).write(to: sentinel)
        defer { try? FileManager.default.removeItem(at: sentinel) }
        XCTAssertThrowsError(try UnixSocket.listen(path: sentinel.path + "\0evil"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))

        // listen() and connect() set FD_CLOEXEC.
        let sockURL = shortSocketURL("lt-cloexec")
        let listenFD = try UnixSocket.listen(path: sockURL.path)
        defer { close(listenFD); unlink(sockURL.path) }
        XCTAssertNotEqual(fcntl(listenFD, F_GETFD) & FD_CLOEXEC, 0)
        let connFD = try UnixSocket.connect(path: sockURL.path, timeoutSeconds: 1)
        defer { close(connFD) }
        XCTAssertNotEqual(fcntl(connFD, F_GETFD) & FD_CLOEXEC, 0)

        // AgentSetup.status must not hang on a FIFO at SKILL.md and must not treat nil == nil as up-to-date.
        let agentHome = FileManager.default.temporaryDirectory.appendingPathComponent("lt-agent-fifo-\(UUID())")
        let skillDir = agentHome.appendingPathComponent(".agents/skills/labtunnel")
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: agentHome) }
        XCTAssertEqual(mkfifo(skillDir.appendingPathComponent("SKILL.md").path, 0o600), 0)
        let fifoStatus = AgentSetup.status(appBundle: agentHome.appendingPathComponent("Missing.app"), home: agentHome)
        XCTAssertFalse(fifoStatus.skillInstalled)
        XCTAssertFalse(fifoStatus.skillUpToDate)

        // configure() clamps negative timeouts to 0.
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]); close(pair[1]) }
        for badTimeout in [Int.min, -100, -1, 0] {
            UnixSocket.configure(pair[0], timeoutSeconds: badTimeout)
            var tv = timeval()
            var len = socklen_t(MemoryLayout<timeval>.size)
            XCTAssertEqual(getsockopt(pair[0], SOL_SOCKET, SO_RCVTIMEO, &tv, &len), 0)
            XCTAssertGreaterThanOrEqual(tv.tv_sec, 0)
        }

        // readLine edge cases: maxBytes 0, negative, 1.
        XCTAssertNil(UnixSocket.readLine(pair[0], maxBytes: 0))
        XCTAssertNil(UnixSocket.readLine(pair[0], maxBytes: -5))
        XCTAssertNil(UnixSocket.readLine(pair[0], maxBytes: Int.min))

        func roundTripReadLine(_ raw: [UInt8], maxBytes: Int) -> Data? {
            var fds: [Int32] = [-1, -1]
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
            defer { close(fds[0]) }
            UnixSocket.configure(fds[0], timeoutSeconds: 1)
            raw.withUnsafeBytes { buf in
                if let base = buf.baseAddress, buf.count > 0 { _ = Darwin.write(fds[1], base, buf.count) }
            }
            close(fds[1])
            return UnixSocket.readLine(fds[0], maxBytes: maxBytes)
        }

        XCTAssertEqual(roundTripReadLine([0x0A], maxBytes: 1), Data())
        XCTAssertEqual(roundTripReadLine([0x61, 0x0A], maxBytes: 1), Data([0x61]))
        XCTAssertNil(roundTripReadLine([0x61, 0x62, 0x0A], maxBytes: 1))
        XCTAssertEqual(roundTripReadLine([0x61], maxBytes: 1), Data([0x61]))
        XCTAssertNil(roundTripReadLine([0x61, 0x62], maxBytes: 1))

        // Seeded binary payload fuzzing on readLine.
        var rng = SplitMix64(seed: 0x556E6978536F636B)
        for _ in 0..<80 {
            let payloadLen = rng.nextInt(512)
            let payload = rng.bytes(count: payloadLen).map { $0 == 0x0A ? UInt8(0x0B) : $0 }
            let limit = rng.pick([0, 1, max(1, payloadLen - 1), max(1, payloadLen), payloadLen + 1, 1024])
            let withNL = rng.nextBool()
            var wire = payload
            if withNL { wire.append(0x0A) }
            let got = roundTripReadLine(wire, maxBytes: limit)
            if limit <= 0 || payload.count > limit || (payload.isEmpty && !withNL) {
                XCTAssertNil(got)
            } else {
                XCTAssertEqual(got, Data(payload))
            }
            // Also ensure withUnixAddress never crashes on arbitrary strings.
            let randomPath = rng.string(maxLength: 20, alphabet: ["/tmp/", "a", "\0", "🚀", String(repeating: "x", count: 30)])
            let expectedValid = !randomPath.isEmpty && !randomPath.utf8.contains(0) && randomPath.utf8.count <= maxPathLen
            if expectedValid {
                XCTAssertNoThrow(try UnixSocket.withUnixAddress(path: randomPath) { _, _ in () })
            } else {
                XCTAssertThrowsError(try UnixSocket.withUnixAddress(path: randomPath) { _, _ in () })
            }
        }
    }

    // MARK: 8. ControlRequest JSON decoding & ControlHandler

    @MainActor
    func testFuzzControlRequestDecodeAndHandler() throws {
        var rng = SplitMix64(seed: 0x436F6E74726F6C48)
        let decoder = JSONDecoder()

        // Seeded ControlRequest JSON fuzzing.
        let reqChunks = [
            "{", "}", "[", "]", ":", ",", "\"command\"", "\"targets\"", "\"group\"", "\"all\"",
            "\"fields\"", "\"connect\"", "\"timeout\"", "\"add\"", "\"wait\"", "\"list\"",
            "null", "true", "false", "1e300", "-1e300", "0", "-5", "\"🚀\"", "\"\\u0000\"",
        ]
        for _ in 0..<300 {
            let data = rng.nextBool()
                ? Data(rng.bytes(count: rng.nextInt(128)))
                : Data(rng.string(maxLength: 24, alphabet: reqChunks).utf8)
            _ = try? decoder.decode(ControlRequest.self, from: data)
        }

        // Seeded ControlHandler fuzzing with a non-spawning ssh path.
        let store = temporaryStoreURL()
        let manager = TunnelManager(storeURL: store, sshExecutable: URL(fileURLWithPath: "/nonexistent/labtunnel-fuzz-ssh"), monitorNetwork: false)
        defer {
            manager.disconnectAll()
            try? FileManager.default.removeItem(at: store.deletingLastPathComponent())
        }
        let handler = ControlHandler(manager: manager)

        let commands = ["ping", "list", "status", "add", "update", "remove", "connect", "disconnect", "recheck", "version", "bogus", ""]
        let names = ["web", "WEB", "Straße", "straße", "STRASSE", "🚀🔥", " ", "\n", "a\0b", "dup"]
        let hosts = ["box", "-oProxyCommand=x", "user@10.0.0.1", "a b", ""]
        let remoteHosts: [String?] = [nil, "127.0.0.1", "::1", "[::1%en]0]", "[fe80::1%en0]", "-bad", "a/b", ""]
        let schemes: [String?] = [nil, "http", "HTTPS", "tcp", "ftp", ""]
        let ports: [Int?] = [nil, Int.min, -1, 0, 80, 8080, 65535, 65536, Int.max]
        let groups: [String?] = [nil, "", "AI", "ai", "Straße", "🚀"]
        let encoder = JSONEncoder()

        for _ in 0..<250 {
            let targetCount = rng.nextInt(3)
            let targets = (0..<targetCount).map { _ in
                rng.nextBool() ? rng.pick(names) : (manager.tunnels.first?.id.uuidString ?? "0000")
            }
            let fields = TunnelFields(
                name: rng.nextBool() ? rng.pick(names) : nil,
                host: rng.nextBool() ? rng.pick(hosts) : nil,
                remotePort: rng.pick(ports),
                localPort: rng.pick(ports),
                scheme: rng.pick(schemes),
                group: rng.pick(groups),
                connectOnLaunch: rng.nextBool() ? rng.nextBool() : nil,
                useFreePortIfBusy: rng.nextBool() ? rng.nextBool() : nil,
                remoteHost: rng.pick(remoteHosts)
            )
            let req = ControlRequest(
                command: rng.pick(commands),
                targets: targets,
                group: rng.pick(groups),
                all: rng.nextBool(),
                fields: fields,
                connect: false,
                timeout: rng.pick([nil, -5.0, 0.0, 1.0, .nan, .infinity, 1e300])
            )
            let resp = handler.handle(req)
            // Every ControlResponse must be valid JSON-encodable.
            XCTAssertNoThrow(try encoder.encode(resp))
            if !resp.ok {
                XCTAssertNotNil(resp.code)
                XCTAssertNotNil(resp.error)
            }
        }
    }
}
