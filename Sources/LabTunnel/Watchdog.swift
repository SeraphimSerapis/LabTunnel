import Darwin
import Foundation

/// Shared `/bin/sh` watchdog that kills tracked `ssh` PIDs on EOF if LabTunnel crashes or is force-quit.
/// Relies on `Process` not leaking the lifeline write end to other child processes.
final class Watchdog: @unchecked Sendable {
    private static let script = """
    IFS=' '
    pids=""
    while IFS= read -r line; do
      case "$line" in
        +*) p=${line#+}; case " $pids " in *" $p "*) ;; *) pids="$pids $p" ;; esac ;;
        -*) p=${line#-}; new=""; for x in $pids; do [ "$x" = "$p" ] || new="$new $x"; done; pids=$new ;;
        q) exit 0 ;;
      esac
    done
    set -- $pids
    [ $# -gt 0 ] && kill "$@" 2>/dev/null
    exit 0
    """

    private let process = Process()
    private let lifeline = Pipe()
    private let lock = NSLock()
    private var writeClosed = false
    private var stopped = false

    var isRunning: Bool { process.isRunning }

    init() throws {
        _ = fcntl(lifeline.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", Self.script, "labtunnel-watchdog"]
        process.standardInput = lifeline
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in self?.closeWriteEnd() }
        do {
            try process.run()
        } catch {
            closeWriteEnd()
            try? lifeline.fileHandleForReading.close()
            throw error
        }
        try? lifeline.fileHandleForReading.close()
    }

    convenience init(killing pids: [Int32]) throws {
        try self.init()
        pids.forEach(track)
    }

    func track(_ pid: Int32) { if pid > 0 { writeCommand("+\(pid)\n") } }
    func untrack(_ pid: Int32) { if pid > 0 { writeCommand("-\(pid)\n") } }

    func stop() {
        let shouldWait = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            if !writeClosed { writeAllLocked("q\n"); closeWriteEndLocked() }
            return true
        }
        guard shouldWait else { return }
        let deadline = Date().addingTimeInterval(0.5)
        while process.isRunning && Date() < deadline { usleep(2_000) }
        if process.isRunning { process.terminate() }
    }

    func waitUntilExit() { process.waitUntilExit() }
    func simulateAppExit() { closeWriteEnd() }

    private func writeCommand(_ command: String) {
        lock.withLock {
            guard !writeClosed, !stopped else { return }
            writeAllLocked(command)
        }
    }

    private func writeAllLocked(_ text: String) {
        let fd = lifeline.fileHandleForWriting.fileDescriptor
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: offset), bytes.count - offset) }
            if written > 0 { offset += written }
            else if written < 0 && errno == EINTR { continue }
            else { closeWriteEndLocked(); break }
        }
    }

    private func closeWriteEnd() { lock.withLock { closeWriteEndLocked() } }

    private func closeWriteEndLocked() {
        guard !writeClosed else { return }
        writeClosed = true
        try? lifeline.fileHandleForWriting.close()
    }
}
