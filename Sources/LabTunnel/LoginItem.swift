import ServiceManagement

enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    static var requiresApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }

    static func guidance(for error: Error?) -> String {
        switch SMAppService.mainApp.status {
        case .requiresApproval:
            return "LabTunnel is registered, but macOS requires approval in System Settings -> General -> Login Items."
        case .notFound:
            return "Move LabTunnel.app to /Applications before enabling Launch at Login, then approve it in System Settings -> General -> Login Items if prompted."
        default:
            let detail = error.map { " (\($0.localizedDescription))" } ?? ""
            return "Could not update Launch at Login\(detail). Make sure LabTunnel.app is in /Applications and allowed under System Settings -> General -> Login Items."
        }
    }
}
