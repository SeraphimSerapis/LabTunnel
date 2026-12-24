import Foundation

public enum AgentSetup {
    public struct Installed: Equatable { public let cliLink, skillFile: URL }

    public struct Status: Equatable {
        public let cliInstalled, cliMatchesBundle, skillInstalled, skillUpToDate: Bool
        public let cliLink, skillFile: URL
        public var isComplete: Bool { cliInstalled && cliMatchesBundle && skillInstalled && skillUpToDate }
    }

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
        init(_ description: String) { self.description = description }
    }

    public static func helperURL(in appBundle: URL) -> URL { appBundle.appendingPathComponent("Contents/Helpers/labtunnel") }
    public static func skillSourceURL(in appBundle: URL) -> URL { appBundle.appendingPathComponent("Contents/Resources/skill/SKILL.md") }

    public static func status(appBundle: URL?, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Status {
        let fm = FileManager.default
        let cliLink = home.appendingPathComponent(".local/bin/labtunnel")
        let skillFile = home.appendingPathComponent(".agents/skills/labtunnel/SKILL.md")
        let linkType = try? fm.attributesOfItem(atPath: cliLink.path)[.type] as? FileAttributeType
        let resolvedCLI = cliLink.resolvingSymlinksInPath()
        let targetType = try? fm.attributesOfItem(atPath: resolvedCLI.path)[.type] as? FileAttributeType
        let cliInstalled = linkType == .typeSymbolicLink
            && targetType == .typeRegular
            && fm.isExecutableFile(atPath: resolvedCLI.path)
        let cliMatches = appBundle.map {
            cliInstalled && resolvedCLI.path == helperURL(in: $0).resolvingSymlinksInPath().path
        } ?? cliInstalled

        let resolvedSkill = skillFile.resolvingSymlinksInPath()
        let skillType = try? fm.attributesOfItem(atPath: resolvedSkill.path)[.type] as? FileAttributeType
        let skillInstalled = skillType == .typeRegular
        let skillUpToDate = appBundle.map { bundle in
            guard skillInstalled,
                  let installedData = try? Data(contentsOf: skillFile),
                  let sourceData = try? Data(contentsOf: skillSourceURL(in: bundle)) else { return false }
            return installedData == sourceData
        } ?? skillInstalled

        return Status(
            cliInstalled: cliInstalled, cliMatchesBundle: cliMatches,
            skillInstalled: skillInstalled, skillUpToDate: skillUpToDate,
            cliLink: cliLink, skillFile: skillFile
        )
    }

    public static func install(appBundle: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> Installed {
        let fm = FileManager.default
        let helper = helperURL(in: appBundle)
        let skillSource = skillSourceURL(in: appBundle)
        guard fm.isExecutableFile(atPath: helper.path) else {
            throw Failure("The CLI helper is missing from the app bundle (\(helper.path)). Rebuild and reinstall LabTunnel.")
        }
        guard fm.fileExists(atPath: skillSource.path) else {
            throw Failure("The skill file is missing from the app bundle (\(skillSource.path)). Rebuild and reinstall LabTunnel.")
        }

        let binDir = home.appendingPathComponent(".local/bin")
        let link = binDir.appendingPathComponent("labtunnel")
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        if let type = try? fm.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType {
            guard type == .typeSymbolicLink else {
                throw Failure("\(link.path) already exists and is not a symlink. Move it away and try again.")
            }
            try fm.removeItem(at: link)
        }
        try fm.createSymbolicLink(at: link, withDestinationURL: helper)

        let skillDir = home.appendingPathComponent(".agents/skills/labtunnel")
        let skillFile = skillDir.appendingPathComponent("SKILL.md")
        try fm.createDirectory(at: skillDir, withIntermediateDirectories: true)
        // Use lstat so a broken symlink at skillFile is removed before copying.
        if (try? fm.attributesOfItem(atPath: skillFile.path)) != nil { try fm.removeItem(at: skillFile) }
        try fm.copyItem(at: skillSource, to: skillFile)
        return Installed(cliLink: link, skillFile: skillFile)
    }
}
