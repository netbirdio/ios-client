import NetworkExtension
import XCTest
@testable import NetBird

final class InterfaceRouteTests: XCTestCase {
    private func ipv4Settings(interfaceIP: String) throws -> NEIPv4Settings {
        // Outside the extension there is no provider, so nothing is handed to the OS.
        let manager = PacketTunnelProviderSettingsManager(with: PacketTunnelProvider())
        manager.setInterfaceIP(interfaceIP: interfaceIP, interfaceIPv6: nil)
        return try XCTUnwrap(manager.createTunnelSettingsLocked()?.ipv4Settings)
    }

    func testInterfaceRouteIsTheNetworkOfTheAddress() throws {
        let cases = [
            ("100.73.10.13/16", "100.73.0.0", "255.255.0.0"),
            ("100.73.200.13/20", "100.73.192.0", "255.255.240.0"),
            ("100.73.10.13/32", "100.73.10.13", "255.255.255.255"),
        ]
        for (interfaceIP, network, mask) in cases {
            let routes = try ipv4Settings(interfaceIP: interfaceIP).includedRoutes
            XCTAssertEqual(routes?.map(\.destinationAddress), [network], interfaceIP)
            XCTAssertEqual(routes?.map(\.destinationSubnetMask), [mask], interfaceIP)
        }
    }

    func testInterfaceKeepsItsOwnAddress() throws {
        let settings = try ipv4Settings(interfaceIP: "100.73.10.13/16")
        XCTAssertEqual(settings.addresses, ["100.73.10.13"])
        XCTAssertEqual(settings.subnetMasks, ["255.255.0.0"])
    }
}
