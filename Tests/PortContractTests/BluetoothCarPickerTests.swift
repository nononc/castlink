import CastLinkPorts
import Foundation
import XCTest

/// 听到好几台像车机的时候先连哪一台。
final class BluetoothCarPickerTests: XCTestCase {
    private let start = Instant(nanos: 1_000_000_000)

    private func at(_ millis: Int64) -> Instant { start.adding(.milliseconds(millis)) }

    private func picker(_ memory: BluetoothCarPicker.Memory = BluetoothCarPicker.Memory())
        -> BluetoothCarPicker
    {
        BluetoothCarPicker(memory: memory, listeningSince: start)
    }

    func testTheOneAdvertisingTheServiceIsConnectedAtOnce() {
        var picker = picker()
        picker.saw(key: "car", looksLikeCar: true, advertisesService: true, connectable: true)
        XCTAssertEqual(picker.pick(at: at(10)), "car")
        XCTAssertNil(picker.pick(at: at(20)), "这一轮里点过的不再点")
    }

    /// 车上另有一台同名的普通蓝牙：它先被听到也得让着，带着那个服务的后到先连。
    func testANameOnlyDeviceWaitsForOneThatAdvertisesTheService() {
        var picker = picker()
        picker.saw(key: "handsfree", looksLikeCar: true, advertisesService: false, connectable: true)
        XCTAssertNil(picker.pick(at: at(100)))
        XCTAssertTrue(picker.hasNameOnlyWaiting(at: at(100)))
        picker.saw(key: "car", looksLikeCar: false, advertisesService: true, connectable: true)
        XCTAssertEqual(picker.pick(at: at(900)), "car")
    }

    /// 让的那一段过了还没有带着服务的：连名字像的那一台（实车的车机可能就不在广播里带服务标识）。
    func testANameOnlyDeviceIsConnectedOnceTheGraceIsOver() {
        var picker = picker()
        picker.saw(key: "named", looksLikeCar: true, advertisesService: false, connectable: nil)
        let grace = BluetoothCarPicker.nameOnlyGrace.nanos / 1_000_000
        XCTAssertNil(picker.pick(at: at(grace - 1)))
        XCTAssertEqual(picker.graceEnds, at(grace))
        XCTAssertFalse(picker.hasNameOnlyWaiting(at: at(grace)))
        XCTAssertEqual(picker.pick(at: at(grace)), "named")
    }

    /// 头一包说不可连，后面的包可连了：照样连得上。
    func testADeviceFirstSeenAsNotConnectableIsPickedOnceItIs() {
        var picker = picker()
        picker.saw(key: "car", looksLikeCar: true, advertisesService: true, connectable: false)
        XCTAssertNil(picker.pick(at: at(10)))
        picker.saw(key: "car", looksLikeCar: false, advertisesService: false, connectable: nil)
        XCTAssertNil(picker.pick(at: at(20)), "这一包没说能不能连：还是上一次说的不可连")
        picker.saw(key: "car", looksLikeCar: false, advertisesService: false, connectable: true)
        XCTAssertEqual(picker.pick(at: at(30)), "car", "名字和服务标识是先前的包里的，见过一次就算")
    }

    /// 名字在这一包、服务标识在另一包：合起来看。
    func testWhatLaterPacketsSayIsAddedUp() {
        var picker = picker()
        picker.saw(key: "car", looksLikeCar: true, advertisesService: false, connectable: true)
        XCTAssertNil(picker.pick(at: at(10)))
        picker.saw(key: "car", looksLikeCar: false, advertisesService: true, connectable: true)
        XCTAssertEqual(picker.pick(at: at(20)), "car")
    }

    func testDevicesThatDoNotLookLikeCarsAreNeverPicked() {
        var picker = picker()
        picker.saw(key: "watch", looksLikeCar: false, advertisesService: false, connectable: true)
        XCTAssertNil(picker.pick(at: at(60_000)))
        XCTAssertFalse(picker.hasNameOnlyWaiting(at: at(10)))
    }

