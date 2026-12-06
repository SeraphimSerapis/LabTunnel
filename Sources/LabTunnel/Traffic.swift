import Darwin
import Foundation
import LabTunnelControl

struct Traffic: Equatable {
    var up = 0, down = 0
    var upRate = 0.0, downRate = 0.0
}

struct TrafficCounter {
    private var carried = (up: 0, down: 0)
    private var session = (up: 0, down: 0)
    private var lastTime: TimeInterval?
    private(set) var current = Traffic()

    mutating func sample(up: Int, down: Int, at seconds: TimeInterval) {
        var rates = (up: 0.0, down: 0.0)
        if let prev = lastTime, seconds > prev {
            let dt = seconds - prev
            rates = (max(0, Double(up - session.up) / dt), max(0, Double(down - session.down) / dt))
        }
        session = (up, down)
        lastTime = seconds
        current = Traffic(up: carried.up + up, down: carried.down + down, upRate: rates.up, downRate: rates.down)
    }

    /// Clears rates when `nettop` exits without folding the live `ssh` session into `carried`.
    mutating func pauseRates() {
        lastTime = nil
        current.upRate = 0
        current.downRate = 0
    }

    /// Folds the ended `ssh` process's counters into `carried` and zeros rates.
    mutating func endSession() {
        carried = (carried.up + session.up, carried.down + session.down)
        session = (0, 0)
        pauseRates()
    }
}

enum TrafficFormat {
    static func bytes(_ count: Int) -> String { ByteFormat.bytes(count) }

    static func summary(_ traffic: Traffic) -> String {
        var text = "↑ \(bytes(traffic.up))  ↓ \(bytes(traffic.down))"
        if traffic.upRate >= 1 || traffic.downRate >= 1 {
            text += " · ↑ \(bytes(Int(traffic.upRate)))/s  ↓ \(bytes(Int(traffic.downRate)))/s"
        }
        return text
    }
}

/// Watches tracked `ssh` processes with one shared `nettop` instance over a PTY (for line buffering).
final class TrafficMonitor: @unchecked Sendable {
    private let process = Process()
    private let reader: FileHandle
    private let lock = NSLock()
    private var trackedPIDs: Set<Int32> = []
    private var pendingBytes: [UInt8] = []
    private var stopped = false
    private var notifiedExit = false

    init?(onSamples: @escaping @Sendable ([Int32: (up: Int, down: Int)]) -> Void,
          onUnexpectedExit: (@Sendable () -> Void)? = nil) {
        var master: Int32 = -1, slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else { return nil }
        reader = FileHandle(fileDescriptor: master, closeOnDealloc: true)

        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        process.arguments = ["-n", "-m", "tcp", "-t", "loopback", "-P", "-L", "0", "-s", "1", "-J", "bytes_in,bytes_out"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            let notify = self.lock.withLock { () -> Bool in
                guard !self.stopped, !self.notifiedExit else { return false }
                self.notifiedExit = true
                return true
            }
            if notify { onUnexpectedExit?() }
        }
        do {
            try process.run()
        } catch {
            close(slave)
            return nil
        }
        close(slave)  // child holds its own copy; keeping ours blocks EOF

        reader.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self.processChunk(data, onSamples: onSamples)
        }
    }

    var processIdentifier: Int32 { process.processIdentifier }
    func track(pid: Int32) { if pid > 0 { lock.withLock { _ = trackedPIDs.insert(pid) } } }
    func untrack(pid: Int32) { lock.withLock { _ = trackedPIDs.remove(pid) } }

    func stop() {
        let shouldStop = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            return true
        }
        guard shouldStop else { return }
        reader.readabilityHandler = nil
        if process.isRunning { process.terminate() }
    }

    private func processChunk(_ data: Data, onSamples: @Sendable ([Int32: (up: Int, down: Int)]) -> Void) {
        let frames: [[Int32: (up: Int, down: Int)]] = lock.withLock {
            guard !stopped else { return [] }
            pendingBytes.append(contentsOf: data)
            if pendingBytes.count > (1 << 20) {
                pendingBytes.removeAll(keepingCapacity: true)
                return []
            }
            var frames: [[Int32: (up: Int, down: Int)]] = []
            var batch: [Int32: (up: Int, down: Int)] = [:]
            var start = 0
            for i in 0..<pendingBytes.count where pendingBytes[i] == 0x0A {
                let end = (i > start && pendingBytes[i - 1] == 0x0D) ? i - 1 : i
                let line = String(decoding: pendingBytes[start..<end], as: UTF8.self)
                if line == ",bytes_in,bytes_out," {
                    if !batch.isEmpty {
                        frames.append(batch)
                        batch.removeAll(keepingCapacity: true)
                    }
                } else if !trackedPIDs.isEmpty, let parsed = Self.parse(line), trackedPIDs.contains(parsed.pid) {
                    batch[parsed.pid] = (parsed.up, parsed.down)
                }
                start = i + 1
            }
            if start > 0 { pendingBytes.removeFirst(start) }
            if !batch.isEmpty { frames.append(batch) }
            return frames
        }
        frames.forEach(onSamples)
    }

    static func parse(_ line: String) -> (pid: Int32, up: Int, down: Int)? {
        let cols = line.split(separator: ",", omittingEmptySubsequences: false)
        guard cols.count >= 3,
              let dot = cols[0].lastIndex(of: "."), dot > cols[0].startIndex,
              let pid = Int32(cols[0][cols[0].index(after: dot)...]), pid > 0,
              let up = Int(cols[1]), up >= 0,
              let down = Int(cols[2]), down >= 0 else { return nil }
        return (pid, up, down)
    }
}
