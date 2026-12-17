import CastLinkCore
import Foundation
import XCTest

@testable import EasyConnProtocol

/// 车机能力信息（0x10010 JSON）的宽容解析。
final class EasyConnClientInfoTests: XCTestCase {

    func testParsesKnownFields() throws {
        let json = """
            {"HUID":"HU-1","HUName":"HeadUnit","uuid":"u-1","carBrand":"DemoBrand","carModel":"HeadUnit",
             "btName":"HeadUnit-BT","btAddress":"AA:BB:CC:DD:EE:FF","btPin":"0000",
             "screenType":1,"dpi":160,"sdkVersion":"1.2.3",
             "socketTimeoutPeriod":10,"socketTimeoutPeriodWifi":15,
             "supportHID":true,"supportScreenTouch":true,"supportMic":false,
             "supportSyncCorrectTime":false,"unknownFutureField":{"nested":1}}
            """
        let info = try EasyConnClientInfo.parse(Data(json.utf8))
        XCTAssertEqual(info.huid, "HU-1")
        XCTAssertEqual(info.huName, "HeadUnit")
        XCTAssertEqual(info.btAddress, "AA:BB:CC:DD:EE:FF")
        XCTAssertEqual(info.screenType, 1)
        XCTAssertEqual(info.dpi, 160)
        XCTAssertEqual(info.socketTimeoutPeriodWifi, 15)
        XCTAssertEqual(info.supportHID, true)
        XCTAssertEqual(info.supportMic, false)
        XCTAssertEqual(info.supportSyncCorrectTime, false, "车机说了「不要对时」和没说是两回事")
    }

