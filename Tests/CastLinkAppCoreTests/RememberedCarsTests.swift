import CastLinkCore
import CastLinkPorts
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 「用过的车机」那张表的存法：最近用的在前，最多留 `RememberedCars.limit` 台，挤掉了谁说得出来。
final class RememberedCarsTests: XCTestCase {
    private static let easyConn = SinkID("easyconn.reverse")

    private static func peer(
        _ identity: String?, name: String = "试驾车", at endpoint: String = "192.168.43.1:10930"
    )
        -> DiscoveredPeer
    {
        DiscoveredPeer(id: endpoint, name: name, sinkID: easyConn, identity: identity)
    }

    private static func time(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: 1_800_000_000 + seconds)
    }

    /// 投出过画面的车机记进表里：协议、身份、名字、那一刻、那一次的端点。再用一次，挪到最前，名字、时刻、
    /// 端点都换成新的；表里还是一项。
    func testUsingACarPutsItFirstWithItsLatestNameTimeAndEndpoint() throws {
        let cars = RememberedCars(store: InMemoryKeyValueStore())
        XCTAssertEqual(cars.all(), [])
        XCTAssertEqual(cars.used(Self.peer("HU-1", name: "一号"), at: Self.time(10)), [])
        XCTAssertEqual(cars.used(Self.peer("HU-2", name: "二号"), at: Self.time(20)), [])
        XCTAssertEqual(cars.all().map(\.identity), ["HU-2", "HU-1"], "最近用的在前")

        let moved = Self.peer("HU-1", name: "一号（改名）", at: "192.168.43.7:10930")
        XCTAssertEqual(cars.used(moved, at: Self.time(30)), [])
        let first = try XCTUnwrap(cars.all().first)
        XCTAssertEqual(
            first,
            RememberedCar(
                sinkID: "easyconn.reverse", identity: "HU-1", name: "一号（改名）", lastUsedAt: Self.time(30),
                endpoint: "192.168.43.7:10930"))
        XCTAssertEqual(first.key, "easyconn.reverse|HU-1", "键就是名下存东西用的那一个")
        XCTAssertTrue(first.matches(moved))
        XCTAssertEqual(cars.all().count, 2, "还是一项，不是多一项")
    }

    /// 没有稳定身份的记不了（下次认不出来）：返回 nil，表不动。
    func testACarWithoutAStableIdentityIsNotRemembered() {
        let cars = RememberedCars(store: InMemoryKeyValueStore())
        XCTAssertNil(cars.used(Self.peer(nil), at: Self.time(0)))
        XCTAssertEqual(cars.all(), [])
    }

    /// 表满了再记一台：最久没用的那一台被挤掉，而且说得出是谁——叫的人要把它名下存的东西一起清。
    func testBeyondTheLimitTheLeastRecentlyUsedIsPushedOutAndNamed() throws {
        XCTAssertEqual(RememberedCars.limit, 32)
        let cars = RememberedCars(store: InMemoryKeyValueStore())
        for index in 1...RememberedCars.limit {
            XCTAssertEqual(cars.used(Self.peer("HU-\(index)"), at: Self.time(Double(index))), [], "\(index)")
        }
        // 最早的那一台刚又用过：被挤掉的该是第二早的。
        XCTAssertEqual(cars.used(Self.peer("HU-1"), at: Self.time(100)), [])
        let pushedOut = try XCTUnwrap(cars.used(Self.peer("HU-33"), at: Self.time(200)))
        XCTAssertEqual(pushedOut.map(\.identity), ["HU-2"])
        XCTAssertEqual(cars.all().count, RememberedCars.limit)
        XCTAssertEqual(cars.all().first?.identity, "HU-33")
        XCTAssertFalse(cars.all().contains { $0.identity == "HU-2" })
        XCTAssertTrue(cars.all().contains { $0.identity == "HU-1" })
    }

    /// 刚给它存了热点、还没投成过的：补一台没有时刻的，排在最前；已经记着的不动。
    func testAdoptingPutsACarWithoutATimeFirstAndLeavesKnownCarsAlone() {
        let cars = RememberedCars(store: InMemoryKeyValueStore())
        cars.used(Self.peer("HU-1", name: "一号"), at: Self.time(10))
        XCTAssertEqual(
            cars.adopt(sinkID: "easyconn.reverse", identity: "HU-NEW", name: "", endpoint: nil), [])
        XCTAssertEqual(cars.all().map(\.identity), ["HU-NEW", "HU-1"])
        XCTAssertNil(cars.all().first?.lastUsedAt, "没投成过：没有时刻")
        XCTAssertEqual(cars.all().first?.name, "")

        XCTAssertNil(cars.adopt(sinkID: "easyconn.reverse", identity: "HU-1", name: "别的名字"), "已经记着：不动")
        XCTAssertEqual(cars.all().last?.name, "一号")
        XCTAssertEqual(cars.all().last?.lastUsedAt, Self.time(10))
    }

    /// 表满时补一台：挤掉排在最后的（最久没碰的）那一台，说出来由叫的人把它名下的东西删掉。
    func testAdoptingIntoAFullTablePushesOutTheLeastRecentlyTouched() {
        let cars = RememberedCars(store: InMemoryKeyValueStore())
        for index in 1...RememberedCars.limit {
            cars.used(Self.peer("HU-\(index)"), at: Self.time(Double(index)))
        }
        let pushedOut = cars.adopt(
            sinkID: "easyconn.reverse", identity: "HU-NEW", name: "新车", endpoint: "192.168.9.1:10930")
        XCTAssertEqual(pushedOut?.map(\.identity), ["HU-1"], "挤掉最久没碰的那一台")
        XCTAssertEqual(cars.all().first?.identity, "HU-NEW")
        XCTAssertEqual(cars.all().first?.endpoint, "192.168.9.1:10930")
        XCTAssertEqual(cars.all().count, RememberedCars.limit)
    }

    /// 忘掉一台：只没它；本来就没记着的说没有。全忘光之后存储里那个键也没了。
    func testForgettingRemovesOnlyThatCar() {
        let backing = InMemoryKeyValueStore()
        let cars = RememberedCars(store: backing)
        cars.used(Self.peer("HU-1"), at: Self.time(10))
        cars.used(Self.peer("HU-2"), at: Self.time(20))
        XCTAssertTrue(cars.forget(key: "easyconn.reverse|HU-1"))
        XCTAssertEqual(cars.all().map(\.identity), ["HU-2"])
        XCTAssertFalse(cars.forget(key: "easyconn.reverse|HU-1"))
        XCTAssertTrue(cars.forget(key: "easyconn.reverse|HU-2"))
        XCTAssertNil(backing.data(forKey: RememberedCars.key))
    }

    /// 存在键值存储里：换一个实例读得回来；存档读不懂就当没有。
    func testWhatIsRememberedSurvivesANewInstanceAndGarbageReadsAsNothing() {
        let backing = InMemoryKeyValueStore()
        RememberedCars(store: backing).used(Self.peer("HU-1", name: "一号"), at: Self.time(10))
        XCTAssertEqual(RememberedCars(store: backing).all().map(\.name), ["一号"])
        backing.set(Data("不是这张表".utf8), forKey: RememberedCars.key)
        XCTAssertEqual(RememberedCars(store: backing).all(), [])
    }

    // MARK: 握手里报的编号和它的身份对上过

    /// 这台车机在握手里报的编号就是它的身份（对上过）：记在它那一项上。之后再用一次、那一次没对（握手里没报）
    /// 不把它抹掉——对上过就是对上过。别的车机不跟着算。
    func testThatACarSaidItsOwnIdentityInTheHandshakeIsKeptOnceSeen() throws {
        let cars = RememberedCars(store: InMemoryKeyValueStore())
        cars.used(Self.peer("HU-1"), at: Self.time(10))
        cars.used(Self.peer("HU-2"), at: Self.time(20))
        XCTAssertEqual(cars.all().map(\.identityHeardInHandshake), [nil, nil], "没对过的不知道")

        cars.used(Self.peer("HU-1"), at: Self.time(30), identityHeardInHandshake: true)
        XCTAssertEqual(cars.all().map(\.identity), ["HU-1", "HU-2"])
        XCTAssertEqual(cars.all().map(\.identityHeardInHandshake), [true, nil])

        cars.used(Self.peer("HU-1", name: "改了名"), at: Self.time(40))
        let again = try XCTUnwrap(cars.all().first)
        XCTAssertEqual(again.name, "改了名")
        XCTAssertEqual(again.identityHeardInHandshake, true, "之后那一次握手里没报：对上过的照旧算")
    }

    /// 已经在表里的那一台，投着的当中才对上的（重连的那条会话才报编号）：当场记上，不挪位置、别的不动。
    /// 不在表里的记不了。
    func testACarAlreadyInTheTableCanBeMarkedWithoutBeingMoved() throws {
        let cars = RememberedCars(store: InMemoryKeyValueStore())
        cars.used(Self.peer("HU-1", name: "一号"), at: Self.time(10))
        cars.used(Self.peer("HU-2", name: "二号"), at: Self.time(20))

        XCTAssertTrue(cars.heardItsIdentityInHandshake(Self.peer("HU-1")))
        XCTAssertEqual(cars.all().map(\.identity), ["HU-2", "HU-1"], "不挪位置")
        let marked = try XCTUnwrap(cars.all().last)
        XCTAssertEqual(marked.identityHeardInHandshake, true)
        XCTAssertEqual(marked.name, "一号")
        XCTAssertEqual(marked.lastUsedAt, Self.time(10))
        XCTAssertFalse(cars.heardItsIdentityInHandshake(Self.peer("HU-1")), "已经记着：不再写")
        XCTAssertFalse(cars.heardItsIdentityInHandshake(Self.peer("HU-9")), "不在表里")
        XCTAssertFalse(cars.heardItsIdentityInHandshake(Self.peer(nil)), "没有身份")
    }

    /// 对上过的那一台只要还在表里就一直算：别的车机进进出出、它被挤到后面都不影响；被挤出表的那一台带着它
    /// 那一项原样交出去。
    func testTheMarkStaysWithTheCarAsOthersComeAndGo() throws {
        let cars = RememberedCars(store: InMemoryKeyValueStore())
        cars.used(Self.peer("HU-KEPT"), at: Self.time(0), identityHeardInHandshake: true)
        for index in 1..<RememberedCars.limit {
            cars.used(Self.peer("HU-\(index)"), at: Self.time(Double(index)))
        }
        XCTAssertEqual(cars.all().last?.identity, "HU-KEPT")
        XCTAssertEqual(cars.all().last?.identityHeardInHandshake, true)
        XCTAssertEqual(cars.all().filter { $0.identityHeardInHandshake == true }.count, 1, "别的车机不跟着算")

        let pushedOut = try XCTUnwrap(cars.used(Self.peer("HU-NEW"), at: Self.time(99)))
        XCTAssertEqual(pushedOut.map(\.identity), ["HU-KEPT"])
        XCTAssertEqual(pushedOut.first?.identityHeardInHandshake, true)
        XCTAssertFalse(cars.all().contains { $0.identityHeardInHandshake == true }, "挤出去了：表里没有对上过的了")
    }

    /// 忘掉再记：那一项跟着车机一起没了，重新记进来的是没对过的。给它补存热点（`adopt`）不动那一项。
    func testForgettingACarForgetsTheMarkAndAdoptingLeavesItAlone() {
        let cars = RememberedCars(store: InMemoryKeyValueStore())
        cars.used(Self.peer("HU-1"), at: Self.time(10), identityHeardInHandshake: true)
        XCTAssertNil(
            cars.adopt(sinkID: "easyconn.reverse", identity: "HU-1", name: "换了名"), "已经记着：补存不动它")
        XCTAssertEqual(cars.all().first?.identityHeardInHandshake, true)

        XCTAssertTrue(cars.forget(key: "easyconn.reverse|HU-1"))
        cars.used(Self.peer("HU-1"), at: Self.time(20))
        XCTAssertNil(cars.all().first?.identityHeardInHandshake, "删了再记：不算对上过")
        cars.adopt(sinkID: "easyconn.reverse", identity: "HU-2", name: "只存了热点")
        XCTAssertNil(cars.all().first?.identityHeardInHandshake)
    }

    /// 存下来的样子：没对过的那一项里没有这个键（之前的版本读它时本来就没有）；对上过的写成 true。存成 false
    /// 的、表里多出不认得的键的，照样读得出来——false 当没对过，之后对上了照常记。
    func testHowTheMarkIsStoredAndWhatElseStillReads() throws {
        let backing = InMemoryKeyValueStore()
        let cars = RememberedCars(store: backing)
        cars.used(Self.peer("HU-1"), at: Self.time(10))
        var stored = String(decoding: try XCTUnwrap(backing.data(forKey: RememberedCars.key)), as: UTF8.self)
        XCTAssertFalse(stored.contains("identityHeardInHandshake"), stored)
        cars.used(Self.peer("HU-1"), at: Self.time(20), identityHeardInHandshake: true)
        stored = String(decoding: try XCTUnwrap(backing.data(forKey: RememberedCars.key)), as: UTF8.self)
        XCTAssertTrue(stored.contains("\"identityHeardInHandshake\":true"), stored)

        let other = """
            [{"sinkID":"easyconn.reverse","identity":"HU-9","name":"九号","identityHeardInHandshake":false,
              "somethingNewer":{"a":1}}]
            """
        backing.set(Data(other.utf8), forKey: RememberedCars.key)
        XCTAssertEqual(cars.all().map(\.name), ["九号"])
        XCTAssertEqual(cars.all().first?.identityHeardInHandshake, false)
        XCTAssertTrue(cars.heardItsIdentityInHandshake(Self.peer("HU-9")), "false 是没对过：对上了照常记")
        XCTAssertEqual(cars.all().first?.identityHeardInHandshake, true)
    }

    /// 这一项是后加的：之前存下的表里没有它，照样读得出来（当成没对过），不是整张表读不懂。
    func testATableSavedBeforeThisWasKeptStillReads() throws {
        let backing = InMemoryKeyValueStore()
        let earlier = """
            [{"sinkID":"easyconn.reverse","identity":"HU-1","name":"一号","endpoint":"192.168.43.1:10930"}]
            """
        backing.set(Data(earlier.utf8), forKey: RememberedCars.key)
        let cars = RememberedCars(store: backing)
        XCTAssertEqual(cars.all().map(\.name), ["一号"])
        XCTAssertNil(cars.all().first?.identityHeardInHandshake)
    }
}
