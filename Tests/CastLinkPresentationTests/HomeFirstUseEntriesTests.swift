import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPorts
import Simulation
import XCTest

@testable import CastLinkPresentation

/// 头一回用的时候首页上那几个入口要一起有、一起没有：车机清单、「添加车机」、手动连接、「扫描整个网段」。
///
/// 出过的事（16.4 的 Release 包，截图和展示层都对得上）：没有 MFi 证书时清单、「添加车机」、手动连接都不摆，
/// 首页只剩导入证书那一组——可下面还单独留着一个「扫描整个网段」。点了也投不了（没有证书），扫到的车机也
/// 没处列。没有本地网络权限时同理：扫不了。
final class HomeFirstUseEntriesTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private static let easyConn = SinkID("easyconn.reverse")
    private static let onTheCarsNetwork = LocalAddress(
        interfaceName: "en0", address: "192.168.43.65", prefixLength: 24)
    /// 组合根接了蓝牙、这会儿什么都没听到。
    private let quiet: BluetoothCarConnection? = .some(.none)

    /// 头一回用：一台车机都没发现、没用过哪一台、没在投，手机连着 Wi‑Fi，选定的协议扫得了。
    private func firstUse() async throws -> CastSnapshot {
        let world = try await DemoWorld.freeze(at: .failedUnreachable)
        var snapshot = await world.controller.snapshot
        snapshot.selectedReceiverProtocol = Self.easyConn
        snapshot.cars = []
        snapshot.receivers = ReceiverList()
        snapshot.lastEnding = nil
        snapshot.lastReceiver = nil
        snapshot.lastReceiverEndpoint = nil
        snapshot.localAddresses = [Self.onTheCarsNetwork]
        snapshot.scansForReceivers = true
        snapshot.receiverScan = nil
        return snapshot
    }

    /// 首页那几个入口此刻各有没有。
    private struct Entries: Equatable {
        var listsCars: Bool
        var addCar: Bool
        var manualConnection: Bool
        var scan: Bool
    }

    private func entries(_ snapshot: CastSnapshot, canImport: Bool = true) -> Entries {
        let home = chinese.castHome(
            snapshot, receiverProtocol: Self.easyConn, manualProtocols: [Self.easyConn], savedWiFi: [:],
            canImportCertificate: canImport)
        let cars = chinese.carsAtHome(quiet, name: nil, home: home, snapshot: snapshot, addsCars: true)
        return Entries(
            listsCars: home.lookingForCars, addCar: cars.addCar != nil,
            manualConnection: home.offersManualConnection, scan: cars.scan != nil)
    }

    private let all = Entries(listsCars: true, addCar: true, manualConnection: true, scan: true)
    private let none = Entries(listsCars: false, addCar: false, manualConnection: false, scan: false)

    /// 证书在（装在包里的、导入的）：四个入口都有。
    func testWithACertificateEveryEntryIsThere() async throws {
        var snapshot = try await firstUse()
        for identity in [AccessoryIdentityStatus.bundled, .imported(validFrom: nil, validUntil: nil)] {
            snapshot.accessoryIdentity = identity
            XCTAssertEqual(entries(snapshot), all, "\(identity)")
        }
        snapshot.accessoryIdentity = nil
        XCTAssertEqual(entries(snapshot), all, "组合根没接证书这件事的")
    }

    /// 没有证书（能导入的、不能导入的）：四个入口都没有——首页只有证书那一组。
    func testWithoutACertificateNoEntryIsThereNotEvenTheScanButton() async throws {
        var snapshot = try await firstUse()
        snapshot.accessoryIdentity = .missing
        XCTAssertEqual(entries(snapshot, canImport: true), none, "能导入")
        XCTAssertEqual(entries(snapshot, canImport: false), none, "没有导入的口子")

        // 正扫着的时候证书没了（少见）：进度和「停止扫描」也不单独留着。
        snapshot.receiverScan = .scanning(.wholeNetwork, tried: 16, total: 253)
        XCTAssertEqual(entries(snapshot), none, "正扫着")
    }

    /// 证书这一刻读不出来（设备刚重启还没解锁之类）：首页顶上说一句、给「重试」，车机照列——四个入口都有。
    func testWithACertificateThatCannotBeReadRightNowEveryEntryStays() async throws {
        var snapshot = try await firstUse()
        snapshot.accessoryIdentity = .unreadable
        XCTAssertEqual(entries(snapshot), all)
    }

    /// 没有本地网络权限：找不了车机，也扫不了——四个入口都没有，首页说的是去开权限。
    func testWithoutLocalNetworkPermissionNoEntryIsThere() async throws {
        var snapshot = try await firstUse()
        snapshot.accessoryIdentity = .bundled
        snapshot.receivers.discoveryEnded(for: Self.easyConn, error: ServiceDiscoveryError.permissionDenied)
        let home = chinese.castHome(snapshot, receiverProtocol: Self.easyConn, savedWiFi: [:])
        XCTAssertTrue(home.localNetworkDenied, "前提")
        XCTAssertEqual(entries(snapshot), none)
    }
}
