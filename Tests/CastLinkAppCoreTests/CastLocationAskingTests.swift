import CastLinkPorts
import XCTest

@testable import CastLinkAppCore

/// 「投屏期间使用定位」的定位权限几时去问（`CastLocationAsking`）。App 里真去弹系统询问的那一头照它办——那一头
/// 只在苹果平台上编，这里把「问不问、几时问」钉住。
final class CastLocationAskingTests: XCTestCase {
    /// 还没问过、App 在前台：谁要问都当场问。
    func testInTheForegroundAnUndeterminedAccessIsAskedForAtOnce() {
        for asker in [CastLocationAsking.Asker.user, .cast] {
            var asking = CastLocationAsking()
            XCTAssertTrue(asking.wanted(by: asker, access: .undetermined, appInBackground: false), "\(asker)")
            XCTAssertFalse(asking.becameActive(access: .undetermined), "没有留着的：回到前台不再问一遍")
        }
    }

    /// 已经有答案的（给了、拒了）：不问，在前台在后台都一样，回到前台也不问。
    func testWithAnAnswerAlreadyThereNothingIsAsked() {
        for access in [LocationAccess.whenInUse, .always, .denied] {
            for asker in [CastLocationAsking.Asker.user, .cast] {
                for background in [false, true] {
                    var asking = CastLocationAsking()
                    XCTAssertFalse(
                        asking.wanted(by: asker, access: access, appInBackground: background),
                        "\(access) \(asker) 后台 \(background)")
                    XCTAssertFalse(asking.becameActive(access: access))
                }
            }
        }
    }

    /// App 在后台时不问（系统在后台不弹窗）：留到回到前台的那一下，只问一回。
    func testInTheBackgroundTheAskWaitsUntilTheAppIsActive() {
        var asking = CastLocationAsking()
        XCTAssertFalse(asking.wanted(by: .cast, access: .undetermined, appInBackground: true))
        XCTAssertTrue(asking.becameActive(access: .undetermined), "回到前台：这时候问")
        XCTAssertFalse(asking.becameActive(access: .undetermined), "只问一回")

        // 等着的工夫里权限已经有了答案（用户去系统设置里给了）：回到前台不问。
        var answered = CastLocationAsking()
        XCTAssertFalse(answered.wanted(by: .cast, access: .undetermined, appInBackground: true))
        XCTAssertFalse(answered.becameActive(access: .whenInUse))
    }

    /// 在后台开的那一遍投屏想问而没问成，App 回到前台之前它已经投完了：那一问作废。不然用户之后打开 App，
    /// 没有投屏在等定位，却凭空弹出定位权限的询问。
    func testACastThatEndedBeforeTheAppCameBackDoesNotAskLater() {
        var asking = CastLocationAsking()
        XCTAssertFalse(asking.wanted(by: .cast, access: .undetermined, appInBackground: true))
        asking.castEnded()
        XCTAssertFalse(asking.becameActive(access: .undetermined), "投完了：不再问")

        // 之后在前台开的下一遍照样问。
        XCTAssertTrue(asking.wanted(by: .cast, access: .undetermined, appInBackground: false))
    }

    /// 用户自己点出来的那一问不跟着投屏作废：投屏完了，回到前台照样问。
    func testTheUsersOwnAskSurvivesTheCastEnding() {
        var asking = CastLocationAsking()
        XCTAssertFalse(asking.wanted(by: .user, access: .undetermined, appInBackground: true))
        XCTAssertFalse(asking.wanted(by: .cast, access: .undetermined, appInBackground: true))
        asking.castEnded()
        XCTAssertTrue(asking.becameActive(access: .undetermined), "用户点出来的还在等")
    }

    /// 问过了、系统的询问还弹着（权限还是「没问过」）：紧跟着开的投屏不再问一遍。
    func testWhileThePromptIsUpACastDoesNotAskAgain() {
        var asking = CastLocationAsking()
        XCTAssertTrue(asking.wanted(by: .user, access: .undetermined, appInBackground: false))
        XCTAssertFalse(asking.wanted(by: .cast, access: .undetermined, appInBackground: false))
        XCTAssertFalse(asking.wanted(by: .cast, access: .undetermined, appInBackground: true))
        XCTAssertFalse(asking.becameActive(access: .undetermined), "弹着的那一问还没答：回到前台不叠一问")
    }

    /// 选了「仅此一次」：给过答案之后，到期权限又变回「没问过」。下一遍投屏、用户再点「允许使用定位」都照样
    /// 要问——只按「这一次运行里问过了」算的话，那个按钮点了没反应，这一项整个运行期间都不生效。
    func testAfterAllowOnceRunsOutTheNextCastAndTheUserCanAskAgain() {
        var asking = CastLocationAsking()
        XCTAssertTrue(asking.wanted(by: .user, access: .undetermined, appInBackground: false))
        asking.accessChanged(to: .whenInUse)
        asking.accessChanged(to: .undetermined)
        XCTAssertTrue(asking.wanted(by: .cast, access: .undetermined, appInBackground: false), "下一遍投屏")

        var again = CastLocationAsking()
        XCTAssertTrue(again.wanted(by: .cast, access: .undetermined, appInBackground: false))
        again.accessChanged(to: .whenInUse)
        again.accessChanged(to: .undetermined)
        XCTAssertTrue(again.wanted(by: .user, access: .undetermined, appInBackground: false), "用户再点")
    }

    /// 用户点出来的那一问不被「问过了还没答」挡住：系统的询问弹着的时候人点不到我们的按钮，点得到就说明没弹
    /// 出来（投屏起头问的那一回被系统吞了），这一下照问。
    func testTheUsersTapAsksEvenWhenAnEarlierAskGotNoAnswer() {
        var asking = CastLocationAsking()
        XCTAssertTrue(asking.wanted(by: .cast, access: .undetermined, appInBackground: false))
        XCTAssertTrue(asking.wanted(by: .user, access: .undetermined, appInBackground: false))
    }

