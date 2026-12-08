import Foundation
import TunnelCore

@main
struct TransportProbe {
    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    private static func run() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count >= 2 else { throw TunnelError("Expected an integration scenario.") }
        if arguments[1] == "socket" {
            guard arguments.count == 6 else { throw TunnelError("Expected socket, host and echo ports.") }
            try await exercise(path: arguments[2], host: arguments[3],
                               tcp: UInt16(arguments[4])!, udp: UInt16(arguments[5])!)
            return
        }
        guard arguments.count == 6 else { throw TunnelError("Expected route, profile and echo ports.") }
        let profile = try JSONDecoder().decode(Profile.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[2])))
        let directory = try SSHDirectory(profile: profile)
        let ssh = try directory.launch()
        defer {
            if ssh.isRunning { ssh.terminate() }
            ssh.waitUntilExit()
        }
        if arguments[1] == "reject" {
            for _ in 0..<100 {
                if !ssh.isRunning { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard !ssh.isRunning, let error = directory.lastError(),
                  error.contains("Host key verification failed") || error.contains("REMOTE HOST IDENTIFICATION HAS CHANGED"),
                  !FileManager.default.fileExists(atPath: directory.socketPath) else {
                throw TunnelError("An untrusted host key was not rejected.")
            }
            print("Wrong SSH host key rejected.")
            return
        }
        for _ in 0..<150 {
            guard ssh.isRunning else { throw TunnelError(directory.lastError() ?? "SSH exited.") }
            if FileManager.default.fileExists(atPath: directory.socketPath) { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let mode = try FileManager.default.attributesOfItem(atPath: directory.socketPath)[.posixPermissions] as? NSNumber
        guard mode?.intValue == 0o600 else { throw TunnelError("Unexpected forwarding socket permissions: \(String(describing: mode)).") }
        try await exercise(path: directory.socketPath, host: arguments[3],
                           tcp: UInt16(arguments[4])!, udp: UInt16(arguments[5])!)
        print("TCP and UDP round-trips passed over \(profile.useJump ? "jump SSH" : "direct SSH").")
    }

    private static func exercise(path: String, host: String, tcp: UInt16, udp: UInt16) async throws {
        let payload = Data("macOS SSH Tunnel round-trip".utf8)
        let plain = SOCKSStream(path: path)
        defer { plain.close() }
        try await plain.negotiate(request: SOCKS.tcpRequest(.init(host: host, port: tcp)))
        try await plain.write(payload)
        guard try await plain.readExactly(payload.count) == payload else { throw TunnelError("Wrong TCP response.") }

        let datagrams = SOCKSStream(path: path)
        defer { datagrams.close() }
        try await datagrams.negotiate(request: SOCKS.udpRequest)
        let target = SOCKSAddress(host: host, port: udp)
        for marker in 1...3 {
            let frame = payload + Data([UInt8(marker)])
            try await datagrams.write(SOCKS.udpFrame(frame, to: target))
            let (response, source) = try await datagrams.readDatagram()
            guard response == frame, source.port == udp, source.host == "127.0.0.1" else {
                throw TunnelError("Wrong UDP response or endpoint.")
            }
        }
    }
}
