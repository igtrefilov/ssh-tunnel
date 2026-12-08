import Foundation
import Network
import NetworkExtension
import OSLog
import TunnelCore

final class ProxyProvider: NETransparentProxyProvider {
    private let lock = NSLock()
    private var policy = RoutePolicy(applications: [])
    private var path: String?
    private var active = [UUID: FlowRelay]()
    private var enabled = false
    private let logger = Logger(subsystem: "net.tref.sshtunnel.macos", category: "routing")

    override func startProxy(options: [String: Any]? = nil,
                             completionHandler: @escaping (Error?) -> Void) {
        guard let configuration = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
              let path = configuration["socket"] as? String,
              Self.validPath(path),
              let ids = configuration["applications"] as? [String],
              !ids.isEmpty, ids.count <= 512, ids.allSatisfy(RoutePolicy.validIdentifier) else {
            completionHandler(TunnelError("Missing or invalid tunnel configuration."))
            return
        }

        lock.lock()
        self.path = path
        policy = RoutePolicy(applications: ids)
        enabled = true
        lock.unlock()
        let settings = NETransparentProxyNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.includedNetworkRules = [
            NENetworkRule(remoteNetwork: nil, remotePrefix: 0, localNetwork: nil, localPrefix: 0,
                          protocol: .any, direction: .outbound)
        ]
        setTunnelNetworkSettings(settings) { [weak self] error in
            if error != nil { self?.stopRelays() }
            completionHandler(error)
        }
    }

    static func validPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0].isEmpty, parts[1] == "tmp", parts[3] == "s",
              parts[2].hasPrefix("sst-") else { return false }
        return UUID(uuidString: String(parts[2].dropFirst(4))) != nil
    }

    private func stopRelays() {
        lock.lock()
        enabled = false
        path = nil
        let pending = Array(active.values)
        active.removeAll()
        lock.unlock()
        pending.forEach { $0.close() }
    }

    override func stopProxy(with reason: NEProviderStopReason,
                            completionHandler: @escaping () -> Void) {
        stopRelays()
        completionHandler()
    }

    override func handleNewFlow(_ flow: NEAppProxyFlow) -> Bool {
        let identifier = flow.metaData.sourceAppSigningIdentifier
        lock.lock()
        guard policy.routes(identifier) else {
            lock.unlock()
            return false // Never intercept an unselected app.
        }
        guard enabled, let path, active.count < 512 else {
            lock.unlock()
            flow.closeReadWithError(TunnelError("SSH tunnel is not available."))
            flow.closeWriteWithError(TunnelError("SSH tunnel is not available."))
            return true // Never bypass an active selection by returning false on a transport error.
        }
        let id = UUID()
        let relay = FlowRelay(flow: flow, path: path)
        active[id] = relay
        lock.unlock()

        Task {
            do {
                try await relay.run()
                relay.close()
            } catch {
                relay.close(error: error)
                // Never log destinations, payloads or credentials.
                self.logger.debug("A routed flow ended with an error")
            }
            self.removeRelay(id)
        }
        return true
    }

    private func removeRelay(_ id: UUID) {
        lock.lock()
        active[id] = nil
        lock.unlock()
    }
}
