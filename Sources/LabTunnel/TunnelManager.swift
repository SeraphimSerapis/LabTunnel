import AppKit
import Darwin
import LabTunnelControl
import Network
import Observation

@MainActor
@Observable
final class TunnelManager {
    private struct Runtime {
        var process: Process?
        var stderr: OutputTail?
        var waitTask: Task<Void, Never>?
        var retryTask: Task<Void, Never>?
        var recheckToken: UInt64 = 0
        var counter = TrafficCounter()
        var retrying = false
        var attempts = 0
    }

    private(set) var tunnels: [Tunnel] = [] { didSet { notifyWaiters() } }
    private(set) var states: [UUID: TunnelState] = [:] {
        didSet {
            updateNetworkMonitor()
            notifyWaiters()
        }
    }
    private(set) var localPorts: [UUID: Int] = [:]
    private(set) var remoteStatus: [UUID: RemoteStatus] = [:] { didSet { notifyWaiters() } }
    private(set) var traffic: [UUID: Traffic] = [:]
    private(set) var connectedSince: [UUID: Date] = [:]

    @ObservationIgnored private var runtime: [UUID: Runtime] = [:]
    @ObservationIgnored private var nextRecheckToken: UInt64 = 0
    @ObservationIgnored private var watchdog: Watchdog?
    @ObservationIgnored private var trackedWatchdogPIDs: Set<Int32> = []
    @ObservationIgnored private var trafficMonitor: TrafficMonitor?
    @ObservationIgnored private var trafficMonitorID: UUID?
    @ObservationIgnored private var popoverVisible = false
    @ObservationIgnored private var pidToTunnel: [Int32: UUID] = [:]
    @ObservationIgnored private var monitorRestartTask: Task<Void, Never>?
    @ObservationIgnored private var waiters: [UUID: (CheckedContinuation<Void, Never>, Task<Void, Never>)] = [:]
    @ObservationIgnored private let storeURL: URL
    @ObservationIgnored private let sshExecutable: URL
    @ObservationIgnored private let pidRegistry: PIDRegistry
    @ObservationIgnored private let networkMonitoringEnabled: Bool
    @ObservationIgnored private let probeQueue = DispatchQueue(label: "dev.messerschmidt.labtunnel.probe", attributes: .concurrent)
    @ObservationIgnored private let networkQueue = DispatchQueue(label: "dev.messerschmidt.labtunnel.network")
    @ObservationIgnored private let pathLock = NSLock()
    @ObservationIgnored private nonisolated(unsafe) var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) var pathMonitor: NWPathMonitor?
    @ObservationIgnored private nonisolated(unsafe) var pathDebounceWork: DispatchWorkItem?
    @ObservationIgnored private var lastPathStatus: NWPath.Status?
    @ObservationIgnored private var lastInterfaceType: NWInterface.InterfaceType?

    init(storeURL: URL = TunnelManager.defaultStoreURL,
         sshExecutable: URL = URL(fileURLWithPath: "/usr/bin/ssh"),
         monitorNetwork: Bool? = nil) {
        self.storeURL = storeURL
        self.sshExecutable = sshExecutable
        self.networkMonitoringEnabled = monitorNetwork ?? (sshExecutable.path == "/usr/bin/ssh")
        pidRegistry = PIDRegistry(url: storeURL.deletingLastPathComponent().appendingPathComponent("ssh-pids.json"))
        load()
        pidRegistry.reapOrphans()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.restartAfterNetworkRecovery() } }
    }

    deinit {
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        pathLock.withLock {
            pathDebounceWork?.cancel()
            pathDebounceWork = nil
        }
        pathMonitor?.cancel()
    }

    var isNetworkMonitorActive: Bool { pathMonitor != nil }

    func setPopoverVisible(_ visible: Bool) {
        guard popoverVisible != visible else { return }
        popoverVisible = visible
        guard let oldMonitor = trafficMonitor else { return }
        // Pause rates before restarting nettop so cumulative kernel counters are never double-counted.
        pauseTrafficRates()
        trafficMonitor = nil
        trafficMonitorID = nil
        untrackWatchdog(pid: oldMonitor.processIdentifier)
        oldMonitor.stop()
        ensureTrafficMonitorRunning()
    }

    nonisolated static var defaultStoreURL: URL {
        ControlPaths.defaultDirectoryURL.appendingPathComponent("tunnels.json")
    }

    var connectedCount: Int { tunnels.filter { state(of: $0) == .connected }.count }
    var activeCount: Int { tunnels.filter { state(of: $0).isActive }.count }
    var reconnectingCount: Int { tunnels.filter { state(of: $0) == .reconnecting }.count }
    var knownHosts: [String] { Array(Set(tunnels.map(\.host))).sorted() }

    var knownGroups: [String] {
        var firstCasing: [String: String] = [:]
        for tunnel in tunnels where !tunnel.group.isEmpty {
            let key = Tunnel.normalizedKey(tunnel.group)
            if firstCasing[key] == nil { firstCasing[key] = tunnel.group }
        }
        return firstCasing.values.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    var sections: [TunnelSection] {
        var result: [TunnelSection] = []
        let ungrouped = tunnels.filter { $0.group.isEmpty }
        if !ungrouped.isEmpty { result.append(TunnelSection(name: "", tunnels: ungrouped)) }
        var grouped: [String: [Tunnel]] = [:]
        for tunnel in tunnels where !tunnel.group.isEmpty {
            grouped[Tunnel.normalizedKey(tunnel.group), default: []].append(tunnel)
        }
        for group in knownGroups {
            result.append(TunnelSection(name: group, tunnels: grouped[Tunnel.normalizedKey(group)] ?? []))
        }
        return result
    }

    func state(of tunnel: Tunnel) -> TunnelState { states[tunnel.id] ?? .idle }
    func localPort(of tunnel: Tunnel) -> Int { localPorts[tunnel.id] ?? tunnel.localPort }
    func remoteStatus(of tunnel: Tunnel) -> RemoteStatus { remoteStatus[tunnel.id] ?? .unknown }

    func uptimeSeconds(of tunnel: Tunnel) -> Int? {
        guard state(of: tunnel) == .connected, let since = connectedSince[tunnel.id] else { return nil }
        return max(0, Int(Date().timeIntervalSince(since)))
    }

    // MARK: Editing

    func save(_ tunnel: Tunnel) {
        guard let index = tunnels.firstIndex(where: { $0.id == tunnel.id }) else {
            tunnels.append(tunnel)
            persist()
            return
        }
        let old = tunnels[index]
        guard old != tunnel else { return }
        let restart = !old.sameConnection(as: tunnel)
        let wasActive = state(of: old).isActive
        if restart { disconnect(old) }
        tunnels[index] = tunnel
        persist()
        if restart && wasActive { connect(tunnel) }
    }

    func isNameTaken(_ name: String, except id: UUID?) -> Bool {
        let wanted = Tunnel.normalizedKey(name)
        return tunnels.contains { $0.id != id && Tunnel.normalizedKey($0.name) == wanted }
    }

    func delete(_ tunnel: Tunnel) {
        disconnect(tunnel)
        tunnels.removeAll { $0.id == tunnel.id }
        states[tunnel.id] = nil
        runtime[tunnel.id] = nil
        persist()
    }

    // MARK: Connecting

    func toggle(_ tunnel: Tunnel) { state(of: tunnel).isActive ? disconnect(tunnel) : connect(tunnel) }

    func setGroup(_ group: String, connected: Bool) {
        let key = Tunnel.normalizedKey(group)
        for tunnel in tunnels where Tunnel.normalizedKey(tunnel.group) == key {
            let active = state(of: tunnel).isActive
            if connected && !active { connect(tunnel) }
            if !connected && active { disconnect(tunnel) }
        }
    }

    func connectOnLaunchTunnels() { tunnels.filter(\.connectOnLaunch).forEach(connect) }
    func connectAll() { tunnels.filter { !state(of: $0).isActive }.forEach(connect) }

    func connect(_ tunnel: Tunnel) {
        guard runtime[tunnel.id]?.process == nil else { return }
        cancelRetry(tunnel.id)
        runtime[tunnel.id, default: Runtime()].counter = TrafficCounter()
        traffic[tunnel.id] = nil
        start(tunnel)
    }

    func disconnect(_ tunnel: Tunnel) {
        tearDownProcess(id: tunnel.id)
        states[tunnel.id] = .idle
    }

    func disconnectAll() {
        monitorRestartTask?.cancel()
        monitorRestartTask = nil
        trafficMonitor?.stop()
        trafficMonitor = nil
        trafficMonitorID = nil
        pidToTunnel.removeAll()
        // Stop watchdog first so teardown does not trigger orphan kills.
        trackedWatchdogPIDs.removeAll()
        watchdog?.stop()
        watchdog = nil

        var running: [Process] = []
        for id in Array(runtime.keys) {
            runtime[id]?.waitTask?.cancel()
            runtime[id]?.retryTask?.cancel()
            runtime[id]?.stderr?.close()
            if let proc = runtime[id]?.process { running.append(proc) }
        }
        runtime.removeAll()

        running = running.filter(\.isRunning)
        running.forEach { $0.terminate() }
        if !running.isEmpty {
            let deadline = Date().addingTimeInterval(2.0)
            let backoffMicros: [useconds_t] = [5_000, 15_000, 40_000]
            var step = 0
            while running.contains(where: \.isRunning) && Date() < deadline {
                usleep(backoffMicros[min(step, backoffMicros.count - 1)])
                step += 1
            }
            for proc in running where proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
        }

        pidRegistry.clear()
        traffic.removeAll()
        localPorts.removeAll()
        remoteStatus.removeAll()
        connectedSince.removeAll()
        for id in states.keys { states[id] = .idle }
    }

    func recheckRemote(_ tunnel: Tunnel) {
        let id = tunnel.id
        guard states[id] == .connected, let port = localPorts[id], let proc = runtime[id]?.process else { return }
        nextRecheckToken &+= 1
        let token = nextRecheckToken
        runtime[id, default: Runtime()].recheckToken = token
        remoteStatus[id] = .unknown
        let queue = probeQueue
        Task { [weak self] in
            let result = await withCheckedContinuation { cont in
                queue.async { cont.resume(returning: probeRemoteListening(localPort: port)) }
            }
            guard let self, self.runtime[id]?.recheckToken == token,
                  self.runtime[id]?.process === proc, self.states[id] == .connected else { return }
            self.remoteStatus[id] = switch result {
            case true?: .listening
            case false?: .notListening
            case nil: .unknown
            }
        }
    }

    func waitForSettlement(ids: [UUID], timeout: TimeInterval) async -> Bool {
        let clock = ContinuousClock()
        let overallDeadline = clock.now + .seconds(max(0, timeout))
        var settledAt: ContinuousClock.Instant?

        while true {
            let (settled, remoteDone) = settlementStatus(for: ids)
            if settled {
                if remoteDone { return false }
                settledAt = settledAt ?? clock.now
                if let settledAt, clock.now >= settledAt + .seconds(4) { return false }
            } else {
                settledAt = nil
            }
            if clock.now >= overallDeadline || Task.isCancelled { return !settled }
            let nextDeadline = settledAt.map { min(overallDeadline, $0 + .seconds(4)) } ?? overallDeadline
            await waitForStateChange(until: nextDeadline, clock: clock)
        }
    }

    private func settlementStatus(for ids: [UUID]) -> (settled: Bool, remoteDone: Bool) {
        var settled = true, remoteDone = true
        for id in ids where tunnels.contains(where: { $0.id == id }) {
            switch states[id] ?? .idle {
            case .connected: if (remoteStatus[id] ?? .unknown) == .unknown { remoteDone = false }
            case .idle, .failed: break
            case .connecting, .reconnecting: settled = false
            }
        }
        return (settled, remoteDone)
    }

    func waitForStateChange(until deadline: ContinuousClock.Instant, clock: ContinuousClock) async {
        guard !Task.isCancelled else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                guard !Task.isCancelled else {
                    cont.resume()
                    return
                }
                let sleepTask = Task { @MainActor [weak self] in
                    try? await clock.sleep(until: deadline, tolerance: nil)
                    self?.wakeWaiter(id)
                }
                waiters[id] = (cont, sleepTask)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.wakeWaiter(id) }
        }
    }

    private func wakeWaiter(_ id: UUID) {
        guard let (cont, sleepTask) = waiters.removeValue(forKey: id) else { return }
        sleepTask.cancel()
        cont.resume()
    }

    private func notifyWaiters() {
        guard !waiters.isEmpty else { return }
        Array(waiters.keys).forEach(wakeWaiter)
    }

    // MARK: Process lifecycle

    private func start(_ tunnel: Tunnel) {
        let id = tunnel.id
        guard runtime[id]?.process == nil else { return }
        guard let port = choosePort(for: tunnel) else {
            fail(tunnel, "Local port \(tunnel.localPort) is already in use.")
            return
        }

        let process = Process()
        let stderr = OutputTail { [weak self, weak process] line in
            guard line.contains("open failed: connect failed:") else { return }
            Task { @MainActor in
                guard let self, let process, self.runtime[id]?.process === process,
                      self.states[id] == .connected, self.remoteStatus[id] != .notListening else { return }
                self.remoteStatus[id] = .notListening
            }
        }
        process.executableURL = sshExecutable
        process.arguments = tunnel.sshArguments(localPort: port)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderr.pipe
        process.terminationHandler = { [weak self] proc in
            let output = stderr.text()
            Task { @MainActor in self?.processExited(proc, id: id, stderr: output) }
        }

        do {
            try process.run()
        } catch {
            stderr.close()
            fail(tunnel, error.localizedDescription)
            return
        }

        let pid = process.processIdentifier
        pidRegistry.add(pid)
        trackWatchdog(pid: pid)
        var rt = runtime[id] ?? Runtime()
        rt.process = process
        rt.stderr = stderr
        rt.waitTask?.cancel()
        rt.waitTask = Task { [weak self] in await self?.waitUntilListening(tunnel, port: port, process: process) }
        runtime[id] = rt

        localPorts[id] = port
        states[id] = rt.retrying ? .reconnecting : .connecting
        remoteStatus[id] = nil
        connectedSince[id] = nil
    }

    private func tearDownProcess(id: UUID) {
        cancelRetry(id)
        runtime[id]?.waitTask?.cancel()
        runtime[id]?.waitTask = nil
        runtime[id]?.recheckToken = 0
        runtime[id]?.stderr?.close()
        runtime[id]?.stderr = nil
        if let proc = runtime[id]?.process {
            runtime[id]?.process = nil
            let pid = proc.processIdentifier
            pidRegistry.remove(pid)
            untrackWatchdog(pid: pid)
            proc.terminate()
        }
        stopTrafficMonitoring(id: id)
        runtime[id]?.counter = TrafficCounter()
        traffic[id] = nil
        localPorts[id] = nil
        remoteStatus[id] = nil
        connectedSince[id] = nil
    }

    // MARK: Shared watchdog & traffic monitor

    private func trackWatchdog(pid: Int32) {
        guard pid > 0 else { return }
        trackedWatchdogPIDs.insert(pid)
        if watchdog == nil || watchdog?.isRunning == false {
            watchdog?.stop()
            do {
                let wd = try Watchdog()
                watchdog = wd
                trackedWatchdogPIDs.forEach(wd.track)
            } catch {
                watchdog = nil
                NSLog("LabTunnel: could not start watchdog: \(error)")
            }
        } else {
            watchdog?.track(pid)
        }
    }

    private func untrackWatchdog(pid: Int32) {
        guard pid > 0, trackedWatchdogPIDs.remove(pid) != nil else { return }
        watchdog?.untrack(pid)
        if trackedWatchdogPIDs.isEmpty {
            watchdog?.stop()
            watchdog = nil
        }
    }

    private func startTrafficMonitoring(id: UUID, pid: Int32) {
        monitorRestartTask?.cancel()
        monitorRestartTask = nil
        pidToTunnel[pid] = id
        var rt = runtime[id] ?? Runtime()
        rt.counter.sample(up: 0, down: 0, at: ProcessInfo.processInfo.systemUptime)
        runtime[id] = rt
        if traffic[id] != rt.counter.current { traffic[id] = rt.counter.current }
        ensureTrafficMonitorRunning()
        trafficMonitor?.track(pid: pid)
    }

    private func ensureTrafficMonitorRunning() {
        guard !pidToTunnel.isEmpty, trafficMonitor == nil else { return }
        let monitorID = UUID()
        let interval = popoverVisible ? 1 : 5
        let processName = sshExecutable.path == "/usr/bin/ssh" ? "ssh" : nil
        guard let monitor = TrafficMonitor(
            sampleIntervalSeconds: interval,
            processName: processName,
            onSamples: { [weak self] batch, now in
                Task { @MainActor in self?.handleTrafficSamples(batch, id: monitorID, monotonicSeconds: now) }
            },
            onUnexpectedExit: { [weak self] in Task { @MainActor in self?.handleTrafficMonitorExit(id: monitorID) } }
        ) else { return }
        trafficMonitor = monitor
        trafficMonitorID = monitorID
        trackWatchdog(pid: monitor.processIdentifier)
        pidToTunnel.keys.forEach(monitor.track)
    }

    private func pauseTrafficRates() {
        for id in Set(pidToTunnel.values) {
            runtime[id]?.counter.pauseRates()
            if let next = runtime[id]?.counter.current, traffic[id] != next { traffic[id] = next }
        }
    }

    private func stopTrafficMonitoring(id: UUID) {
        for pid in pidToTunnel.compactMap({ $0.value == id ? $0.key : nil }) {
            pidToTunnel.removeValue(forKey: pid)
            trafficMonitor?.untrack(pid: pid)
        }
        runtime[id]?.counter.endSession()
        if let next = runtime[id]?.counter.current, traffic[id] != next { traffic[id] = next }
        if pidToTunnel.isEmpty {
            monitorRestartTask?.cancel()
            monitorRestartTask = nil
            if let monitor = trafficMonitor {
                trafficMonitor = nil
                trafficMonitorID = nil
                untrackWatchdog(pid: monitor.processIdentifier)
                monitor.stop()
            }
        }
    }

    private func handleTrafficSamples(_ batch: [Int32: TrafficSample], id monitorID: UUID, monotonicSeconds: TimeInterval) {
        guard trafficMonitorID == monitorID, trafficMonitor != nil else { return }
        for (pid, sample) in batch {
            guard let id = pidToTunnel[pid], var rt = runtime[id] else { continue }
            let previousDown = rt.counter.current.down
            rt.counter.sample(up: sample.up, down: sample.down, at: monotonicSeconds, previousTime: sample.previousTime)
            runtime[id] = rt
            let next = rt.counter.current
            if traffic[id] != next { traffic[id] = next }
            if remoteStatus[id] == .notListening && next.down > previousDown { remoteStatus[id] = .listening }
        }
    }

    private func handleTrafficMonitorExit(id exitedID: UUID) {
        guard trafficMonitorID == exitedID, let exited = trafficMonitor else { return }
        trafficMonitor = nil
        trafficMonitorID = nil
        untrackWatchdog(pid: exited.processIdentifier)
        guard !pidToTunnel.isEmpty else { return }
        pauseTrafficRates()
        monitorRestartTask?.cancel()
        monitorRestartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.monitorRestartTask = nil
            if !self.pidToTunnel.isEmpty { self.ensureTrafficMonitorRunning() }
        }
    }

    private func choosePort(for tunnel: Tunnel) -> Int? {
        let claimed = Set(runtime.keys.filter { $0 != tunnel.id && runtime[$0]?.process != nil }.compactMap { localPorts[$0] })
        if !claimed.contains(tunnel.localPort) && !isLocalPortInUse(tunnel.localPort) { return tunnel.localPort }
        return tunnel.useFreePortIfBusy ? firstFreePort(from: tunnel.localPort + 1, skipping: claimed) : nil
    }

    private func waitUntilListening(_ tunnel: Tunnel, port: Int, process: Process) async {
        let id = tunnel.id, pid = process.processIdentifier
        let delays = [25, 50, 100, 150]
        let clock = ContinuousClock(), deadline = clock.now + .seconds(12)
        var step = 0

        let queue = probeQueue
        while true {
            guard !Task.isCancelled, runtime[id]?.process === process else { return }
            let listening = await withCheckedContinuation { cont in
                queue.async { cont.resume(returning: isProcessListening(pid: pid, port: port)) }
            }
            guard !Task.isCancelled, runtime[id]?.process === process else { return }
            if listening {
                runtime[id]?.waitTask = nil
                states[id] = .connected
                connectedSince[id] = Date()
                runtime[id]?.retrying = false
                runtime[id]?.attempts = 0
                startTrafficMonitoring(id: id, pid: pid)
                recheckRemote(tunnel)
                return
            }
            if clock.now >= deadline { break }
            try? await Task.sleep(for: .milliseconds(step < delays.count ? delays[step] : 200))
            step += 1
        }

        guard !Task.isCancelled, runtime[id]?.process === process else { return }
        runtime[id]?.waitTask = nil
        if runtime[id]?.retrying == true {
            process.terminate()
        } else {
            tearDownProcess(id: id)
            states[id] = .failed("Timed out waiting for the tunnel.")
        }
    }

    private func processExited(_ process: Process, id: UUID, stderr: String) {
        // Verify ownership before touching pidRegistry/watchdog so deliberate teardown spares recycled PIDs.
        guard runtime[id]?.process === process else { return }
        let pid = process.processIdentifier
        pidRegistry.remove(pid)
        untrackWatchdog(pid: pid)
        runtime[id]?.process = nil
        runtime[id]?.waitTask?.cancel()
        runtime[id]?.waitTask = nil
        runtime[id]?.stderr?.close()
        runtime[id]?.stderr = nil
        runtime[id]?.recheckToken = 0
        connectedSince[id] = nil
        remoteStatus[id] = nil
        stopTrafficMonitoring(id: id)
        if states[id] == .connected { runtime[id, default: Runtime()].retrying = true }

        let message = OutputTail.extractError(from: stderr) ?? "Connection closed."
        if let tunnel = tunnels.first(where: { $0.id == id }) { fail(tunnel, message) }
    }

    private func fail(_ tunnel: Tunnel, _ message: String) {
        let id = tunnel.id
        guard runtime[id]?.retrying == true else {
            states[id] = .failed(message)
            localPorts[id] = nil
            return
        }
        let attempt = (runtime[id]?.attempts ?? 0) + 1
        runtime[id, default: Runtime()].attempts = attempt
        states[id] = .reconnecting
        let delay = min(30, 1 << min(attempt - 1, 5))
        runtime[id]?.retryTask?.cancel()
        runtime[id]?.retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.runtime[id]?.retryTask = nil
            guard self.states[id] == .reconnecting,
                  let current = self.tunnels.first(where: { $0.id == id }) else { return }
            self.start(current)
        }
    }

    private func cancelRetry(_ id: UUID) {
        runtime[id]?.retrying = false
        runtime[id]?.attempts = 0
        runtime[id]?.retryTask?.cancel()
        runtime[id]?.retryTask = nil
    }

    private func updateNetworkMonitor() {
        guard networkMonitoringEnabled else { return }
        if states.values.contains(where: \.isActive) {
            guard pathMonitor == nil else { return }
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self, weak monitor] path in
                guard let self, let monitor else { return }
                let item = DispatchWorkItem { [weak self, weak monitor] in
                    Task { @MainActor [weak self, weak monitor] in
                        guard let self, let monitor, self.pathMonitor === monitor else { return }
                        self.handleNetworkPathChange(path)
                    }
                }
                self.pathLock.withLock {
                    self.pathDebounceWork?.cancel()
                    self.pathDebounceWork = item
                }
                self.networkQueue.asyncAfter(deadline: .now() + .milliseconds(500), execute: item)
            }
            monitor.start(queue: networkQueue)
            pathMonitor = monitor
        } else {
            cancelNetworkMonitor()
        }
    }

    private func cancelNetworkMonitor() {
        pathLock.withLock {
            pathDebounceWork?.cancel()
            pathDebounceWork = nil
        }
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPathStatus = nil
        lastInterfaceType = nil
    }

    private func handleNetworkPathChange(_ path: NWPath) {
        let status = path.status
        let iface = path.availableInterfaces.first?.type
        defer {
            lastPathStatus = status
            lastInterfaceType = iface
        }
        guard let prev = lastPathStatus else { return }
        if prev != .satisfied && status == .satisfied {
            restartAfterNetworkRecovery()
        } else if prev == .satisfied && status == .satisfied && iface != lastInterfaceType {
            wakeSleepingReconnects()
            tunnels.filter { state(of: $0) == .connected }.forEach(recheckRemote)
        }
    }

    private func restartAfterNetworkRecovery() {
        for (id, rt) in runtime where rt.process != nil && states[id]?.isActive == true {
            if states[id] == .connected { runtime[id]?.retrying = true }
            rt.stderr?.close()
            rt.process?.terminate()
        }
        wakeSleepingReconnects()
    }

    private func wakeSleepingReconnects() {
        for (id, rt) in runtime where rt.retryTask != nil {
            rt.retryTask?.cancel()
            runtime[id]?.retryTask = nil
            runtime[id]?.attempts = 0
            if let current = tunnels.first(where: { $0.id == id }), runtime[id]?.process == nil { start(current) }
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let saved = try? JSONDecoder().decode([Tunnel].self, from: data) else { return }
        tunnels = saved
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(tunnels).write(to: storeURL, options: .atomic)
        } catch {
            NSLog("LabTunnel: could not save tunnels: \(error)")
        }
    }
}
