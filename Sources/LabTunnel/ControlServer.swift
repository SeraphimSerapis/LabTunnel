import Foundation
import LabTunnelControl

@MainActor
final class ControlServer {
    enum Failure: Error, CustomStringConvertible {
        case alreadyRunning
        var description: String { "another LabTunnel instance already serves this socket" }
    }

    private let handler: ControlHandler
    private let socketURL: URL
    private let controlQueue = DispatchQueue(label: "dev.messerschmidt.labtunnel.control", attributes: .concurrent)
    private var listenSource: DispatchSourceRead?

    init(manager: TunnelManager, socketURL: URL = ControlPaths.defaultSocketURL) {
        handler = ControlHandler(manager: manager)
        self.socketURL = socketURL
    }

    func start() throws {
        if ControlClient(socketURL: socketURL).isRunning() { throw Failure.alreadyRunning }
        let directory = socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let resolvedDir = directory.resolvingSymlinksInPath().path
        if resolvedDir != "/tmp" && resolvedDir != "/private/tmp" {
            let currentMode = try? FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
            if currentMode != 0o700 {
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            }
        }
        let fd = try UnixSocket.listen(path: socketURL.path)
        let source = makeAcceptSource(fd: fd, queue: controlQueue)
        source.resume()
        listenSource = source
    }

    private nonisolated func makeAcceptSource(fd: Int32, queue: DispatchQueue) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            UnixSocket.configure(client, timeoutSeconds: 3)
            queue.async { [weak self] in
                guard let self else { close(client); return }
                self.serve(client)
            }
        }
        source.setCancelHandler { close(fd) }
        return source
    }

    func stop() {
        guard let source = listenSource else { return }
        listenSource = nil
        source.cancel()
        unlink(socketURL.path)
    }

    private nonisolated func serve(_ client: Int32) {
        guard let line = UnixSocket.readLine(client) else { close(client); return }
        guard let request = try? JSONDecoder().decode(ControlRequest.self, from: line) else {
            if let data = try? JSONEncoder().encode(ControlResponse.failure("usage", "Request is not valid JSON for this protocol.")) {
                UnixSocket.writeLine(client, data)
            }
            close(client)
            return
        }

        if request.command == "ping" {
            if let data = try? JSONEncoder().encode(ControlResponse.success([])) { UnixSocket.writeLine(client, data) }
            close(client)
            return
        }

        let queue = controlQueue
        Task { @MainActor [weak self] in
            let response: ControlResponse = if let self {
                request.command == "wait" ? await self.handleWait(request) : self.handler.handle(request)
            } else {
                .failure("internal", "Server stopped.")
            }
            let payload = try? JSONEncoder().encode(response)
            Self.replyAndClose(client, payload: payload, on: queue)
        }
    }

    private nonisolated static func replyAndClose(_ client: Int32, payload: Data?, on queue: DispatchQueue) {
        queue.async {
            defer { close(client) }
            if let payload { UnixSocket.writeLine(client, payload) }
        }
    }

    private func handleWait(_ request: ControlRequest) async -> ControlResponse {
        do {
            let ids = try handler.resolvedIDs(for: request)
            let raw = request.timeout ?? 20.0
            let timeout = raw.isFinite ? min(max(0.0, raw), 86_400.0) : 20.0
            let timedOut = await handler.manager.waitForSettlement(ids: ids, timeout: timeout)
            return ControlResponse(
                ok: true,
                error: timedOut ? "Timed out waiting for the tunnel to connect." : nil,
                code: timedOut ? "timeout" : nil,
                tunnels: handler.statuses(for: ids)
            )
        } catch {
            return handler.errorResponse(for: error)
        }
    }
}
