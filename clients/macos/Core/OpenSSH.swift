import Foundation

public enum OpenSSH {
    public static func quote(_ value: String, absolutePath: Bool = false) throws -> String {
        // OpenSSH performs percent and environment expansion even in quoted arguments.
        guard (!absolutePath || value.hasPrefix("/")),
              value.utf8.allSatisfy({ $0 >= 32 && $0 != 127 }),
              value.rangeOfCharacter(from: CharacterSet(charactersIn: "\"\\%")) == nil,
              !value.contains("$") else {
            throw TunnelError("The SSH file path contains unsupported characters.")
        }
        return "\"\(value)\""
    }

    public static func files(profile: Profile, directory: URL) throws -> (config: String, hosts: String) {
        try profile.validate()
        guard let gateway = profile.gateway else { throw TunnelError("No gateway selected.") }
        let hostsFile = try quote(directory.appendingPathComponent("known_hosts").path, absolutePath: true)
        let socket = directory.appendingPathComponent("s").path
        guard socket.utf8.count < 100, !socket.contains(":") else {
            throw TunnelError("The private SSH socket path is invalid.")
        }
        let forward = try quote("\(socket):127.0.0.1:\(profile.socksPort)", absolutePath: true)

        func host(_ alias: String, _ node: SSHHost) throws -> String {
            """
            Host \(alias)
                HostName \(node.host)
                Port \(node.port)
                User \(node.user)
                HostKeyAlias \(alias)
                IdentityFile \(try quote(node.identity, absolutePath: true))
            """
        }

        var config = try host("tunnel-gateway", gateway) + "\n    LocalForward \(forward)\n"
        var hosts = "tunnel-gateway \(try gateway.pinnedKey())\n"
        if profile.useJump {
            config += "    ProxyJump tunnel-jump\n" + (try host("tunnel-jump", profile.jump)) + "\n"
            hosts += "tunnel-jump \(try profile.jump.pinnedKey())\n"
        }
        config += """
        Host *
            BatchMode yes
            IdentitiesOnly yes
            PreferredAuthentications publickey
            StrictHostKeyChecking yes
            CheckHostIP no
            UpdateHostKeys no
            UserKnownHostsFile \(hostsFile)
            GlobalKnownHostsFile /dev/null
            ConnectTimeout 10
            ExitOnForwardFailure yes
            ServerAliveInterval 10
            ServerAliveCountMax 2
            StreamLocalBindMask 0177
            StreamLocalBindUnlink yes
            RequestTTY no
            ForwardAgent no
            ControlMaster no

        """
        return (config, hosts)
    }
}