    /// 两台都带着服务：先听到的先连；它不成，回头接着听的时候轮到另一台。
    func testTheNextOneIsPickedAfterTheFirstFails() {
        let memory = BluetoothCarPicker.Memory()
        var picker = picker(memory)
        picker.saw(key: "first", looksLikeCar: true, advertisesService: true, connectable: true)
        picker.saw(key: "second", looksLikeCar: true, advertisesService: true, connectable: true)
        XCTAssertEqual(picker.pick(at: at(10)), "first")
        memory.lacksService("first")
        picker.resumed(at: at(4000))
        XCTAssertEqual(picker.pick(at: at(4010)), "second")
        XCTAssertNil(picker.pick(at: at(9000)))
    }

    private func afterTryingTheService(_ known: Bool = false) -> BluetoothCarPicker {
        let memory = BluetoothCarPicker.Memory()
        var picker = picker(memory)
        picker.saw(key: "B", looksLikeCar: true, advertisesService: false, connectable: true, known: known)
        XCTAssertNil(picker.pick(at: start))
        picker.saw(key: "A", looksLikeCar: true, advertisesService: true, connectable: true)
        XCTAssertEqual(picker.pick(at: at(100)), "A")
        memory.lacksService("A")
        picker.resumed(at: at(25_000))
        return picker
    }

    func testResumingAfterALongPauseDoesNotPromoteAnOldNameWithoutANewSighting() {
        var picker = afterTryingTheService()
        XCTAssertFalse(picker.hasNameOnlyWaiting(at: at(25_010)))
        XCTAssertNil(picker.pick(at: at(27_050)), "没再听到 B：仅仅经过让先期不是它还在的证据")
        picker.saw(key: "B", looksLikeCar: false, advertisesService: false, connectable: true)
        XCTAssertEqual(picker.pick(at: at(27_100)), "B", "新广播不用重报名字")
    }

    func testHearingTheNameAgainStillHonorsAvailabilityAndServicePriority() {
        var picker = afterTryingTheService()
        picker.saw(key: "B", looksLikeCar: true, advertisesService: false, connectable: false)
        XCTAssertFalse(picker.hasNameOnlyWaiting(at: at(25_100)))
        picker.saw(key: "B", looksLikeCar: false, advertisesService: true, connectable: nil)
        XCTAssertNil(picker.pick(at: at(25_200)))
        picker.saw(key: "B", looksLikeCar: false, advertisesService: false, connectable: true)
        XCTAssertEqual(picker.pick(at: at(25_300)), "B", "服务后到、又可连，不必等让先期")
        var named = afterTryingTheService(true)
        XCTAssertTrue(named.hasNameOnlyWaiting(at: at(25_100)))
        XCTAssertEqual(named.pick(at: at(27_050)), "B", "点名且对上记号的不是陌生弱候选")
    }

    func testCompletingOldDetailsDoesNotCountAsHearingTheRadioAgain() {
        var picker = afterTryingTheService()
        picker.saw(key: "B", looksLikeCar: true, advertisesService: false, connectable: true, at: at(50))
        XCTAssertNil(picker.pick(at: at(27_050)))
        picker.saw(
            key: "B", looksLikeCar: false, advertisesService: false, connectable: false, at: at(27_100))
        picker.saw(key: "B", looksLikeCar: true, advertisesService: false, connectable: true, at: at(60))
        XCTAssertNil(picker.pick(at: at(27_150)), "旧包后处理不能覆盖最新的不可连")
        picker.saw(key: "B", looksLikeCar: false, advertisesService: false, connectable: true, at: at(27_200))
        XCTAssertEqual(picker.pick(at: at(27_210)), "B")
    }

    func testBackgroundWithoutRepeatedAdvertisementsAndShortPausesKeepTheCandidate() {
        for (resumed, repeats) in [(25_000, false), (650, true)] {
            var picker = picker()
            picker.saw(key: "B", looksLikeCar: true, advertisesService: false, connectable: true, at: start)
            picker.saw(key: "A", looksLikeCar: false, advertisesService: true, connectable: true, at: at(50))
            XCTAssertEqual(picker.pick(at: at(100)), "A")
            picker.resumed(at: at(Int64(resumed)), repeatsAdvertisements: repeats)
            XCTAssertTrue(picker.hasNameOnlyWaiting(at: at(Int64(resumed + 100))))
            XCTAssertEqual(picker.pick(at: picker.graceEnds), "B")
        }
    }

