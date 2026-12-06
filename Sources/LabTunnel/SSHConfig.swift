import Darwin
import Foundation

/// Reads host aliases out of `~/.ssh/config` and included files.
enum SSHConfig {
    static func hosts(in text: String) -> [String] {
        directives(in: text, named: "host").flatMap { $0 }.filter {
            !$0.contains("*") && !$0.contains("?") && !$0.hasPrefix("!")
        }
    }

    static func includePatterns(in text: String) -> [String] {
        directives(in: text, named: "include").flatMap { $0 }
    }

    static func loadHosts(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        let sshDir = home.appendingPathComponent(".ssh")
        var found = Set<String>()
        var visited = Set<String>()

        func read(_ path: String, depth: Int) {
            let canonical = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            guard depth < 5, visited.insert(canonical).inserted,
                  let text = try? String(contentsOfFile: canonical, encoding: .utf8) else { return }
            found.formUnion(hosts(in: text))
            for pattern in includePatterns(in: text) {
                for included in expand(pattern, relativeTo: sshDir, home: home) {
                    read(included, depth: depth + 1)
                }
            }
        }

        read(sshDir.appendingPathComponent("config").path, depth: 0)
        return found.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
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
        var path = pattern
        if path == "~" { path = home.path } else if path.hasPrefix("~/") { path = home.path + path.dropFirst(1) }
        if !path.hasPrefix("/") && !path.hasPrefix("~") { path = sshDir.appendingPathComponent(path).path }
        var result = glob_t()
        defer { globfree(&result) }
        guard glob(path, GLOB_TILDE, nil, &result) == 0 else { return [] }
        return (0..<Int(result.gl_pathc)).compactMap { result.gl_pathv[$0].map { String(cString: $0) } }
    }
}
