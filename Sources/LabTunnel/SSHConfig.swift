import Darwin
import Foundation

/// Reads host aliases out of `~/.ssh/config` and included files.
enum SSHConfig {
    private static let maxFileBytes = 2 * 1024 * 1024
    private static let maxVisitedFiles = 256

    static func hosts(in text: String) -> [String] {
        directives(in: text, named: "host").flatMap { $0 }.filter {
            !$0.isEmpty && !$0.contains("*") && !$0.contains("?") && !$0.hasPrefix("!") && !$0.utf8.contains(0)
        }
    }

    static func includePatterns(in text: String) -> [String] {
        directives(in: text, named: "include").flatMap { $0 }.filter {
            !$0.isEmpty && !$0.utf8.contains(0)
        }
    }

    static func loadHosts(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        let sshDir = home.appendingPathComponent(".ssh")
        var found = Set<String>()
        var visited = Set<String>()

        func read(_ path: String, depth: Int) {
            guard depth < 5, visited.count < maxVisitedFiles, !path.isEmpty, !path.utf8.contains(0) else { return }
            let canonical = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            guard visited.insert(canonical).inserted,
                  let text = readRegularFile(atPath: canonical) else { return }
            found.formUnion(hosts(in: text))
            for pattern in includePatterns(in: text) {
                guard visited.count < maxVisitedFiles else { break }
                for included in expand(pattern, relativeTo: sshDir, home: home) {
                    guard visited.count < maxVisitedFiles else { break }
                    read(included, depth: depth + 1)
                }
            }
        }

        read(sshDir.appendingPathComponent("config").path, depth: 0)
        return found.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private static func readRegularFile(atPath path: String) -> String? {
        guard !path.isEmpty, !path.utf8.contains(0),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              size >= 0, size <= Int64(maxFileBytes) else { return nil }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0, st.st_size <= off_t(maxFileBytes) else { return nil }
        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            if data.count + n > maxFileBytes { return nil }
            data.append(chunk, count: n)
        }
        return String(data: data, encoding: .utf8)
    }

    private static func directives(in text: String, named name: String) -> [[String]] {
        text.split(whereSeparator: \.isNewline).compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"),
                  let split = line.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "=" }),
                  line[..<split].lowercased() == name else { return nil }
            var rest = line[line.index(after: split)...].drop(while: { $0 == " " || $0 == "\t" })
            if line[split] != "=", rest.first == "=" { rest = rest.dropFirst() }
            return tokenizeValues(rest)
        }
    }

    private static func tokenizeValues(_ slice: Substring) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        for ch in slice {
            if ch == "\"" {
                inQuotes.toggle()
            } else if (ch == " " || ch == "\t") && !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func expand(_ pattern: String, relativeTo sshDir: URL, home: URL) -> [String] {
        guard !pattern.isEmpty, !pattern.utf8.contains(0) else { return [] }
        var path = pattern
        if path == "~" { path = home.path } else if path.hasPrefix("~/") { path = home.path + path.dropFirst(1) }
        if !path.hasPrefix("/") && !path.hasPrefix("~") { path = sshDir.appendingPathComponent(path).path }
        guard !path.utf8.contains(0), path.utf8.count < Int(PATH_MAX) else { return [] }
        var result = glob_t()
        defer { globfree(&result) }
        guard glob(path, GLOB_TILDE, nil, &result) == 0, let pathv = result.gl_pathv else { return [] }
        let count = min(Int(result.gl_pathc), maxVisitedFiles)
        return (0..<count).compactMap { pathv[$0].map { String(cString: $0) } }
    }
}