    // MARK: - 每一种先后都走一遍

    private enum Step: CaseIterable, CustomStringConvertible {
        case userAsksInFront, userAsksInBack, castAsksInFront, castAsksInBack
        case userAsksAnswered, castAsksAnswered
        case castEnded, answered, becameUndetermined, activeUndetermined, activeAnswered

        var description: String {
            switch self {
            case .userAsksInFront: return "用户前台问"
            case .userAsksInBack: return "用户后台问"
            case .castAsksInFront: return "投屏前台问"
            case .castAsksInBack: return "投屏后台问"
            case .userAsksAnswered: return "用户问（已有答案）"
            case .castAsksAnswered: return "投屏问（已有答案）"
            case .castEnded: return "投屏结束"
            case .answered: return "权限有了答案"
            case .becameUndetermined: return "权限变回没问过"
            case .activeUndetermined: return "回前台（没问过）"
            case .activeAnswered: return "回前台（已有答案）"
            }
        }
    }

    /// 把一步交给 `CastLocationAsking`；返回这一步该不该弹询问（不是「问」的那几步为 nil）。
    private func apply(_ step: Step, to asking: inout CastLocationAsking) -> Bool? {
        switch step {
        case .userAsksInFront: return asking.wanted(by: .user, access: .undetermined, appInBackground: false)
        case .userAsksInBack: return asking.wanted(by: .user, access: .undetermined, appInBackground: true)
        case .castAsksInFront: return asking.wanted(by: .cast, access: .undetermined, appInBackground: false)
        case .castAsksInBack: return asking.wanted(by: .cast, access: .undetermined, appInBackground: true)
        case .userAsksAnswered: return asking.wanted(by: .user, access: .whenInUse, appInBackground: false)
        case .castAsksAnswered: return asking.wanted(by: .cast, access: .denied, appInBackground: true)
        case .castEnded:
            asking.castEnded()
            return nil
        case .answered:
            asking.accessChanged(to: .whenInUse)
            return nil
        case .becameUndetermined:
            asking.accessChanged(to: .undetermined)
            return nil
        case .activeUndetermined: return asking.becameActive(access: .undetermined)
        case .activeAnswered: return asking.becameActive(access: .always)
        }
    }

    /// 十一种事（谁在前台 / 后台问、权限有没有答案、投屏结束、回前台）每一种先后都走一遍，到五步为止（十六万多
    /// 种）。不照实现去推，只看那几条规矩在哪一种先后下都不破：
    /// - 已经有答案的时候谁问都不弹；App 在后台的时候谁问都不弹；
    /// - 用户在前台、权限还没问过时点出来的那一问，一定弹；
    /// - 回到前台时弹的，一定是之前有人在后台问过、还留着的；光是投屏留的、投屏已经结束了的不弹；
    /// - 同一回留着的只弹一次：紧跟着再回一次前台不再弹。
    func testEveryOrderOfEventsUpToFiveStepsKeepsTheRules() {
        var sequences: [[Step]] = [[]]
        var checked = 0
        for _ in 0..<5 {
            sequences = sequences.flatMap { prefix in Step.allCases.map { prefix + [$0] } }
        }
        for sequence in sequences {
            var asking = CastLocationAsking()
            // 自己记的账（不看实现里的）：谁在后台问过还留着。
            var userWaits = false
            var castWaits = false
            for (index, step) in sequence.enumerated() {
                let asked = apply(step, to: &asking)
                let trail = { sequence.prefix(index + 1).map(\.description).joined(separator: " → ") }
                switch step {
                case .userAsksInFront:
                    XCTAssertEqual(asked, true, "用户在前台点的那一问一定弹：\(trail())")
                    (userWaits, castWaits) = (false, false)
                case .userAsksInBack:
                    XCTAssertEqual(asked, false, "在后台不弹：\(trail())")
                    userWaits = true
                case .castAsksInFront:
                    // 弹不弹看前面是不是已经弹着一个（那是实现里的事，这里不断言）；弹了，留着的就都清了。
                    if asked == true { (userWaits, castWaits) = (false, false) }
                case .castAsksInBack:
                    XCTAssertEqual(asked, false, "在后台不弹：\(trail())")
                    castWaits = true
                case .userAsksAnswered, .castAsksAnswered:
                    XCTAssertEqual(asked, false, "已经有答案：不弹：\(trail())")
                    (userWaits, castWaits) = (false, false)
                case .castEnded:
                    castWaits = false
                case .answered:
                    (userWaits, castWaits) = (false, false)
                case .becameUndetermined:
                    break
                case .activeUndetermined:
                    if asked == true {
                        XCTAssertTrue(userWaits || castWaits, "回前台弹了，可没有人留着要问：\(trail())")
                    }
                    if userWaits {
                        XCTAssertEqual(asked, true, "用户在后台点的那一问，回到前台一定补上：\(trail())")
                    }
                    (userWaits, castWaits) = (false, false)
                case .activeAnswered:
                    XCTAssertEqual(asked, false, "已经有答案：回前台不弹：\(trail())")
                    (userWaits, castWaits) = (false, false)
                }
                checked += 1
            }
            // 走完之后紧跟着再回一次前台：留着的最多弹一次，再回一次不弹。
            _ = asking.becameActive(access: .undetermined)
            XCTAssertFalse(asking.becameActive(access: .undetermined), "同一回留着的只弹一次：\(sequence)")
        }
        XCTAssertEqual(sequences.count, 161_051, "十一种事、五步：11^5")
        XCTAssertGreaterThan(checked, 800_000)
    }
}
