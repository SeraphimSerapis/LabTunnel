import Darwin
import Foundation
import LabTunnelControl

struct Traffic: Equatable {
    var up = 0, down = 0
    var upRate = 0.0, downRate = 0.0
}

struct TrafficSample: Equatable, Sendable {
    var up: Int
    var down: Int
    /// Monotonic timestamp of the last frame seen for this PID before a suppressed idle gap.
    var previousTime: TimeInterval? = nil
}

struct TrafficCounter {
    private var carried = (up: 0, down: 0)
    private var session = (up: 0, down: 0)
    private var lastTime: TimeInterval?
    private(set) var current = Traffic()

    mutating func sample(up: Int, down: Int, at seconds: TimeInterval, previousTime: TimeInterval? = nil) {
        let safeUp = max(0, up)
        let safeDown = max(0, down)
        var rates = (up: 0.0, down: 0.0)
        if let last = lastTime, seconds.isFinite, last.isFinite {
            let prev = if let previousTime, previousTime.isFinite { max(last, previousTime) } else { last }
            if seconds > prev {
                let dt = seconds - prev
                if dt.isFinite, dt > 0 {
                    let upRate = safeUp > session.up ? Double(safeUp - session.up) / dt : 0.0
                    let downRate = safeDown > session.down ? Double(safeDown - session.down) / dt : 0.0
                    rates = (upRate.isFinite ? max(0, upRate) : 0, downRate.isFinite ? max(0, downRate) : 0)
                }
            }
        }
        session = (safeUp, safeDown)
        lastTime = seconds.isFinite ? seconds : nil
        current = Traffic(
            up: Self.saturatingAdd(carried.up, safeUp),
            down: Self.saturatingAdd(carried.down, safeDown),
            upRate: rates.up,
            downRate: rates.down
        )
    }

    /// Clears rates when `nettop` exits without folding the live `ssh` session into `carried`.
    mutating func pauseRates() {
        lastTime = nil
        current.upRate = 0
        current.downRate = 0
    }

    /// Folds the ended `ssh` process's counters into `carried` and zeros rates.
    mutating func endSession() {
        carried = (
            Self.saturatingAdd(carried.up, session.up),
            Self.saturatingAdd(carried.down, session.down)
        )
        session = (0, 0)
        pauseRates()
    }

    private static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        if overflow { return rhs >= 0 ? Int.max : 0 }
        return max(0, sum)
    }
}

enum TrafficFormat {
    static func bytes(_ count: Int) -> String { ByteFormat.bytes(count) }

    static func summary(_ traffic: Traffic) -> String {
        var text = "↑ \(bytes(traffic.up))  ↓ \(bytes(traffic.down))"
        let upRate = ByteFormat.clampedRate(traffic.upRate)
        let downRate = ByteFormat.clampedRate(traffic.downRate)
        if upRate >= 1 || downRate >= 1 {
            text += " · ↑ \(bytes(upRate))/s  ↓ \(bytes(downRate))/s"
        }
        return text
    }
}

/// Filters `nettop` output by tracked PIDs and suppresses repeated idle zero-delta samples.
struct TrafficStreamFilter {
    private static let headerBytes = Array(",bytes_in,bytes_out,".utf8)
    private var trackedPIDs: Set<Int32> = []
    private var lastEmitted: [Int32: (up: Int, down: Int, zeroDeltaSent: Bool, lastSeenAt: TimeInterval?)] = [:]
    private var pendingBytes: [UInt8] = []

    mutating func track(pid: Int32) {
        guard pid > 0 else { return }
        trackedPIDs.insert(pid)
        lastEmitted.removeValue(forKey: pid)
    }

    mutating func untrack(pid: Int32) {
        trackedPIDs.remove(pid)
        lastEmitted.removeValue(forKey: pid)
    }

