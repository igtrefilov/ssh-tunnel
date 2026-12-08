import Foundation
import XCTest
@testable import TunnelCore

final class CoreTests: XCTestCase {
    func testAppSelection() {
        let policy = RoutePolicy(applications: ["com.example.Browser", "net.example.chat"])
        XCTAssertTrue(policy.routes("com.example.Browser"))
        XCTAssertTrue(policy.routes("com.example.Browser.Helper.Renderer"))
        XCTAssertFalse(policy.routes("com.example.Browser2"))
        XCTAssertFalse(policy.routes(""))
        XCTAssertFalse(policy.routes("net.example.other"))
        XCTAssertFalse(RoutePolicy.validIdentifier("first\nsecond"))
    }

    func testSOCKSAddresses() throws {
        for host in ["127.0.0.1", "::1", "2001:db8::1", "example.com"] {
            let address = SOCKSAddress(host: host, port: 443)
            XCTAssertEqual(try SOCKSAddress.decode(address.encode()), address)
        }
        let target = SOCKSAddress(host: "127.0.0.1", port: 8080)
        XCTAssertEqual(try SOCKS.tcpRequest(target), Data([5, 1, 0, 1, 127, 0, 0, 1, 31, 144]))
        XCTAssertThrowsError(try SOCKSAddress(host: "fe80::1%en0", port: 80).encode())
    }

    func testUDPEncodingAndLimits() throws {
        let target = SOCKSAddress(host: "127.0.0.1", port: 8080)
        XCTAssertEqual(try SOCKS.udpFrame(Data([9, 8]), to: target),
                       Data([0, 2, 10, 1, 127, 0, 0, 1, 31, 144, 9, 8]))
        let lengths = try SOCKS.udpLengths(Data([0, 2, 10]))
        XCTAssertEqual(lengths.address, 7)
        XCTAssertEqual(lengths.payload, 2)
        XCTAssertThrowsError(try SOCKS.udpLengths(Data([0, 2, 0])))
        XCTAssertThrowsError(try SOCKS.udpFrame(Data(repeating: 0, count: 65508), to: target))
        XCTAssertThrowsError(try SOCKS.udpFrame(Data(), to: SOCKSAddress(
            host: String(repeating: "a", count: 250), port: 80)))
    }

    func testSOCKSReplyValidation() throws {
        try SOCKS.checkGreeting(Data([5, 0]))
        XCTAssertThrowsError(try SOCKS.checkGreeting(Data([5, 255])))
        XCTAssertNil(try SOCKS.replyAddressSize(Data([5, 0, 0, 3])))
        XCTAssertEqual(try SOCKS.replyAddressSize(Data([5, 0, 0, 4])), 18)
        XCTAssertThrowsError(try SOCKS.replyAddressSize(Data([5, 2, 0, 1])))
        XCTAssertThrowsError(try SOCKSAddress.decode(Data([1, 127, 0, 0])))
    }

    func testIndependentHostKeyPins() throws {
        var profile = Profile()
        let raw = Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data(repeating: 0, count: 36)
        let key = "ssh-ed25519 " + raw.base64EncodedString()
        profile.gateways[0].hostKey = key
        profile.gateways[0].host = "example.com"
        profile.gateways[0].identity = "/tmp/key name"
        profile.applications = ["com.example.Browser"]
        profile.useJump = true
        profile.jump = profile.gateways[0]
        profile.jump.host = "jump.example.com"
        let files = try OpenSSH.files(profile: profile, directory: URL(fileURLWithPath: "/tmp/example"))
        XCTAssertTrue(files.config.contains("ProxyJump tunnel-jump"))
        XCTAssertTrue(files.config.contains("LocalForward \"/tmp/example/s\" 127.0.0.1:1080"))
        XCTAssertTrue(files.config.contains("HostKeyAlias tunnel-gateway"))
        XCTAssertTrue(files.config.contains("HostKeyAlias tunnel-jump"))
        XCTAssertTrue(files.config.contains("IdentityFile \"/tmp/key name\""))
        XCTAssertTrue(files.hosts.contains("tunnel-jump " + key))
        XCTAssertTrue(files.hosts.contains("tunnel-gateway " + key))
    }

    func testConfigRejectsInjectionAndInvalidPaths() {
        XCTAssertThrowsError(try OpenSSH.quote("/tmp/identity\nProxyCommand touch test"))
        XCTAssertThrowsError(try OpenSSH.quote("/tmp/%h"))
        XCTAssertThrowsError(try OpenSSH.quote("/tmp/${HOME}"))
        XCTAssertThrowsError(try OpenSSH.quote("/tmp/\"identity"))
        XCTAssertThrowsError(try OpenSSH.quote("relative", absolutePath: true))
        var host = SSHHost()
        host.host = "example.com -o option"
        XCTAssertThrowsError(try host.validate("test"))
    }
}
