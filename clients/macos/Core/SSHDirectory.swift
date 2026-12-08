import Foundation

/// The forwarding listener is a UNIX socket, not an unauthenticated localhost TCP port.
public final class SSHDirectory {
    public let url: URL
    public var socketPath: String { url.appendingPathComponent("s").path }
    public var logURL: URL { url.appendingPathComponent("ssh.log") }

    public init(profile: Profile) throws {
        url = URL(fileURLWithPath: "/tmp/sst-" + UUID().uuidString, isDirectory: true)
        let files = try OpenSSH.files(profile: profile, directory: url)
        let fm = FileManager.default
        try fm.createDirectory(at: url, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        do {
            try Data(files.config.utf8).write(to: url.appendingPathComponent("ssh.conf"))
            try Data(files.hosts.utf8).write(to: url.appendingPathComponent("known_hosts"))
        } catch {
            try? fm.removeItem(at: url)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    public func launch() throws -> Process {
        let log = logURL
        _ = FileManager.default.createFile(atPath: log.path, contents: nil,
                                           attributes: [.posixPermissions: 0o600])
        let output = try FileHandle(forWritingTo: log)
        try output.truncate(atOffset: 0)
        defer { try? output.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-N", "-F", url.appendingPathComponent("ssh.conf").path, "tunnel-gateway"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = output
        try process.run()
        return process
    }

    public func lastError() -> String? {
        guard let file = try? FileHandle(forReadingFrom: logURL) else { return nil }
        defer { try? file.close() }
        guard let end = try? file.seekToEnd(), end > 0 else { return nil }
        _ = try? file.seek(toOffset: end > 4096 ? end - 4096 : 0)
        guard let data = try? file.read(upToCount: 4096) else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