    mutating func ingest(_ data: Data, at seconds: TimeInterval = 0) -> [[Int32: TrafficSample]] {
        let seenAt: TimeInterval? = seconds.isFinite ? seconds : nil
        pendingBytes.append(contentsOf: data)
        if pendingBytes.count > (1 << 20) {
            pendingBytes.removeAll(keepingCapacity: true)
            return []
        }
        var frames: [[Int32: TrafficSample]] = []
        var batch: [Int32: TrafficSample] = [:]
        var start = 0
        for i in 0..<pendingBytes.count where pendingBytes[i] == 0x0A {
            let end = (i > start && pendingBytes[i - 1] == 0x0D) ? i - 1 : i
            let slice = pendingBytes[start..<end]
            if slice.elementsEqual(Self.headerBytes) {
                if !batch.isEmpty {
                    frames.append(batch)
                    batch.removeAll(keepingCapacity: true)
                }
            } else if !trackedPIDs.isEmpty {
                let line = String(decoding: slice, as: UTF8.self)
                if let parsed = TrafficMonitor.parse(line), trackedPIDs.contains(parsed.pid) {
                    if let prev = lastEmitted[parsed.pid], prev.up == parsed.up, prev.down == parsed.down {
                        // Emit one zero-delta sample so rates decay to 0, then stay quiet while idle
                        // while advancing lastSeenAt so resumed bursts compute rates over the real interval.
                        if !prev.zeroDeltaSent {
                            batch[parsed.pid] = TrafficSample(up: parsed.up, down: parsed.down)
                        }
                        lastEmitted[parsed.pid] = (parsed.up, parsed.down, true, seenAt ?? prev.lastSeenAt)
                    } else {
                        let baseline = lastEmitted[parsed.pid]?.zeroDeltaSent == true ? lastEmitted[parsed.pid]?.lastSeenAt : nil
                        batch[parsed.pid] = TrafficSample(up: parsed.up, down: parsed.down, previousTime: baseline)
                        lastEmitted[parsed.pid] = (parsed.up, parsed.down, false, seenAt)
                    }
                }
            }
            start = i + 1
        }
        if start > 0 { pendingBytes.removeFirst(start) }
        if !batch.isEmpty { frames.append(batch) }
        return frames
    }
}

/// Watches tracked `ssh` processes with one shared `nettop` instance over a PTY (for line buffering).
final class TrafficMonitor: @unchecked Sendable {
    private let process = Process()
    private let reader: FileHandle
    private let lock = NSLock()
    private var filter = TrafficStreamFilter()
    private var stopped = false
    private var notifiedExit = false

    init?(sampleIntervalSeconds: Int = 1,
          processName: String? = nil,
          onSamples: @escaping @Sendable ([Int32: TrafficSample], TimeInterval) -> Void,
          onUnexpectedExit: (@Sendable () -> Void)? = nil) {
        var master: Int32 = -1, slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else { return nil }
        reader = FileHandle(fileDescriptor: master, closeOnDealloc: true)

        let interval = max(1, sampleIntervalSeconds)
        var arguments = ["-n", "-m", "tcp", "-t", "loopback"]
        if let processName, !processName.isEmpty { arguments += ["-p", processName] }
        arguments += ["-P", "-L", "0", "-s", String(interval), "-J", "bytes_in,bytes_out"]

        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        process.arguments = arguments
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

    deinit { stop() }

    var processIdentifier: Int32 { process.processIdentifier }
    func track(pid: Int32) { lock.withLock { filter.track(pid: pid) } }
    func untrack(pid: Int32) { lock.withLock { filter.untrack(pid: pid) } }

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

    private func processChunk(_ data: Data, onSamples: @Sendable ([Int32: TrafficSample], TimeInterval) -> Void) {
        let now = ProcessInfo.processInfo.systemUptime
        let frames: [[Int32: TrafficSample]] = lock.withLock {
            guard !stopped else { return [] }
            return filter.ingest(data, at: now)
        }
        for batch in frames { onSamples(batch, now) }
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
