import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 每台接收端在握手里报的蓝牙地址的存法：按接收端各记各的，只存键和那个地址，和用过的车机一样多（32 台）；
/// 删掉这台车机时一起删。
final class ReceiverBluetoothStoreTests: XCTestCase {
    private static func peer(_ identity: String?, id: String = "10.0.0.8:10930") -> DiscoveredPeer {
        DiscoveredPeer(id: id, name: "车机", sinkID: SinkID("easyconn"), identity: identity)
    }

    func testAReceiverThatNeverReportedHasNoAddress() {
        let store = ReceiverBluetoothStore(store: InMemoryKeyValueStore())
        XCTAssertNil(store.address(of: Self.peer("HU-1")))
        XCTAssertFalse(store.contains("easyconn|HU-1"))
    }

    func testWhatAReceiverReportedIsReadBackAndSurvivesANewStore() {
        let backing = InMemoryKeyValueStore()
        let store = ReceiverBluetoothStore(store: backing)
        XCTAssertTrue(store.remember("AA:BB:CC:DD:EE:01", of: Self.peer("HU-1")))
        XCTAssertTrue(store.remember("AA:BB:CC:DD:EE:02", of: Self.peer("HU-2")))
        XCTAssertEqual(store.address(of: Self.peer("HU-1")), "AA:BB:CC:DD:EE:01")
        XCTAssertEqual(store.address(of: Self.peer("HU-2")), "AA:BB:CC:DD:EE:02")
        XCTAssertNil(store.address(of: Self.peer("HU-3")), "各记各的")
        // 地址变了还是它：认的是身份。
        XCTAssertEqual(
            store.address(of: Self.peer("HU-1", id: "192.168.43.1:10930")), "AA:BB:CC:DD:EE:01")
        XCTAssertEqual(
            ReceiverBluetoothStore(store: backing).address(of: Self.peer("HU-1")), "AA:BB:CC:DD:EE:01")
        XCTAssertTrue(store.contains("easyconn|HU-1"))
    }

