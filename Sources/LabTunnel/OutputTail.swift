import Foundation

/// Continuously drains a child process pipe to prevent 64 KB pipe stalls, keeping only the tail.
final class OutputTail: @unchecked Sendable {
    let pipe = Pipe()
    private let limit: Int
    private let trimThreshold: Int
    private let onLine: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var buffer = Data()
    private var lineBuffer = Data()
    private var isClosed = false
    private let closed = DispatchSemaphore(value: 0)

    init(limit: Int = 8192, onLine: (@Sendable (String) -> Void)? = nil) {
        let clampedLimit = max(0, limit)
        self.limit = clampedLimit
        self.trimThreshold = clampedLimit > Int.max / 2 ? Int.max : clampedLimit * 2
        self.onLine = onLine
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self else {
                handle.readabilityHandler = nil
                return
            }
            if chunk.isEmpty {
                self.close()
                return
            }
            self.append(chunk)
        }
    }

    deinit { close() }

    func append(_ chunk: Data) {
        let linesToEmit: [String] = lock.withLock {
            if limit > 0 {
                buffer.append(chunk)
                if buffer.count > trimThreshold { buffer = Data(buffer.suffix(limit)) }
            }
            guard onLine != nil else { return [] }

            lineBuffer.append(chunk)
            var lines: [String] = []
            var start = lineBuffer.startIndex
            while let nl = lineBuffer[start...].firstIndex(of: 0x0A) {
                var end = nl
                if end > start && lineBuffer[lineBuffer.index(before: end)] == 0x0D { end = lineBuffer.index(before: end) }
                lines.append(String(decoding: lineBuffer[start..<end], as: UTF8.self))
                start = lineBuffer.index(after: nl)
            }
            if start > lineBuffer.startIndex { lineBuffer.removeSubrange(lineBuffer.startIndex..<start) }
            if lineBuffer.count > limit { lineBuffer = Data(lineBuffer.suffix(limit)) }
            return lines
        }
        if let onLine { linesToEmit.forEach(onLine) }
    }

    func close() {
        let shouldSignal = lock.withLock { () -> Bool in
            let first = !isClosed
            isClosed = true
            return first
        }
        pipe.fileHandleForReading.readabilityHandler = nil
        if shouldSignal { closed.signal() }
    }

    func text(waitingUpTo timeout: DispatchTimeInterval = .seconds(2)) -> String {
        let alreadyClosed = lock.withLock { isClosed }
        if !alreadyClosed, closed.wait(timeout: .now() + timeout) == .timedOut { close() }
        let slice = lock.withLock { Data(buffer.suffix(limit)) }
        return String(decoding: slice, as: UTF8.self)
    }

    static func extractError(from stderr: String) -> String? {
        let trimSet = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\r"))
        let lines = stderr.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: trimSet) }
            .filter { !$0.isEmpty && !$0.allSatisfy { $0 == "@" } }
        guard let last = lines.last else { return nil }

        let generic: Set<String> = ["Could not request local forwarding.", "Connection closed."]
        if generic.contains(last) {
            let causes = [
                "Address already in use", "Permission denied", "Host key verification failed",
                "Could not resolve hostname", "Connection refused", "Connection timed out",
            ]
            if let specific = lines.dropLast().last(where: { line in causes.contains { line.contains($0) } }) {
                return specific
            }
        }
        return last
    }
}
