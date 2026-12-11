import CastLinkAppCore
import CastLinkPresentation
import XCTest

/// 「快捷指令」里的操作：名字、说明、运行之后回给用户的那一句（`CastCopy`）。
final class ShortcutCopyTests: XCTestCase {
    private let languages: [CastCopy] = [.chineseSimplified, .english]

    /// 「开始投屏」的每一种答复两种语言里各有一句，互不相同。
    func testEveryAnswerHasItsOwnSentenceInBothLanguages() {
        for answer in ShortcutCastAnswer.allCases {
            let lines = languages.map { $0.shortcutAnswer(answer) }
            XCTAssertFalse(lines.contains(""), "\(answer)")
            XCTAssertNotEqual(lines[0], lines[1], "\(answer) 两种语言一样")
        }
        for copy in languages {
            let lines = ShortcutCastAnswer.allCases.map(copy.shortcutAnswer)
            XCTAssertEqual(Set(lines).count, lines.count, "每种答复各有一句：\(lines)")
        }
    }

    /// 哪几种答复算「没办成」：「快捷指令」只在没办成时弹出原因（自动化在跑的时候，办成了不打扰）。
    func testOnlyTheAnswersThatMeanNothingWasDoneCountAsFailures() {
        let failures = ShortcutCastAnswer.allCases.filter(\.isFailure)
        XCTAssertEqual(failures, [.noCar, .locked, .noCertificate, .notStarted])
    }

    func testTheChineseAnswersReadAsFollows() {
        let copy = CastCopy.chineseSimplified
        XCTAssertEqual(copy.shortcutAnswer(.casting), "正在投屏。")
        XCTAssertEqual(copy.shortcutAnswer(.connecting), "正在连接。")
        XCTAssertEqual(copy.shortcutAnswer(.noCar), "尚无使用过的车机，请先在 CastLink 中完成一次投屏。")
        XCTAssertEqual(copy.shortcutAnswer(.locked), "请解锁手机后重试。")
        XCTAssertEqual(copy.shortcutAnswer(.noCertificate), "请先在 CastLink 中导入 MFi 证书。")
        XCTAssertEqual(copy.shortcutAnswer(.started), "已开始投屏。")
        XCTAssertEqual(copy.shortcutAnswer(.searching), "正在通过蓝牙查找车机，找到后自动开始投屏。")
        XCTAssertEqual(copy.shortcutAnswer(.waiting), "正在等待车机出现，出现后自动开始投屏。")
        XCTAssertEqual(copy.shortcutAnswer(.notStarted), "未能开始投屏，请打开 CastLink 查看。")
    }

    func testTheEnglishAnswersReadAsFollows() {
        let copy = CastCopy.english
        XCTAssertEqual(copy.shortcutAnswer(.casting), "Casting.")
        XCTAssertEqual(copy.shortcutAnswer(.connecting), "Connecting.")
        XCTAssertEqual(copy.shortcutAnswer(.noCar), "No car has been used yet. Cast once in CastLink first.")
        XCTAssertEqual(copy.shortcutAnswer(.locked), "Unlock the phone, then try again.")
        XCTAssertEqual(copy.shortcutAnswer(.noCertificate), "Import an MFi certificate in CastLink first.")
        XCTAssertEqual(copy.shortcutAnswer(.started), "Casting started.")
        XCTAssertEqual(
            copy.shortcutAnswer(.searching),
            "Looking for the car over Bluetooth. Casting starts once it is found.")
        XCTAssertEqual(
            copy.shortcutAnswer(.waiting), "Waiting for the car to appear. Casting starts when it does.")
        XCTAssertEqual(copy.shortcutAnswer(.notStarted), "Couldn’t start casting. Open CastLink for details.")
    }

    /// 两个操作在「快捷指令」里的名字和那一句说明。
    func testTheActionsAreNamedAndDescribed() {
        let chinese = CastCopy.chineseSimplified
        XCTAssertEqual(chinese.shortcutCastTitle, "开始投屏")
        XCTAssertEqual(chinese.shortcutCastDescription, "向上次使用的车机开始投屏。")
        XCTAssertEqual(chinese.shortcutBackgroundCastTitle, "在后台开始投屏")
        XCTAssertEqual(
            chinese.shortcutBackgroundCastDescription, "不打开 CastLink，在后台向上次使用的车机开始投屏；手机锁定时也可运行。")
        let english = CastCopy.english
        XCTAssertEqual(english.shortcutCastTitle, "Start Casting")
        XCTAssertEqual(english.shortcutCastDescription, "Starts casting to the car used last.")
        XCTAssertEqual(english.shortcutBackgroundCastTitle, "Start Casting in Background")
        XCTAssertEqual(
            english.shortcutBackgroundCastDescription,
            "Starts casting to the car used last in the background, without opening CastLink. "
                + "It also runs while the phone is locked.")
    }
}
