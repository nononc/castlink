import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// `DeviceConditionLog`：头一次温控和电量各记一笔，之后哪一样变了记哪一样。
final class DeviceConditionLogTests: XCTestCase {
    private let notes = RecordingNotes()
    private lazy var log = DeviceConditionLog(notes: notes)

    /// 记下来的全部笔，写成「主题 名字=值 …」。
    private var story: [String] {
        notes.notes.filter { $0.topic.hasPrefix("device.") }.map { note in
            ([note.topic] + note.fields.map { "\($0.name)=\($0.value)" }).joined(separator: " ")
        }
    }

    private func condition(
        _ thermal: DeviceThermalState = .nominal, _ percent: Int? = 80, _ power: DevicePowerState = .unplugged
    ) -> DeviceCondition {
        DeviceCondition(thermal: thermal, batteryPercent: percent, power: power)
    }

    func testTheFirstReadingNotesBoth() {
        log.observed(condition(.fair, 59, .charging))
        XCTAssertEqual(story, ["device.thermal state=fair", "device.battery level=59 state=charging"])
    }

    func testTheFirstReadingIsNotedEvenWhenNothingCanBeRead() {
        // 模拟器、Mac：电量读不到、供电状态不知道。头一笔照样要有，读记录的人才知道「是读不到」而不是「没记」。
        log.observed(condition(.nominal, nil, .unknown))
        XCTAssertEqual(story, ["device.thermal state=nominal", "device.battery level=unknown state=unknown"])
    }

    func testTheSameReadingAgainNotesNothing() {
        log.observed(condition())
        log.observed(condition())
        log.observed(condition())
        XCTAssertEqual(story.count, 2)
    }

    func testOnlyWhatChangedIsNoted() {
        log.observed(condition(.nominal, 80, .unplugged))
        log.observed(condition(.fair, 80, .unplugged))
        log.observed(condition(.fair, 79, .unplugged))
        log.observed(condition(.fair, 79, .charging))
        log.observed(condition(.serious, 80, .charging))
        XCTAssertEqual(
            story,
            [
                "device.thermal state=nominal", "device.battery level=80 state=unplugged",
                "device.thermal state=fair",
                "device.battery level=79 state=unplugged",
                "device.battery level=79 state=charging",
                "device.thermal state=serious", "device.battery level=80 state=charging",
            ])
    }

    // MARK: 再说一遍现状（记录清空之后、每一遍开投时）

    /// 记过 nominal / 70% / 没接电，记录清了，再说一遍同样的：两样照样各记一笔。「变了才记」的那一头不知道
    /// 记录已经删了，照它的规矩这里一笔都不会有。
    func testRestatingNotesBothEvenThoughNothingChanged() {
        log.observed(condition(.nominal, 70, .unplugged))
        log.restate(condition(.nominal, 70, .unplugged))
        XCTAssertEqual(
            story,
            [
                "device.thermal state=nominal", "device.battery level=70 state=unplugged",
                "device.thermal state=nominal", "device.battery level=70 state=unplugged",
            ])
    }

    /// 再说一遍之后，规矩还是「变了才记」：同样的不记，温控变了只记温控。
    func testAfterRestatingOnlyChangesAreNoted() {
        log.observed(condition(.nominal, 70, .unplugged))
        log.restate(condition(.nominal, 70, .unplugged))
        log.observed(condition(.nominal, 70, .unplugged))
        XCTAssertEqual(story.count, 4, "和刚说的一样：不记")
        log.observed(condition(.fair, 70, .unplugged))
        XCTAssertEqual(story.count, 5)
        XCTAssertEqual(story.last, "device.thermal state=fair")
    }

    /// 再说一遍时读到的和上一笔不一样：记的是这一次读到的，两样各一笔，不多记。
    func testRestatingNotesWhatIsReadNow() {
        log.observed(condition(.nominal, 70, .unplugged))
        log.restate(condition(.fair, 65, .charging))
        XCTAssertEqual(
            Array(story.suffix(2)), ["device.thermal state=fair", "device.battery level=65 state=charging"])
        XCTAssertEqual(story.count, 4)
        log.observed(condition(.fair, 65, .charging))
        XCTAssertEqual(story.count, 4)
    }

    /// 头一次就是「再说一遍」（还没读过就开投了）：照样两样各一笔。
    func testRestatingBeforeAnythingWasObservedNotesBoth() {
        log.restate(condition(.serious, 20, .unplugged))
        XCTAssertEqual(story, ["device.thermal state=serious", "device.battery level=20 state=unplugged"])
    }

    /// 读不到的写明读不到，不拿上一次读到的、也不拿「正常」顶上。
    func testRestatingSaysUnknownForWhatCannotBeRead() {
        log.observed(condition(.nominal, 70, .unplugged))
        log.restate(condition(.unknown, nil, .unknown))
        XCTAssertEqual(
            Array(story.suffix(2)),
            ["device.thermal state=unknown", "device.battery level=unknown state=unknown"])
        log.restate(condition(.unknown, nil, .unknown))
        XCTAssertEqual(story.count, 6, "读不到也是每次都说")
    }

    func testGoingBackToAnEarlierReadingIsNotedAgain() {
        log.observed(condition(.nominal))
        log.observed(condition(.fair))
        log.observed(condition(.nominal))
        XCTAssertEqual(
            story.filter { $0.hasPrefix("device.thermal") },
            ["device.thermal state=nominal", "device.thermal state=fair", "device.thermal state=nominal"])
    }

    func testTheBatteryBecomingUnreadableIsNoted() {
        log.observed(condition(.nominal, 40, .unplugged))
        log.observed(condition(.nominal, nil, .unknown))
        XCTAssertEqual(story.last, "device.battery level=unknown state=unknown")
        XCTAssertEqual(story.count, 3)
    }

    func testEveryStateHasItsOwnWord() {
        let thermal: [DeviceThermalState] = [.nominal, .fair, .serious, .critical, .unknown]
        let power: [DevicePowerState] = [.unplugged, .charging, .full, .unknown]
        for (index, state) in thermal.enumerated() {
            log.observed(condition(state, index, power[index % power.count]))
        }
        XCTAssertEqual(
            story,
            [
                "device.thermal state=nominal", "device.battery level=0 state=unplugged",
                "device.thermal state=fair", "device.battery level=1 state=charging",
                "device.thermal state=serious", "device.battery level=2 state=full",
                "device.thermal state=critical", "device.battery level=3 state=unknown",
                "device.thermal state=unknown", "device.battery level=4 state=unplugged",
            ])
    }

    func testReadingsFromManyThreadsAreNotedInTheOrderTheyWereTaken() {
        // 两样的比较和记一笔在同一把锁里：并着交进来，记录里相邻两笔电量也一定不同（没有重复记、没有漏记）。
        let log = self.log
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            log.observed(DeviceCondition(thermal: .nominal, batteryPercent: index % 2, power: .unplugged))
        }
        let levels = story.filter { $0.hasPrefix("device.battery") }
        XCTAssertFalse(levels.isEmpty)
        for (earlier, later) in zip(levels, levels.dropFirst()) {
            XCTAssertNotEqual(earlier, later)
        }
        XCTAssertEqual(story.filter { $0.hasPrefix("device.thermal") }.count, 1)
    }
}
