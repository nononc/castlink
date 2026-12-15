import CastLinkPorts
import XCTest

@testable import AppleNetworking

/// 这些是系统回调的先后，不用真网卡。`event` 在首次地址的合并窗口结束时、之后每次变化时问。
final class DNSSDAddressesTests: XCTestCase {
    private let id = ServiceInstanceID(name: "car", type: ServiceType("_EasyConn._tcp"))

    private func instance(_ addresses: [String], _ txt: [String: String] = [:]) -> ServiceInstance {
        ServiceInstance(id: id, addresses: addresses, port: 10930, txt: txt)
    }

    func testResolvedAndTXTAloneWaitForAnAddressAndAWithdrawalCanReturn() {
        var addresses = DNSSDAddresses()
        let txt = ["ip": "10.0.0.2"]
        XCTAssertNil(addresses.event(id: id, port: 10930, txt: txt))
        addresses.record("10.0.0.1", on: 4, added: true)
        addresses.record("10.0.0.1", on: 4, added: true)
        XCTAssertEqual(addresses.event(id: id, port: 10930, txt: txt), .appeared(instance(["10.0.0.1"], txt)))
        XCTAssertNil(addresses.event(id: id, port: 10930, txt: txt))
        addresses.record("10.0.0.1", on: 4, added: false)
        XCTAssertEqual(addresses.event(id: id, port: 10930, txt: txt), .disappeared(id))
        XCTAssertNil(addresses.event(id: id, port: 10930, txt: [:]))
        addresses.record("10.0.0.3", on: 4, added: true)
        XCTAssertEqual(addresses.event(id: id, port: 10930, txt: [:]), .appeared(instance(["10.0.0.3"])))
        XCTAssertEqual(addresses.withdraw(), .disappeared(id))
        XCTAssertNil(addresses.withdraw())
    }

    func testRemovingAnInterfaceKeepsTheOtherCopyOfTheAddressAndTheLatestTXT() {
        var addresses = DNSSDAddresses()
        for index: UInt32 in [1, 2] { addresses.record("10.0.0.1", on: index, added: true) }
        XCTAssertEqual(addresses.event(id: id, port: 10930, txt: [:]), .appeared(instance(["10.0.0.1"])))
        addresses.record("10.0.0.1", on: 1, added: false)
        XCTAssertNil(addresses.event(id: id, port: 10930, txt: [:]))
        let txt = ["x": "new"]
        XCTAssertEqual(addresses.event(id: id, port: 10930, txt: txt), .updated(instance(["10.0.0.1"], txt)))
        addresses.record("127.0.0.1", on: 3, added: true)
        addresses.record("10.0.0.2", on: 3, added: true)
        XCTAssertEqual(
            addresses.event(id: id, port: 10930, txt: txt),
            .updated(instance(["10.0.0.1", "10.0.0.2", "127.0.0.1"], txt)))
        addresses.removeInterface(3)
        XCTAssertEqual(addresses.event(id: id, port: 10930, txt: txt), .updated(instance(["10.0.0.1"], txt)))
        addresses.removeInterface(2)
        XCTAssertEqual(addresses.event(id: id, port: 10930, txt: txt), .disappeared(id))
    }

    func testLosingOneCopyDoesNotReorderTheSameSetOfAddresses() {
        var addresses = DNSSDAddresses()
        addresses.record("10.0.0.1", on: 1, added: true)
        addresses.record("10.0.0.2", on: 2, added: true)
        addresses.record("10.0.0.1", on: 2, added: true)
        XCTAssertEqual(
            addresses.event(id: id, port: 10930, txt: [:]), .appeared(instance(["10.0.0.1", "10.0.0.2"])))
        addresses.removeInterface(1)
        XCTAssertNil(addresses.event(id: id, port: 10930, txt: [:]), "第一地址没失效，不能无故换目标")
    }

    func testAnAddressLostBeforeTheFirstReportHasNothingToWithdraw() {
        var addresses = DNSSDAddresses()
        addresses.record("10.0.0.1", on: 4, added: true)
        addresses.record("10.0.0.1", on: 4, added: false)
        XCTAssertNil(addresses.event(id: id, port: 10930, txt: [:]))
        XCTAssertNil(addresses.withdraw())
    }
}
