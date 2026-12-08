import Foundation
import Network
import TunnelCore

/// One SSH-forwarded SOCKS connection. Network.framework serializes callbacks.
final class SOCKSStream {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "net.tref.sshtunnel.stream")

    init(path: String) {
        connection = NWConnection(to: .unix(path: path), using: .tcp)
        connection.start(queue: queue)
    }

    func close() { connection.cancel() }

    func negotiate(request: Data?, timeout: TimeInterval = 15) async throws {
        let deadline = DispatchWorkItem { [weak self] in self?.close() }
        queue.asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer { deadline.cancel() }

        try await write(SOCKS.greeting)
        try SOCKS.checkGreeting(await readExactly(2))
        guard let request else { return }
        try await write(request)
        let header = try await readExactly(4)
        if let size = try SOCKS.replyAddressSize(header) {
            _ = try await readExactly(size)
        } else {
            let count = try await readExactly(1)
            guard let size = count.first, size > 0 else { throw TunnelError("Invalid SOCKS address.") }
            _ = try await readExactly(Int(size) + 2)
        }
    }

    func write(_ data: Data?, end: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void, Error>) in
            connection.send(content: data, contentContext: end ? .finalMessage : .defaultMessage,
                            isComplete: true, completion: .contentProcessed { error in
                if let error { resume.resume(throwing: error) } else { resume.resume() }
            })
        }
    }

    func read(minimum: Int = 1, maximum: Int = 32_768) async throws -> (Data, Bool) {
        try await withCheckedThrowingContinuation { resume in
            connection.receive(minimumIncompleteLength: minimum, maximumLength: maximum) {
                data, _, done, error in
                if let error { resume.resume(throwing: error) }
                else { resume.resume(returning: (data ?? Data(), done)) }
            }
        }
    }

    func readExactly(_ count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        let (data, _) = try await read(minimum: count, maximum: count)
        guard data.count == count else { throw TunnelError("The SSH stream closed while reading.") }
        return data
    }

    func readDatagram() async throws -> (Data, SOCKSAddress) {
        let (address, payload) = try SOCKS.udpLengths(await readExactly(3))
        let source = try SOCKSAddress.decode(await readExactly(address))
        return (try await readExactly(payload), source)
    }
}