    func testTolerantToMissingAndWrongTypes() throws {
        // 字段缺省/类型不符都按 nil 处理，不抛错。
        let info = try EasyConnClientInfo.parse(Data(#"{"HUID":7,"dpi":"high"}"#.utf8))
        XCTAssertNil(info.huid)
        XCTAssertNil(info.dpi)
        XCTAssertEqual(info, EasyConnClientInfo())
    }

    /// 车机报的蓝牙地址整理成报给手机用的样子（大写、冒号隔开）：别的写法（小写、连字符、不带分隔）认得；不是
    /// 一个地址的、明摆着是占位的（全零、全 F、安卓读不到真地址时给的 `02:00:00:00:00:00`）不算。
    func testTheBluetoothAddressIsNormalisedAndPlaceholdersAreNotAnAddress() {
        func address(_ reported: String?) -> String? {
            var info = EasyConnClientInfo()
            info.btAddress = reported
            return info.bluetoothAddress
        }
        XCTAssertEqual(address("AA:BB:CC:DD:EE:FF"), "AA:BB:CC:DD:EE:FF")
        XCTAssertEqual(address("aa:bb:cc:dd:ee:0f"), "AA:BB:CC:DD:EE:0F", "小写的改成大写")
        XCTAssertEqual(address("AA-BB-CC-DD-EE-FF"), "AA:BB:CC:DD:EE:FF", "连字符隔开的")
        XCTAssertEqual(address("aabbccddeeff"), "AA:BB:CC:DD:EE:FF", "不带分隔的")
        XCTAssertEqual(address(" AA:BB:CC:DD:EE:FF "), "AA:BB:CC:DD:EE:FF", "前后的空白不算")
        XCTAssertEqual(address("AA:BB:CC:DD:EE:FF\r\n"), "AA:BB:CC:DD:EE:FF", "末尾的换行也不算")
        XCTAssertNil(address(nil), "没报")
        XCTAssertNil(address(""))
        XCTAssertNil(address("AA:BB:CC:DD:EE"), "少一段")
        XCTAssertNil(address("AA:BB:CC:DD:EE:FF:00"), "多一段")
        XCTAssertNil(address("AA:BB:CC:DD:EE:GG"), "不是十六进制")
        XCTAssertNil(address("A:BB:CC:DD:EE:FF"), "一段不是两位")
        XCTAssertNil(address("AA:BB-CC:DD:EE:FF"), "两种分隔混着")
        XCTAssertNil(address("00:00:00:00:00:00"), "全零是占位")
        XCTAssertNil(address("FF:FF:FF:FF:FF:FF"), "全 F 是占位")
        XCTAssertNil(address("02:00:00:00:00:00"), "系统不给真地址时的占位")
        XCTAssertNil(address("unknown"))
    }

    /// 车机报来的是别人的话，写成什么样都得接得住：正好 12 个字节、可里面是多字节的字（字数不到 12），不能
    /// 照「两个字一段」去切——切到头外面就崩了。一律不算地址。
    func testABluetoothAddressOfTwelveBytesThatAreNotTwelveASCIICharactersIsRejectedWithoutCrashing() {
        func address(_ reported: String) -> String? {
            var info = EasyConnClientInfo()
            info.btAddress = reported
            return info.bluetoothAddress
        }
        for reported in ["€€ééé", "ééééé€€"[...].description, "€€€€", "éééééé", "ａａｂｂ"] {
            XCTAssertNil(address(reported), reported)
        }
        XCTAssertEqual("€€ééé".utf8.count, 12, "前提：十二个字节、五个字")
        XCTAssertNil(address("ＡＡ:ＢＢ:ＣＣ:ＤＤ:ＥＥ:ＦＦ"), "全角的十六进制字不算")
        XCTAssertNil(address("AA:BB:CC:DD:EE:Fé"), "一段里混着多字节的字")
    }

    /// 乱给一万串（字节是随便摆的：十六进制的字、分隔符、空白、多字节的字、控制字符混着来）：解析不崩；给得出
    /// 的一定是 `XX:XX:XX:XX:XX:XX`（大写十六进制），而且不是那三个占位地址。
    func testTheBluetoothAddressParserNeverCrashesAndOnlyYieldsWellFormedAddresses() {
        var random = SplitMix64(seed: 0x0C0F_FEE0_1234_5678)
        let pieces = [
            "0", "1", "9", "a", "f", "A", "F", "g", "G", ":", "-", " ", "\n", "\t", "é", "€", "Ａ", "\u{0}",
            "00", "FF", "02", "AB", "::", "--",
        ]
        let placeholders = ["00:00:00:00:00:00", "FF:FF:FF:FF:FF:FF", "02:00:00:00:00:00"]
        var accepted = 0
        for _ in 0..<10_000 {
            let count = Int(random.next() % 20)
            let reported = (0..<count).map { _ in pieces[Int(random.next() % UInt64(pieces.count))] }.joined()
            var info = EasyConnClientInfo()
            info.btAddress = reported
            guard let address = info.bluetoothAddress else { continue }
            accepted += 1
            let groups = address.split(separator: ":", omittingEmptySubsequences: false)
            XCTAssertEqual(groups.count, 6, reported)
            XCTAssertTrue(
                groups.allSatisfy { $0.count == 2 && $0.allSatisfy { "0123456789ABCDEF".contains($0) } },
                reported)
            XCTAssertFalse(placeholders.contains(address), reported)
        }
        // 随便摆的串里碰得出合规地址的极少；这里不看有几个，只看上面那几条。写得规矩的照样认得。
        var info = EasyConnClientInfo()
        info.btAddress = "ab:cd:ef:01:23:45"
        XCTAssertEqual(info.bluetoothAddress, "AB:CD:EF:01:23:45")
        _ = accepted
    }

    func testRejectsNonJSON() {
        XCTAssertThrowsError(try EasyConnClientInfo.parse(Data([0xFF, 0x00])))
        XCTAssertThrowsError(try EasyConnClientInfo.parse(Data("[1,2]".utf8)), "非字典抛错")
    }

    func testFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<1000 {
            let n = Int.random(in: 0...64, using: &rng)
            let data = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            _ = try? EasyConnClientInfo.parse(data)
        }
    }

    /// 会话里报的编号对着局域网上宣告的那个看一遍，只给结果。「abc」和它的摘要是公开的示例值。
    func testTheReportedIdentityIsCheckedAgainstTheAnnouncedOne() {
        typealias Check = EasyConnClientInfo.IdentityCheck
        let digest = "900150983cd24fb0d6963f7d28e17f72"
        var info = EasyConnClientInfo()
        XCTAssertEqual(info.identityCheck(against: digest), Check(verdict: .notReported))
        info.huid = ""
        XCTAssertEqual(info.identityCheck(against: digest), Check(verdict: .notReported), "空的算没报")
        info.huid = "abc"
        XCTAssertEqual(info.identityCheck(against: digest), Check(verdict: .same, reportedBytes: 3))
        XCTAssertEqual(info.identityCheck(against: nil), Check(verdict: .notAnnounced, reportedBytes: 3))
        XCTAssertEqual(info.identityCheck(against: ""), Check(verdict: .notAnnounced, reportedBytes: 3))
        XCTAssertEqual(
            info.identityCheck(against: digest.uppercased()),
            Check(
                verdict: .different, reportedBytes: 3, rawEqual: false, rawEqualIgnoringCase: false,
                digestEqualIgnoringCase: true), "只差大小写：不算一样，可看得出来")
        XCTAssertEqual(
            info.identityCheck(against: "abc"),
            Check(
                verdict: .different, reportedBytes: 3, rawEqual: true, rawEqualIgnoringCase: true,
                digestEqualIgnoringCase: false), "宣告的就是原文")
        XCTAssertEqual(
            info.identityCheck(against: "ABC"),
            Check(
                verdict: .different, reportedBytes: 3, rawEqual: false, rawEqualIgnoringCase: true,
                digestEqualIgnoringCase: false))
        XCTAssertEqual(
            info.identityCheck(against: "something-else"),
            Check(
                verdict: .different, reportedBytes: 3, rawEqual: false, rawEqualIgnoringCase: false,
                digestEqualIgnoringCase: false))
        info.huid = "车机"
        XCTAssertEqual(info.identityCheck(against: nil).reportedBytes, 6, "长度按字节数")
        XCTAssertEqual(Check.Verdict.notAnnounced.rawValue, "not_announced")
        XCTAssertEqual(Check.Verdict.notReported.rawValue, "not_reported")
    }
}

/// 用例里要的可重复的随机数（固定的种子，每次跑出来的串都一样）。
private struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
