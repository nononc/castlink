import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkAppCore

/// 这一次投屏的声音情况：几处的事实怎么合成快照里的那一项，以及起始是否静音或被占。
final class SessionAudioTests: XCTestCase {
    private func tracker(
        source: Bool = true, receiver: Bool = true, leftToPhone: Bool = false, inherited: Bool = false
    ) -> SessionAudioTracker {
        SessionAudioTracker(
            sourceProvides: source, receiverTakes: receiver, leftToPhone: leftToPhone,
            inheritedDisplacement: inherited)
    }

    // MARK: 快照

    func testWhyThereIsNoSoundIsReportedInAFixedOrder() {
        XCTAssertEqual(tracker(source: false).snapshot, .off(.sourceHasNone))
        XCTAssertEqual(tracker(receiver: false).snapshot, .off(.receiverTakesNone))
        XCTAssertEqual(tracker(leftToPhone: true).snapshot, .off(.leftToPhone))
        // 几项同时成立：留给手机 → 源没有 → 接收端不收。头一项是用户自己定的，而且只有它管着手机的声音去哪儿
        // ——认这个开关的内容源关着时就不出声音，照「源没有」报的话界面上看不出是开关的缘故。
        XCTAssertEqual(
            tracker(source: false, receiver: false, leftToPhone: true).snapshot, .off(.leftToPhone))
        XCTAssertEqual(tracker(source: false, leftToPhone: true).snapshot, .off(.leftToPhone))
        XCTAssertEqual(tracker(receiver: false, leftToPhone: true).snapshot, .off(.leftToPhone))
        XCTAssertEqual(tracker(source: false, receiver: false).snapshot, .off(.sourceHasNone))
    }

    func testWithSoundTheSnapshotFollowsWhatTheCoordinatorReports() {
        var audio = tracker()
        XCTAssertEqual(audio.snapshot, .idle, "一开始还没有声音包")
        audio.report(.playing)
        XCTAssertEqual(audio.snapshot, .playing)
        audio.report(.displaced)
        XCTAssertEqual(audio.snapshot, .displaced)
        audio.report(.idle)
        XCTAssertEqual(audio.snapshot, .idle)
    }

    func testReportsDoNotShowThroughWhenThereIsNoSound() {
        var off = tracker(leftToPhone: true)
        off.report(.playing)
        XCTAssertEqual(off.snapshot, .off(.leftToPhone), "留给手机的那一遍不管会话那头报什么")
        var silent = tracker(source: false)
        silent.report(.displaced)
        XCTAssertEqual(silent.snapshot, .off(.sourceHasNone))
    }

    /// 这一遍本该带声音、手机却没把声音交给投屏（内容源说的：画面起来了、声音一路都没开）：快照说「手机没交来」，
    /// 不说「暂无声音」；手机后来开了声音流就不再说。「被占」排在它后面
    /// ——没交来的声音谈不上被占；真在往接收端送的时候不说。用户自己关着的、源没有的、
    /// 接收端不收的，照旧先报那几种。
    func testAPhoneThatHandsOverNoSoundIsSaidSoUntilItDoes() {
        var audio = tracker()
        audio.phoneWithholds(true)
        XCTAssertEqual(audio.snapshot, .off(.phoneSendsNone), "不是「暂无声音」")
        audio.report(.displaced)
        XCTAssertEqual(audio.snapshot, .off(.phoneSendsNone), "没交来的声音谈不上被占")
        audio.report(.playing)
        XCTAssertEqual(audio.snapshot, .playing, "真在往接收端送：内容源那一句晚到了一步，不说")
        audio.report(.idle)
        XCTAssertEqual(audio.snapshot, .off(.phoneSendsNone))
        audio.phoneWithholds(false)
        XCTAssertEqual(audio.snapshot, .idle, "手机开了声音流：这会儿只是没在放东西")

        var inherited = tracker(inherited: true)
        inherited.phoneWithholds(true)
        XCTAssertEqual(inherited.snapshot, .off(.phoneSendsNone))
        inherited.phoneWithholds(false)
        XCTAssertEqual(inherited.snapshot, .displaced, "交来了，才轮到「被占」")

        for (other, why) in [
            (tracker(leftToPhone: true), SessionAudio.off(.leftToPhone)),
            (tracker(source: false), .off(.sourceHasNone)),
            (tracker(receiver: false), .off(.receiverTakesNone)),
        ] {
            var other = other
            other.phoneWithholds(true)
            XCTAssertEqual(other.snapshot, why)
        }
    }

    // MARK: 起始