    /// 和记着的一样：不写存储，也不往前挪。换了地址：记下新的，挪到最前。存下来的只有键和地址。
    func testReportingTheSameAgainChangesNothingAndANewAddressReplacesTheOld() throws {
        let backing = InMemoryKeyValueStore()
        let store = ReceiverBluetoothStore(store: backing)
        store.remember("AA:BB:CC:DD:EE:01", of: Self.peer("HU-1"))
        store.remember("AA:BB:CC:DD:EE:02", of: Self.peer("HU-2"))
        let before = try XCTUnwrap(backing.data(forKey: ReceiverBluetoothStore.key))

        XCTAssertFalse(store.remember("AA:BB:CC:DD:EE:01", of: Self.peer("HU-1")))
        XCTAssertEqual(backing.data(forKey: ReceiverBluetoothStore.key), before)

        XCTAssertTrue(store.remember("AA:BB:CC:DD:EE:09", of: Self.peer("HU-1")))
        XCTAssertEqual(store.address(of: Self.peer("HU-1")), "AA:BB:CC:DD:EE:09")
        let stored = try XCTUnwrap(backing.data(forKey: ReceiverBluetoothStore.key))
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [[String: Any]])
        XCTAssertEqual(rows.map { $0.keys.sorted() }, [["address", "receiver"], ["address", "receiver"]])
        XCTAssertEqual(rows.map { $0["receiver"] as? String }, ["easyconn|HU-1", "easyconn|HU-2"])
    }

    func testOnlyTheMostRecentReceiversAreKept() {
        let limit = ReceiverBluetoothStore.maxEntries
        XCTAssertEqual(limit, RememberedCars.limit, "和用过的车机一样多")
        let store = ReceiverBluetoothStore(store: InMemoryKeyValueStore())
        for index in 1...(limit + 1) { store.remember("AA:BB:CC:DD:EE:01", of: Self.peer("HU-\(index)")) }
        XCTAssertNil(store.address(of: Self.peer("HU-1")), "最早的那一台挤掉了")
        XCTAssertNotNil(store.address(of: Self.peer("HU-2")))
        XCTAssertNotNil(store.address(of: Self.peer("HU-\(limit + 1)")))
    }

    /// 删掉一台：只删它的，别的还在；删到一台不剩时那个键也不留。
    func testRemovingOneReceiverLeavesTheOthersAndAnEmptyRecordIsDropped() {
        let backing = InMemoryKeyValueStore()
        let store = ReceiverBluetoothStore(store: backing)
        store.remember("AA:BB:CC:DD:EE:01", of: Self.peer("HU-1"))
        store.remember("AA:BB:CC:DD:EE:02", of: Self.peer("HU-2"))
        store.remove(for: "easyconn|HU-1")
        XCTAssertNil(store.address(of: Self.peer("HU-1")))
        XCTAssertEqual(store.address(of: Self.peer("HU-2")), "AA:BB:CC:DD:EE:02")
        store.remove(for: "easyconn|HU-2")
        XCTAssertNil(backing.data(forKey: ReceiverBluetoothStore.key), "一台不剩：键也不留")
    }

    /// 手机这一头看到的（开投那一刻手机正用着的蓝牙音频设备）比接收端自己报的可信——那是手机真在用的那一台：
    /// 记了它之后，接收端报的不盖它；它盖得了接收端报的。存下来的多一项「谁给的」，接收端报的那几条照旧只有
    /// 键和地址。
    func testWhatThePhoneIsUsingOutranksWhatTheReceiverReports() throws {
        let backing = InMemoryKeyValueStore()
        let store = ReceiverBluetoothStore(store: backing)
        XCTAssertTrue(store.remember("AA:BB:CC:DD:EE:01", of: Self.peer("HU-1")))
        XCTAssertTrue(store.remember("AA:BB:CC:DD:EE:02", of: Self.peer("HU-2")))

        XCTAssertTrue(store.remember("AA:BB:CC:DD:EE:09", of: Self.peer("HU-1"), from: .phone))
        XCTAssertEqual(store.address(of: Self.peer("HU-1")), "AA:BB:CC:DD:EE:09", "盖得了接收端报的")
        XCTAssertFalse(store.remember("AA:BB:CC:DD:EE:01", of: Self.peer("HU-1")), "接收端报的不盖手机看到的")
        XCTAssertEqual(store.address(of: Self.peer("HU-1")), "AA:BB:CC:DD:EE:09")
        XCTAssertFalse(store.remember("AA:BB:CC:DD:EE:09", of: Self.peer("HU-1"), from: .phone), "一样：没变")
        XCTAssertTrue(store.remember("AA:BB:CC:DD:EE:0A", of: Self.peer("HU-1"), from: .phone))
        XCTAssertEqual(
            ReceiverBluetoothStore(store: backing).address(of: Self.peer("HU-1")), "AA:BB:CC:DD:EE:0A")
        XCTAssertFalse(
            ReceiverBluetoothStore(store: backing).remember("AA:BB:CC:DD:EE:01", of: Self.peer("HU-1")),
            "谁给的跟着存下来了：换一个库对象照样不盖")

        // 接收端报的和手机看到的是同一个地址：算手机看到的（之后接收端改口也不盖）。
        XCTAssertFalse(store.remember("AA:BB:CC:DD:EE:02", of: Self.peer("HU-2"), from: .phone), "地址没变")
        XCTAssertFalse(store.remember("AA:BB:CC:DD:EE:03", of: Self.peer("HU-2")))
        XCTAssertEqual(store.address(of: Self.peer("HU-2")), "AA:BB:CC:DD:EE:02")

        let stored = try XCTUnwrap(backing.data(forKey: ReceiverBluetoothStore.key))
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [[String: Any]])
        XCTAssertEqual(Set(rows.compactMap { $0["source"] as? String }), ["phone"])
        XCTAssertEqual(rows.count, 2)

        // 旧存档里没有「谁给的」：当接收端报的，手机看到的盖得了它。
        let legacy = InMemoryKeyValueStore([
            ReceiverBluetoothStore.key: Data(
                #"[{"receiver":"easyconn|HU-1","address":"AA:BB:CC:DD:EE:01"}]"#.utf8)
        ])
        let old = ReceiverBluetoothStore(store: legacy)
        XCTAssertEqual(old.address(of: Self.peer("HU-1")), "AA:BB:CC:DD:EE:01")
        XCTAssertTrue(old.remember("AA:BB:CC:DD:EE:05", of: Self.peer("HU-1")), "接收端报的照旧互相盖")
        XCTAssertTrue(old.remember("AA:BB:CC:DD:EE:09", of: Self.peer("HU-1"), from: .phone))
    }

    /// 系统给蓝牙音频设备那个端口的标识里带着它的地址（前十七个字符），后面跟一截说是蓝牙音乐还是蓝牙通话。
    /// 不是这个样子的（扬声器、有线耳机、低功耗蓝牙设备给的是一串编号）一律不认；占位的地址也不认。
    func testThePortIdentifierOfABluetoothAudioDeviceGivesItsAddress() {
        XCTAssertEqual(BluetoothAudioPort.address(fromUID: "AA:BB:CC:DD:EE:01-tacl"), "AA:BB:CC:DD:EE:01")
        XCTAssertEqual(BluetoothAudioPort.address(fromUID: "aa:bb:cc:dd:ee:0f-tsco"), "AA:BB:CC:DD:EE:0F")
        XCTAssertEqual(BluetoothAudioPort.address(fromUID: "AA:BB:CC:DD:EE:01"), "AA:BB:CC:DD:EE:01")
        XCTAssertEqual(BluetoothAudioPort.address(fromUID: "AA:BB:CC:DD:EE:01-"), "AA:BB:CC:DD:EE:01")
        for odd in [
            "", "Speaker", "Built-In Speaker", "Wired Headphones", "AA:BB:CC:DD:EE-tacl",
            "AA:BB:CC:DD:EE:0G-tacl", "AA:BB:CC:DD:EE:01tacl", "AA:BB:CC:DD:EE:011-tacl",
            "AA-BB-CC-DD-EE-01-tacl", "AABBCCDDEE01-tacl", "0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8F9",
            "00:00:00:00:00:00-tacl", "FF:FF:FF:FF:FF:FF-tsco", "ff:ff:ff:ff:ff:ff-tsco",
            "ＡＡ:BB:CC:DD:EE:01-tacl", " AA:BB:CC:DD:EE:01-tacl", "AA:BB:CC:DD:EE:01\n-tacl",
            "AA:BB:CC:DD:EE:０１-tacl", "éé:éé:éé:éé:éé:éé-tacl",
        ] {
            XCTAssertNil(BluetoothAudioPort.address(fromUID: odd), odd)
        }
    }

    /// 随便摆的串：不崩；认出来的一定是六段两位大写十六进制。
    func testThePortIdentifierParserNeverCrashesOnArbitraryStrings() {
        var seed: UInt64 = 0x5EED_CAFE
        func next() -> UInt64 {
            seed &+= 0x9E37_79B9_7F4A_7C15
            var z = seed
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        let pieces = [
            "A", "f", "0", "9", ":", "-", "t", "a", "c", "l", "s", "o", "é", "０", " ", "\n", "G", "🚗",
        ]
        var accepted = 0
        for round in 0..<5_000 {
            let tail = (0..<Int(next() % 26)).map { _ in pieces[Int(next() % UInt64(pieces.count))] }.joined()
            // 四回里有一回前面是一个规矩的地址：后面跟什么决定认不认。
            let text = round % 4 == 0 ? "aA:bb:0f:99:Af:0A" + tail : tail
            guard let address = BluetoothAudioPort.address(fromUID: text) else { continue }
            accepted += 1
            let groups = address.split(separator: ":", omittingEmptySubsequences: false)
            XCTAssertEqual(groups.count, 6, text)
            XCTAssertTrue(
                groups.allSatisfy { $0.count == 2 && $0.allSatisfy { "0123456789ABCDEF".contains($0) } },
                text)
            XCTAssertTrue(text.utf8.count == 17 || Array(text.utf8)[17] == UInt8(ascii: "-"), text)
        }
        XCTAssertGreaterThan(accepted, 20, "前面规矩、后面是空的或以 - 起头的那些认得出")
    }

    /// 没有稳定身份的接收端（蓝牙里刚听到、带着热点去连的那一行；手填的地址）名下不记蓝牙地址，也查不到：这样的
    /// 同一种协议共用一把键（`ReceiverInterfaceSize.key`），记了就是把这一台车机的地址留给下一台没有身份的——
    /// 新车头一回开投、手机的声音又不在蓝牙上时，报出去的是上一台的；而且删掉这台车机时删的是它认出身份之后
    /// 的那把键，这一条删不掉。
    func testNothingIsKeptOrFoundForAReceiverWithoutAnIdentity() {
        let backing = InMemoryKeyValueStore()
        let store = ReceiverBluetoothStore(store: backing)
        let firstCar = DiscoveredPeer(
            id: "bluetooth", name: "甲车", sinkID: SinkID("easyconn"), origin: .bluetooth)
        let nextCar = DiscoveredPeer(
            id: "bluetooth", name: "乙车", sinkID: SinkID("easyconn"), origin: .bluetooth)

        XCTAssertFalse(store.remember("AA:BB:CC:DD:EE:01", of: firstCar, from: .phone), "没记")
        XCTAssertFalse(store.remember("AA:BB:CC:DD:EE:01", of: Self.peer(nil)), "接收端自己报的也一样")
        XCTAssertNil(store.address(of: firstCar))
        XCTAssertNil(store.address(of: nextCar), "下一台没有身份的拿不到上一台的地址")
        XCTAssertFalse(store.contains("easyconn|"))
        XCTAssertNil(backing.data(forKey: ReceiverBluetoothStore.key), "什么都没写")
    }

    /// 以前的版本在共用的那把键下面记过一条的：读的时候不算数，下一次写存储时一并丢掉。
    func testAnAddressOnceKeptUnderTheSharedKeyIsIgnoredAndDroppedAtTheNextWrite() throws {
        let backing = InMemoryKeyValueStore()
        backing.set(
            Data(#"[{"receiver":"easyconn|","address":"AA:BB:CC:DD:EE:01","source":"phone"}]"#.utf8),
            forKey: ReceiverBluetoothStore.key)
        let store = ReceiverBluetoothStore(store: backing)

        XCTAssertNil(store.address(of: Self.peer(nil)))
        XCTAssertFalse(store.contains("easyconn|"))

        XCTAssertTrue(store.remember("AA:BB:CC:DD:EE:02", of: Self.peer("HU-2")))
        let stored = try XCTUnwrap(backing.data(forKey: ReceiverBluetoothStore.key))
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["receiver"] as? String }, ["easyconn|HU-2"])
    }

    /// 存档读不出来就当没有；之后照常能记。
    func testACorruptRecordIsTreatedAsEmpty() {
        let backing = InMemoryKeyValueStore([ReceiverBluetoothStore.key: Data("不是 JSON".utf8)])
        let store = ReceiverBluetoothStore(store: backing)
        XCTAssertNil(store.address(of: Self.peer("HU-1")))
        XCTAssertTrue(store.remember("AA:BB:CC:DD:EE:01", of: Self.peer("HU-1")))
        XCTAssertEqual(store.address(of: Self.peer("HU-1")), "AA:BB:CC:DD:EE:01")
    }
}
