import CastLinkPorts
import XCTest

@testable import Simulation

/// `RouteHint` 让连接按网卡类型/子网绑定，而不是硬编网卡名 `en0`
/// （iPhone 热点给车机常是 bridge100/ap1）。仿真层据此让「错网卡 → 连不上」可确定性复现。
final class RouteHintTests: XCTestCase {
    private let endpoint = TransportEndpoint("headunit:8080")

    func testDefaultConnectIgnoresRoute() async throws {
        // 既有调用（不带 route）等价于 .any，永远放行——保证现有路径零影响。
        let fabric = InMemoryFabric()
        _ = try fabric.listen(on: endpoint)
        let transport = try await fabric.connect(to: endpoint)
        await transport.close()
    }

    func testAnyHintConnectsRegardlessOfInterface() async throws {
        let fabric = InMemoryFabric()
        fabric.setInterface(.wifi, address: "192.168.43.10", for: endpoint)
        _ = try fabric.listen(on: endpoint)
        let transport = try await fabric.connect(to: endpoint, route: .any)
        await transport.close()
    }

    func testInterfaceMatchConnects() async throws {
        let fabric = InMemoryFabric()
        fabric.setInterface(.wifi, address: "192.168.43.10", for: endpoint)
        _ = try fabric.listen(on: endpoint)
        let transport = try await fabric.connect(to: endpoint, route: .interface(.wifi))
        await transport.close()
    }

    func testInterfaceMismatchRefused() async {
        let fabric = InMemoryFabric()
        fabric.setInterface(.wifi, address: "192.168.43.10", for: endpoint)
        _ = try? fabric.listen(on: endpoint)
        await assertRefused {
            try await fabric.connect(to: self.endpoint, route: .interface(.wiredEthernet))
        }
    }

    func testSubnetMatchConnects() async throws {
        let fabric = InMemoryFabric()
        fabric.setInterface(.wifi, address: "192.168.43.10", for: endpoint)
        _ = try fabric.listen(on: endpoint)
        let transport = try await fabric.connect(to: endpoint, route: .matchingSubnet("192.168.43.1"))
        await transport.close()
    }

    func testSubnetMismatchRefused() async {
        let fabric = InMemoryFabric()
        fabric.setInterface(.wifi, address: "192.168.43.10", for: endpoint)
        _ = try? fabric.listen(on: endpoint)
        await assertRefused {
            try await fabric.connect(to: self.endpoint, route: .matchingSubnet("10.0.0.1"))
        }
    }

    func testVirtualSubnetHonoursAnExplicitPrefixAndAChangedAddress() async throws {
        let fabric = InMemoryFabric()
        let car = TransportEndpoint("192.168.43.1:10930")
        let wifi = LocalAddress(interfaceName: "en0", address: "192.168.42.17", prefixLength: 23)
        fabric.setInterface(.wifi, address: wifi.address, prefixLength: 23, for: car)
        _ = try fabric.listen(on: car)
        let automatic = try await fabric.connect(to: car, route: .matchingSubnet("192.168.43.1"))
        await automatic.close()
        let pinned = try await fabric.connect(to: car, route: .localIPv4(wifi))
        XCTAssertEqual(pinned.localAddress, wifi.address)
        await pinned.close()
        fabric.setInterface(.wifi, address: "192.168.43.40", prefixLength: 28, for: car)
        await assertRefused { try await fabric.connect(to: car, route: .matchingSubnet("192.168.43.1")) }
        await assertRefused { try await fabric.connect(to: car, route: .localIPv4(wifi)) }
    }

    func testPersonalHotspotWinsWhenItIsTheOnlyDirectLocalRoute() {
        let bridge = LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)
        let other = [
            LocalAddress(interfaceName: "pdp_ip0", address: "172.20.10.2", prefixLength: 28),
            LocalAddress(interfaceName: "utun3", address: "172.20.10.4", prefixLength: 30),
        ]
        XCTAssertNil(LocalAddress.matching("172.20.10.5", among: other))
        XCTAssertEqual(LocalAddress.matching("172.20.10.5", among: other + [bridge]), bridge)
        XCTAssertNil(LocalAddress.matching("172.20.10.5", among: [bridge], on: "en0"))
    }

    func testAnAdapterWithoutBindingSupportCannotReportAnExactBindAsSuccessful() async throws {
        struct PlainConnector: TransportConnector {
            func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
                InMemoryTransport.pair().0
            }
        }
        let plain = PlainConnector()
        let wifi = LocalAddress(interfaceName: "en0", address: "192.168.43.10", prefixLength: 24)
        await assertRefused { try await plain.connect(to: self.endpoint, route: .localIPv4(wifi)) }
        let fallback = try await plain.connect(to: endpoint, route: .any)
        await fallback.close()
    }

    func testUnregisteredEndpointRefusesSpecificInterface() async {
        // 未登记接口信息时，带具体接口约束的连接无法确认 → 保守拒绝（.any 仍放行）。
        let fabric = InMemoryFabric()
        _ = try? fabric.listen(on: endpoint)
        await assertRefused {
            try await fabric.connect(to: self.endpoint, route: .interface(.wifi))
        }
    }

    private func assertRefused(
        _ body: () async throws -> any Transport, file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await body()
            XCTFail("应被拒", file: file, line: line)
        } catch let error as TransportError {
            XCTAssertEqual(error, .refused, file: file, line: line)
        } catch {
            XCTFail("应为 TransportError.refused，实际 \(error)", file: file, line: line)
        }
    }
}