    /// 回头接着听：只凭名字像的那一段重新让。
    func testTheGraceStartsOverWhenListeningResumes() {
        var picker = picker()
        picker.saw(key: "a", looksLikeCar: true, advertisesService: true, connectable: true)
        XCTAssertEqual(picker.pick(at: at(10)), "a")
        picker.resumed(at: at(5000))
        picker.saw(key: "named", looksLikeCar: true, advertisesService: false, connectable: true)
        XCTAssertNil(picker.pick(at: at(5100)))
        XCTAssertEqual(
            picker.pick(at: at(5000 + BluetoothCarPicker.nameOnlyGrace.nanos / 1_000_000)), "named")
    }

    /// 连上发现没有那个服务的，这个进程里下一轮也不再连；总连不上的最多连两次。
    func testTheMemoryCarriesOverToTheNextRound() {
        let memory = BluetoothCarPicker.Memory()
        memory.lacksService("handsfree")
        memory.connectFailed("flaky")
        XCTAssertTrue(memory.skips("handsfree"))
        XCTAssertFalse(memory.skips("flaky"))
        XCTAssertFalse(memory.skips("car"))

        var round = picker(memory)
        round.saw(key: "handsfree", looksLikeCar: true, advertisesService: false, connectable: true)
        round.saw(key: "flaky", looksLikeCar: true, advertisesService: true, connectable: true)
        XCTAssertEqual(round.pick(at: at(10)), "flaky")
        XCTAssertNil(round.pick(at: at(60_000)), "没有那个服务的那一台，让的那一段过了也不连")
        XCTAssertFalse(round.hasNameOnlyWaiting(at: at(10)))

        memory.connectFailed("flaky")
        XCTAssertTrue(memory.skips("flaky"))
        var next = picker(memory)
        next.saw(key: "flaky", looksLikeCar: true, advertisesService: true, connectable: true)
        XCTAssertNil(next.pick(at: at(10)))
    }

    /// 对上了点名那一台记号的（记着的车机：以前连上过、要到过热点）不是「不对的设备」：没连上过几回，这个进程里
    /// 之后几轮照旧去连——不然车机临时没接上两回，要等 App 被划掉重开才又连得上。这一轮里点过的照旧不再点；
    /// 连上发现没有那个服务的照旧不连。
    func testTheCarWeKnowIsStillTriedAfterItFailedToConnect() {
        let memory = BluetoothCarPicker.Memory()
        memory.connectFailed("car")
        memory.connectFailed("car")
        XCTAssertTrue(memory.skips("car"))

        var round = picker(memory)
        round.saw(key: "car", looksLikeCar: true, advertisesService: true, connectable: true, known: true)
        XCTAssertEqual(round.pick(at: at(10)), "car")
        XCTAssertNil(round.pick(at: at(20)), "这一轮里点过的不再点")

        // 认得是见过一次就算：后来的包没带着记号的，照旧算它。
        var later = picker(memory)
        later.saw(key: "car", looksLikeCar: true, advertisesService: false, connectable: true, known: true)
        later.saw(key: "car", looksLikeCar: true, advertisesService: false, connectable: true)
        XCTAssertTrue(later.hasNameOnlyWaiting(at: at(10)))
        XCTAssertEqual(later.pick(at: at(BluetoothCarPicker.nameOnlyGrace.nanos / 1_000_000)), "car")

        memory.lacksService("other")
        var next = picker(memory)
        next.saw(key: "other", looksLikeCar: true, advertisesService: true, connectable: true, known: true)
        XCTAssertNil(next.pick(at: at(10)), "没有那个服务的，认得也不连")
    }

    /// 连上过一回的，之前没连上的那几回不算了：算的是接连没连上。
    func testConnectingClearsTheFailuresCountedAgainstADevice() {
        let memory = BluetoothCarPicker.Memory()
        memory.connectFailed("car")
        memory.connected("car")
        memory.connectFailed("car")
        XCTAssertFalse(memory.skips("car"))
        memory.connectFailed("car")
        XCTAssertTrue(memory.skips("car"))
    }
}
