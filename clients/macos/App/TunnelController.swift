import AppKit
import Combine
import Foundation
import Network
import NetworkExtension
import TunnelCore

@MainActor
final class TunnelController: ObservableObject {
    @Published private(set) var status = "Disconnected"
    @Published private(set) var connected = false
    @Published private(set) var running = false
    @Published private(set) var activating = false
    @Published private(set) var detail = ""
    @Published private(set) var events: [String] = []

    private var directory: SSHDirectory?
    private var process: Process?
    private var manager: NETransparentProxyManager?
    private var worker: Task<Void, Never>?
    private var activation = ExtensionActivation()
    private var generation = UUID()
    private var statusObserver: AnyCancellable?
    private var wakeObserver: AnyCancellable?
    private var networkMonitor: NWPathMonitor?
    private var networkAvailable = true
    private var networkRevision = 0

    init() {
        wakeObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.running else { return }
                    self.networkRevision += 1
                }
            }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let available = path.status == .satisfied
                if available != self.networkAvailable { self.networkRevision += 1 }
                self.networkAvailable = available
            }
        }
        monitor.start(queue: DispatchQueue(label: "net.tref.sshtunnel.path"))
        networkMonitor = monitor
    }

    var providerID: String { (Bundle.main.bundleIdentifier ?? "net.tref.sshtunnel.macos") + ".proxy" }

    func log(_ text: String) {
        let time = Date().formatted(date: .omitted, time: .standard)
        events.append("\(time)  \(text)")
        if events.count > 120 { events.removeFirst(events.count - 120) }
    }

    func stop() {
        generation = UUID()
        worker?.cancel()
        worker = nil
        statusObserver = nil
        manager?.connection.stopVPNTunnel()
        manager = nil
        killSSH()
        directory = nil
        connected = false
        socksReady = false
        if running { log("Disconnected") }
        running = false
        status = "Disconnected"
        detail = ""
    }

    private func killSSH() {
        if let process, process.isRunning { process.terminate() }
        process = nil
    }

    func start(_ profile: Profile) {
        guard !activating else { return }
        stop()
        do {
            try profile.validate()
            directory = try SSHDirectory(profile: profile)
        } catch {
            fail(error.localizedDescription)
            return
        }
        running = true
        activating = true
        status = "Enabling system extension…"
        let token = generation
        activation.activate(id: providerID, needsApproval: { [weak self] in
            guard let self, self.generation == token else { return }
            self.status = "Approve the extension in System Settings"
        }, completion: { [weak self] result in
            guard let self else { return }
            self.activating = false
            guard self.generation == token else { return }
            switch result {
            case .success:
                self.worker = Task { await self.startProxy(profile, generation: token) }
            case .failure(let error):
                self.fail(error.localizedDescription)
            }
        })
    }

    private func fail(_ message: String) {
        stop()
        status = "Could not connect"
        detail = message
        log(message)
    }

    private func startProxy(_ profile: Profile, generation token: UUID) async {
        guard let directory else { return }
        do {
            let existing = try await Self.loadManagers()
            guard generation == token else { return }
            let candidate = existing.first {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerID
            } ?? NETransparentProxyManager()
            let configuration = NETunnelProviderProtocol()
            configuration.providerBundleIdentifier = providerID
            configuration.serverAddress = profile.gateway?.host ?? "SSH Tunnel"
            configuration.providerConfiguration = ["socket": directory.socketPath,
                                                    "applications": profile.applications]
            candidate.protocolConfiguration = configuration
            candidate.localizedDescription = "SSH Tunnel"
            candidate.isEnabled = true
            candidate.isOnDemandEnabled = false
            try await candidate.saveToPreferences()
            guard generation == token else { return }
            try await candidate.loadFromPreferences()
            guard generation == token else { return }
            manager = candidate
            // A saved configuration may still be active after a crash or a prior app launch.
            if candidate.connection.status != .disconnected && candidate.connection.status != .invalid {
                candidate.connection.stopVPNTunnel()
                for _ in 0..<50 {
                    if candidate.connection.status == .disconnected { break }
                    try await Task.sleep(nanoseconds: 100_000_000)
                    guard generation == token else { return }
                }
            }
            try candidate.connection.startVPNTunnel()
            statusObserver = NotificationCenter.default.publisher(for: .NEVPNStatusDidChange,
                                                                 object: candidate.connection)
                .sink { [weak self] _ in
                    Task { @MainActor in self?.updateStatus() }
                }
            for _ in 0..<50 {
                guard generation == token else { return }
                if candidate.connection.status == .connecting || candidate.connection.status == .connected { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            // Avoid declaring success until both macOS routing and the remote SOCKS listener are ready.
            await supervise(directory, generation: token)
        } catch {
            if generation == token { fail(error.localizedDescription) }
        }
    }

    private static func loadManagers() async throws -> [NETransparentProxyManager] {
        try await withCheckedThrowingContinuation { resume in
            NETransparentProxyManager.loadAllFromPreferences { managers, error in
                if let error { resume.resume(throwing: error) }
                else { resume.resume(returning: managers ?? []) }
            }
        }
    }

    private var socksReady = false

    private func updateStatus() {
        guard running, let current = manager?.connection.status else { return }
        if current == .invalid || current == .disconnected {
            fail("macOS stopped the network extension. Try reconnecting or check System Settings.")
        } else if current == .connected && socksReady {
            if !connected { log("Connected. The SSH gateway SOCKS listener responded.") }
            connected = true
            detail = ""
            status = "Connected"
        } else {
            connected = false
            if !networkAvailable { status = "Waiting for a network…"; return }
            status = current == .connected ? "Connecting to SSH gateway…" : "Starting network extension…"
        }
    }

    private func supervise(_ directory: SSHDirectory, generation token: UUID) async {
        let retry = [1, 2, 5, 10, 20, 30]
        var failures = 0
        while generation == token && !Task.isCancelled {
            socksReady = false
            updateStatus()
            guard generation == token else { return }
            if !networkAvailable {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            let revision = networkRevision
            do {
                process = try directory.launch()
                var deadline = Date().addingTimeInterval(24)
                // Socket creation follows authentication and forwarding setup.
                while process?.isRunning == true && generation == token && revision == networkRevision
                        && !Task.isCancelled {
                    if FileManager.default.fileExists(atPath: directory.socketPath) {
                        let socket = SOCKSStream(path: directory.socketPath)
                        do {
                            defer { socket.close() }
                            try await socket.negotiate(request: nil, timeout: 4)
                            guard generation == token, revision == networkRevision else { break }
                            socksReady = true
                            failures = 0
                            updateStatus()
                            deadline = Date().addingTimeInterval(12)
                            try await Task.sleep(nanoseconds: 5_000_000_000)
                            continue
                        } catch { socksReady = false }
                    }
                    guard Date() < deadline else { break }
                    updateStatus()
                    try await Task.sleep(nanoseconds: 400_000_000)
                }
                guard generation == token && !Task.isCancelled else { return }
                let failure = directory.lastError()
                killSSH()
                if revision != networkRevision { continue }
                if let failure, failure.contains("Host key verification failed")
                    || failure.contains("REMOTE HOST IDENTIFICATION HAS CHANGED")
                    || failure.contains("Permission denied (publickey") {
                    fail(failure)
                    return
                }
                detail = failure ?? "The gateway SOCKS listener did not respond."
            } catch {
                guard generation == token else { return }
                killSSH()
                detail = error.localizedDescription
            }
            socksReady = false
            connected = false
            let seconds = retry[min(failures, retry.count - 1)]
            if failures == 0 { log("Transport disconnected. Reconnecting…") }
            failures += 1
            status = "Retrying in \(seconds) s…"
            let retryRevision = networkRevision
            for _ in 0..<seconds where generation == token && !Task.isCancelled
                && retryRevision == networkRevision {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }
}
