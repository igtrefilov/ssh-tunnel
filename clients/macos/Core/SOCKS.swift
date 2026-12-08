import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct SOCKSAddress: Equatable {
    public let host: String
    public let port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    public func encode() throws -> Data {
        let bytes = Data(host.utf8)
        // Darwin inet_pton accepts scoped IPv6 text, but SOCKS cannot encode a scope.
        // Also reject NUL before handing a user-supplied hostname to the C parser.
        guard !bytes.isEmpty, bytes.count <= 255,
              bytes.allSatisfy({ $0 > 32 && $0 < 127 && $0 != 37 }) else {
            throw TunnelError("Invalid SOCKS hostname.")
        }
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        var result: Data
        if host.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            result = Data([1]) + withUnsafeBytes(of: &ipv4) { Data($0) }
        } else if host.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            result = Data([4]) + withUnsafeBytes(of: &ipv6) { Data($0) }
        } else {
            guard !bytes.contains(58) else { throw TunnelError("Invalid SOCKS hostname.") }
            result = Data([3, UInt8(bytes.count)]) + bytes
        }
        return result + SOCKS.u16(port)
    }

    public static func decode(_ data: Data) throws -> SOCKSAddress {
        let bytes = Array(data)
        guard let type = bytes.first, bytes.count >= 4 else { throw SOCKS.invalid }
        let host: String
        switch type {
        case 1, 4:
            let size = type == 1 ? 4 : 16
            guard bytes.count == size + 3 else { throw SOCKS.invalid }
            let raw = Array(bytes[1...size])
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let ok = raw.withUnsafeBytes {
                inet_ntop(type == 1 ? AF_INET : AF_INET6, $0.baseAddress, &buffer,
                          socklen_t(INET6_ADDRSTRLEN)) != nil
            }
            guard ok else { throw SOCKS.invalid }
            host = String(cString: buffer)
        case 3:
            guard bytes[1] > 0, bytes.count == Int(bytes[1]) + 4,
                  let name = String(bytes: bytes[2..<(bytes.count - 2)], encoding: .ascii),
                  name.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { throw SOCKS.invalid }
            host = name
        default:
            throw SOCKS.invalid
        }
        return .init(host: host, port: SOCKS.readU16(bytes[bytes.count - 2], bytes[bytes.count - 1]))
    }
}

public enum SOCKS {
    static let invalid = TunnelError("Malformed SOCKS response.")
    public static let greeting = Data([5, 1, 0])
    public static let udpRequest = Data([5, 5, 0, 1, 0, 0, 0, 0, 0, 0])

    public static func tcpRequest(_ address: SOCKSAddress) throws -> Data {
        Data([5, 1, 0]) + (try address.encode())
    }

    public static func checkGreeting(_ data: Data) throws {
        guard data == Data([5, 0]) else { throw TunnelError("SOCKS negotiation failed.") }
    }

    public static func replyAddressSize(_ header: Data) throws -> Int? {
        let bytes = Array(header)
        guard bytes.count == 4, bytes[0] == 5, bytes[2] == 0 else { throw invalid }
        guard bytes[1] == 0 else { throw TunnelError("SOCKS rejected the request (\(bytes[1])).") }
        switch bytes[3] {
        case 1: return 6
        case 4: return 18
        case 3: return nil
        default: throw invalid
        }
    }

    public static func udpFrame(_ payload: Data, to destination: SOCKSAddress) throws -> Data {
        let address = try destination.encode()
        // The HEV length byte counts the length field and the address itself.
        guard payload.count <= 65507, address.count + 3 <= 255 else {
            throw TunnelError("UDP datagram exceeds the gateway frame limit.")
        }
        return u16(UInt16(payload.count)) + Data([UInt8(address.count + 3)]) + address + payload
    }

    public static func udpLengths(_ prefix: Data) throws -> (address: Int, payload: Int) {
        let bytes = Array(prefix)
        guard bytes.count == 3, bytes[2] >= 7 else { throw invalid }
        return (Int(bytes[2]) - 3, Int(readU16(bytes[0], bytes[1])))
    }

    static func u16(_ value: UInt16) -> Data {
        Data([UInt8(value >> 8), UInt8(value & 255)])
    }

    static func readU16(_ hi: UInt8, _ lo: UInt8) -> UInt16 { UInt16(hi) << 8 | UInt16(lo) }
}
