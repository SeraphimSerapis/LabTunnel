import AppKit
import LabTunnelControl
import Observation
import SwiftUI

/// Plain AppKit entry point: `MenuBarExtra` grows with its content and never shrinks back.
@main
enum LabTunnelMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var manager: TunnelManager!
    private var statusItem: NSStatusItem!
    private var popover: NSPopover?
    private var instanceLock: InstanceLock?
    private var signalSources: [DispatchSourceSignal] = []
    private var controlServer: ControlServer?
    private var resignObserver: NSObjectProtocol?
    private var resignCloseTask: Task<Void, Never>?
    private var outsideClickMonitor: Any?
    private var escapeMonitor: Any?
    private var isEditing = false
    private var lastConnectedCount: Int?
    private var lastNeedsAttention: Bool?

    private let idleIcon = AppDelegate.templateIcon("point.3.connected.trianglepath.dotted")
    private let connectedIcon = AppDelegate.templateIcon("point.3.filled.connected.trianglepath.dotted")

    private static func templateIcon(_ symbol: String) -> NSImage? {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "LabTunnel")
        image?.isTemplate = true
        return image
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        instanceLock = InstanceLock.acquire(at: ControlPaths.defaultLockURL)
        if instanceLock == nil || ControlClient().isRunning() {
            instanceLock?.release()
            instanceLock = nil
            NSLog("LabTunnel: another instance is already running; exiting.")
            NSApp.terminate(nil)
            return
        }

        manager = TunnelManager()
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.resignCloseTask?.cancel()
                self.resignCloseTask = nil
                guard self.popover?.isShown == true else { return }
                self.resignCloseTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(400))
                    guard !Task.isCancelled, let self,
                          self.popover?.isShown == true, !NSApp.isActive else { return }
                    self.popover?.performClose(nil)
                }
            }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover)
            button.imagePosition = .imageLeading
        }
        trackStatusIcon()

        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }

        manager.connectOnLaunchTunnels()
        let server = ControlServer(manager: manager)
        do {
            try server.start()
            controlServer = server
        } catch {
            NSLog("LabTunnel: control socket unavailable: \(error)")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        resignCloseTask?.cancel()
        resignCloseTask = nil
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
        removeEventMonitors()
        controlServer?.stop()
        manager?.disconnectAll()
        instanceLock?.release()
        instanceLock = nil
    }

    @objc private func togglePopover() {
        if let popover, popover.isShown { popover.performClose(nil) } else { showPopover() }
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }
        resignCloseTask?.cancel()
        resignCloseTask = nil
        let popover = self.popover ?? {
            let p = NSPopover()
            let hosting = NSHostingController(rootView: MenuContent(
                manager: manager, onEditingChange: { [weak self] in self?.isEditing = $0 }
            ))
            hosting.sizingOptions = [.preferredContentSize]
            p.contentViewController = hosting
            p.behavior = .applicationDefined  // `.transient` races with `NSApp.activate`
            p.delegate = self
            self.popover = p
            return p
        }()
        manager.setPopoverVisible(true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        removeEventMonitors()

        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in Task { @MainActor in self?.popover?.performClose(nil) } }

        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, let self, !self.isEditing else { return event }
            self.popover?.performClose(nil)
            return nil
        }

        DispatchQueue.main.async { [weak popover] in
            NSApp.activate(ignoringOtherApps: true)
            popover?.contentViewController?.view.window?.makeKey()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        if let closing = notification.object as? NSPopover, closing !== popover { return }
        resignCloseTask?.cancel()
        resignCloseTask = nil
        removeEventMonitors()
        isEditing = false
        // Let ARC release the popover after AppKit returns from its delegate callback.
        popover = nil
        manager.setPopoverVisible(false)
    }

    private func removeEventMonitors() {
        [outsideClickMonitor, escapeMonitor].compactMap { $0 }.forEach(NSEvent.removeMonitor)
        outsideClickMonitor = nil
        escapeMonitor = nil
    }

    private func trackStatusIcon() {
        let (count, attention) = withObservationTracking {
            let count = manager.connectedCount
            let attention = manager.tunnels.contains { tunnel in
                let st = manager.state(of: tunnel)
                if case .failed = st { return true }
                return st == .connected && manager.remoteStatus(of: tunnel) == .notListening
            }
            return (count, attention)
        } onChange: { [weak self] in Task { @MainActor in self?.trackStatusIcon() } }
        guard count != lastConnectedCount || attention != lastNeedsAttention else { return }
        lastConnectedCount = count
        lastNeedsAttention = attention

        guard let button = statusItem.button else { return }
        button.image = count > 0 ? connectedIcon : idleIcon
        button.title = count > 0 ? " \(count)" : ""
        button.toolTip = attention ? "LabTunnel: attention needed" : "LabTunnel"
    }
}