    /// 一开始声音不出有两种，编排器要分得清：带着「被占」来的是「被占」——编排器会告诉内容源、内容源说对端把
    /// 声音要回去了时它自己恢复；开投时开关关着、内容源却照样出声音的（不认这个开关的源）是「停着」，一直停着。
    func testACastStartsDisplacedWhenDisplacementIsInheritedAndPausedOnlyIfASourceIgnoresTheSwitch() {
        XCTAssertFalse(tracker().startsPaused)
        XCTAssertFalse(tracker().startsDisplaced)
        XCTAssertFalse(tracker(inherited: true).startsPaused)
        XCTAssertTrue(tracker(inherited: true).startsDisplaced)
        // 开关关着开的投：认开关的内容源不出声音，没有什么可停的；不认的照样出，对接收端停着。两种都谈不上被占。
        XCTAssertFalse(tracker(source: false, leftToPhone: true).startsPaused)
        XCTAssertTrue(tracker(leftToPhone: true).startsPaused)
        XCTAssertFalse(tracker(receiver: false, leftToPhone: true).startsPaused)
        XCTAssertFalse(tracker(leftToPhone: true, inherited: true).startsDisplaced)
        XCTAssertFalse(tracker(source: false, leftToPhone: true, inherited: true).startsDisplaced)
        // 不带声音的投屏没有什么可停的。
        XCTAssertFalse(tracker(receiver: false, inherited: true).startsPaused)
        XCTAssertFalse(tracker(receiver: false, inherited: true).startsDisplaced)
    }

    func testInheritedDisplacementStaysDisplacedAcrossIdleReports() {
        var audio = tracker(inherited: true)
        XCTAssertEqual(audio.snapshot, .displaced, "会话那头报的是「没在送」，对用户仍然是「车机在放别的」")
        audio.report(.idle)
        XCTAssertEqual(audio.snapshot, .displaced)
        XCTAssertTrue(audio.inheritedDisplacement)
    }

    /// 带着「被占」开始的那一次，编排器头一句报的就是「被占」。之后它自己报了别的——用户在车载界面上按了
    /// 播放或静默后再起播，声音被要了回来——就不再算被占。
    func testInheritedDisplacementEndsWhenTheCoordinatorLeavesDisplacedByItself() {
        var audio = tracker(inherited: true)
        audio.report(.displaced)
        XCTAssertEqual(audio.snapshot, .displaced)
        audio.report(.playing)
        XCTAssertEqual(audio.snapshot, .playing)
        XCTAssertFalse(audio.inheritedDisplacement)
    }

    func testInheritedDisplacementMeansNothingWithoutSound() {
        XCTAssertEqual(tracker(source: false, inherited: true).snapshot, .off(.sourceHasNone))
        XCTAssertEqual(tracker(leftToPhone: true, inherited: true).snapshot, .off(.leftToPhone))
    }
}

/// 设置里和声音有关的那一项。
///
/// 原来还有一项「声音延迟」（0 到 1000 毫秒）：存着、有文案，可没有任何地方读它去延后声音，界面上也没有这一行
/// ——拿掉了。旧存档里带着它的照读，那一项不理会；再存回去时不带它。
final class AudioSettingsTests: XCTestCase {
    func testDefaults() {
        XCTAssertTrue(CastSettings().sendsAudio, "默认传声音")
    }

    func testItSurvivesStorage() throws {
        let settings = CastSettings(sendsAudio: false)
        let restored = try JSONDecoder().decode(CastSettings.self, from: try JSONEncoder().encode(settings))
        XCTAssertEqual(restored, settings)
        XCTAssertFalse(restored.sendsAudio)
    }

    /// 存档里缺项、值类型不对都不能毁掉别的设置。
    func testOldOrDamagedStorageFallsBackPerItem() throws {
        let minimal = Data(#"{"resolution":"hd720","maxFrameRate":30}"#.utf8)
        let fromOld = try JSONDecoder().decode(CastSettings.self, from: minimal)
        XCTAssertTrue(fromOld.sendsAudio)
        XCTAssertEqual(fromOld.maxFrameRate, 30, "别的项照读")
        XCTAssertEqual(fromOld.resolution, .hd720)

        let damaged = Data(#"{"maxFrameRate":30,"sendsAudio":"yes"}"#.utf8)
        let fromDamaged = try JSONDecoder().decode(CastSettings.self, from: damaged)
        XCTAssertTrue(fromDamaged.sendsAudio)
        XCTAssertEqual(fromDamaged.maxFrameRate, 30)
    }

    /// 旧存档里带着已经拿掉的「声音延迟」（什么值都行）：别的项照读；存回去的不再带它。
    func testAnArchiveCarryingTheRemovedDelayIsStillReadAndNotWrittenBack() throws {
        for old in [
            #"{"sendsAudio":false,"maxFrameRate":30,"audioDelayMilliseconds":300}"#,
            #"{"sendsAudio":false,"maxFrameRate":30,"audioDelayMilliseconds":"long"}"#,
        ] {
            let settings = try JSONDecoder().decode(CastSettings.self, from: Data(old.utf8))
            XCTAssertFalse(settings.sendsAudio)
            XCTAssertEqual(settings.maxFrameRate, 30)
            let written = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
            XCTAssertFalse(written.contains("audioDelay"), "存回去的不带那一项：\(written)")
        }
    }
}
