import Foundation

public struct TunnelError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct SSHHost: Codable, Equatable, Identifiable {
    public var id = UUID()
    public var host = ""
    public var port = "2222"
    public var user = "ssh-tun"
    public var identity = ""
    public var hostKey = ""

    public init() {}

    public func validate(_ label: String) throws {
        guard !host.isEmpty, host.first != "-", host.utf8.count <= 253,
              host.utf8.allSatisfy({ Self.hostCharacters.contains($0) }),
              !user.isEmpty, user.first != "-", user.utf8.allSatisfy({
                  Self.nameCharacters.contains($0)
              }), UInt16(port).map({ $0 > 0 }) == true else {
            throw TunnelError("Invalid address, SSH port or username for \(label).")
        }
        guard !identity.isEmpty else { throw TunnelError("Choose a private key for \(label).") }
        _ = try OpenSSH.quote(identity, absolutePath: true)
        _ = try pinnedKey()
    }

    public func pinnedKey() throws -> String {
        let fields = hostKey.split(whereSeparator: { $0 == " " || $0 == "\t" })
        let allowed = ["ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256",
                       "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521"]
        guard fields.count == 2, allowed.contains(String(fields[0])),
              let raw = Data(base64Encoded: String(fields[1])), raw.count <= 8192,
              raw.count >= 4 else {
            throw TunnelError("Enter the trusted public SSH host key as key type and base64.")
        }
        let count = raw.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard count > 0, count < raw.count - 4,
              String(data: raw.dropFirst(4).prefix(count), encoding: .utf8) == String(fields[0]) else {
            throw TunnelError("The SSH host key is invalid.")
        }
        return "\(fields[0]) \(fields[1])"
    }

    static let nameCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-".utf8)
    static let hostCharacters = nameCharacters.union(":".utf8)
}

public struct Profile: Codable, Equatable, Identifiable {
    public var id = UUID()
    public var name = "Default"
    public var gateways = [SSHHost()]
    public var activeGateway: UUID?
    public var useJump = false
    public var jump = SSHHost()
    public var socksPort = "1080"
    public var applications: [String] = []

    public init() { activeGateway = gateways.first?.id }

    public var gateway: SSHHost? { gateways.first { $0.id == activeGateway } }

    public func validate() throws {
        guard let gateway else { throw TunnelError("Select an SSH gateway.") }
        try gateway.validate("gateway")
        if useJump { try jump.validate("jump host") }
        guard UInt16(socksPort).map({ $0 > 0 }) == true else {
            throw TunnelError("Invalid gateway SOCKS port.")
        }
        guard !applications.isEmpty, applications.count <= 512, applications.allSatisfy(RoutePolicy.validIdentifier) else {
            throw TunnelError("Select at least one valid application.")
        }
    }
}

public struct RoutePolicy {
    private let applications: Set<String>
    public init(applications: [String]) { self.applications = Set(applications) }

    public static func validIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 && !value.hasPrefix(".")
            && value.utf8.allSatisfy { SSHHost.nameCharacters.contains($0) }
    }

    public func routes(_ signingIdentifier: String) -> Bool {
        // Some helpers use a signing ID below the application's bundle ID.
        // Never match a bare prefix ("example.App2" is not a helper of "example.App").
        applications.contains(signingIdentifier) || applications.contains {
            signingIdentifier.hasPrefix($0 + ".")
        }
    }
}
