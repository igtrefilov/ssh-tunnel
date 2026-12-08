import Foundation
import NetworkExtension
import TunnelCore

final class FlowRelay {
    let flow: NEAppProxyFlow
    let stream: SOCKSStream
    private let closeLock = NSLock()
    private var closed = false

    init(flow: NEAppProxyFlow, path: String) {
        self.flow = flow
        stream = SOCKSStream(path: path)
    }

    func close(error: Error? = nil) {
        closeLock.lock()
        guard !closed else { closeLock.unlock(); return }
        closed = true
        closeLock.unlock()
        stream.close()
        flow.closeReadWithError(error)
        flow.closeWriteWithError(error)
    }

    func run() async throws {
        if let tcp = flow as? NEAppProxyTCPFlow {
            let destination = try Self.address(tcp.remoteEndpoint)
            // Preserve a hostname when available. macOS itself may already have resolved it.
            let target = SOCKSAddress(host: flow.remoteHostname ?? destination.host, port: destination.port)
            try await stream.negotiate(request: SOCKS.tcpRequest(target))
            try await open()
            try await both(down: { try await self.download(tcp) },
                           up: { try await self.upload(tcp) })
        } else if let udp = flow as? NEAppProxyUDPFlow {
            try await stream.negotiate(request: SOCKS.udpRequest)
            try await open()
            try await both(down: { try await self.download(udp) },
                           up: { try await self.upload(udp) }, closeOnEnd: true)
        } else {
            throw TunnelError("Unsupported application flow.")
        }
    }

    private func both(down: @escaping () async throws -> Void,
                      up: @escaping () async throws -> Void, closeOnEnd: Bool = false) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await down() }
            group.addTask { try await up() }
            do {
                _ = try await group.next()
                if closeOnEnd { close() }
                try await group.waitForAll()
            } catch {
                close(error: error)
                group.cancelAll()
                throw error
            }
        }
    }

    private static func address(_ endpoint: NWEndpoint) throws -> SOCKSAddress {
        guard let target = endpoint as? NWHostEndpoint, let port = UInt16(target.port) else {
            throw TunnelError("Unsupported application network endpoint.")
        }
        return SOCKSAddress(host: target.hostname, port: port)
    }

    private func open() async throws {
        try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void, Error>) in
            flow.open(withLocalEndpoint: nil) { error in
                if let error { resume.resume(throwing: error) } else { resume.resume() }
            }
        }
    }

    private func upload(_ tcp: NEAppProxyTCPFlow) async throws {
        while true {
            let data: Data = try await withCheckedThrowingContinuation { resume in
                tcp.readData { data, error in
                    if let error { resume.resume(throwing: error) }
                    else { resume.resume(returning: data ?? Data()) }
                }
            }
            if data.isEmpty {
                try await stream.write(nil, end: true)
                tcp.closeReadWithError(nil)
                return
            }
            try await stream.write(data)
        }
    }

    private func download(_ tcp: NEAppProxyTCPFlow) async throws {
        while true {
            let (data, done) = try await stream.read()
            if !data.isEmpty {
                try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void, Error>) in
                    tcp.write(data) { error in
                        if let error { resume.resume(throwing: error) } else { resume.resume() }
                    }
                }
            }
            if done { tcp.closeWriteWithError(nil); return }
        }
    }

    private func upload(_ udp: NEAppProxyUDPFlow) async throws {
        while true {
            let batch: ([Data], [NWEndpoint]) = try await withCheckedThrowingContinuation { resume in
                udp.readDatagrams { (payloads: [Data]?, endpoints: [NWEndpoint]?, error: Error?) in
                    if let error { resume.resume(throwing: error) }
                    else { resume.resume(returning: (payloads ?? [], endpoints ?? [])) }
                }
            }
            if batch.0.isEmpty { return }
            guard batch.0.count == batch.1.count else { throw TunnelError("Invalid UDP flow.") }
            for (data, endpoint) in zip(batch.0, batch.1) {
                try await stream.write(SOCKS.udpFrame(data, to: Self.address(endpoint)))
            }
        }
    }

    private func download(_ udp: NEAppProxyUDPFlow) async throws {
        while true {
            let (data, source) = try await stream.readDatagram()
            let endpoint = NWHostEndpoint(hostname: source.host, port: String(source.port))
            try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void, Error>) in
                udp.writeDatagrams([data], sentBy: [endpoint]) { error in
                    if let error { resume.resume(throwing: error) } else { resume.resume() }
                }
            }
        }
    }
}
